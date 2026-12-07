//! iCloud sync — spec §7.4, done through iCloud Drive instead of the LAN.
//!
//! The SQLite file never leaves the machine: file-level sync of a live WAL
//! database corrupts it. Instead every device writes its *own* file,
//! `devices/<device-id>.json`, with every row it knows (tombstones included),
//! and reads everyone else's. No file is ever written by two devices, so
//! iCloud never has to resolve a conflict; membox does the merge itself,
//! last-writer-wins per row on `updated_at`.
//!
//! Thumbs are copied into `blobs/` content-addressed (a tile without its
//! thumb is blank). Full-page shots go to `blobs/shots/` under the same name,
//! shrunk to a 1200px-wide JPEG on the way out (an 18MB 2560×16000 PNG is
//! ~1.2MB): enough for a phone or the iPad's pan, a fifteenth of the iCloud.
//! The other device keeps the small copy under the original rel. Scratch
//! dirs stay local.
//!
//! ponytail: each export rewrites the whole snapshot. Fine for thousands of
//! rows; switch to an append-only op log when a library makes the file slow.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::model::{Folder, Item};
use crate::Library;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceFile {
    pub device: String,
    pub exported_at: String,
    pub items: Vec<Item>,
    pub folders: Vec<Folder>,
}

#[derive(Debug, Clone, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct SyncStatus {
    pub dir: Option<String>,
    pub last_export: Option<String>,
    pub last_import: Option<String>,
    pub devices: usize,
    pub imported: usize,
    pub error: Option<String>,
    /// Rows of the other devices' snapshots merged so far, of how many — the
    /// progress bar. `total` is 0 when no merge is running.
    pub done: usize,
    pub total: usize,
}

/// Where the Mac's copy lives. Prefer the app's own iCloud container (what
/// the signed iOS app uses), else a plain folder in iCloud Drive. The dev
/// identity (data dir ending in `.dev`) gets its own folder so playing
/// around never touches the real library.
#[cfg(target_os = "macos")]
pub fn default_dir(data_dir: &Path) -> Option<PathBuf> {
    let dev = data_dir.file_name().and_then(|n| n.to_str()).map(|n| n.ends_with(".dev")).unwrap_or(false);
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    let mobile = home.join("Library/Mobile Documents");
    if !mobile.exists() {
        return None;
    }
    let container = mobile.join("iCloud~com~membox/Documents");
    if container.exists() {
        return Some(if dev { container.join("dev") } else { container });
    }
    let drive = mobile.join("com~apple~CloudDocs");
    drive.exists().then(|| drive.join(if dev { "membox-dev" } else { "membox" }))
}

#[cfg(not(target_os = "macos"))]
pub fn default_dir(_: &Path) -> Option<PathBuf> {
    None
}

/// What the person sets on an item, as `dispatch` stamps it
/// (`meta.edited.<field>`) and as a late copy is merged field by field.
pub(crate) const PERSON_FIELDS: [&str; 7] = ["title", "notes", "summary", "rating", "tags", "folderIds", "trashed"];

/// Whatever the person set on `from` more recently than on `into` goes
/// across, whole fields with their stamps: a tag removed or an item taken
/// out of Archive stays removed, and a rating does not drag an old title
/// along. A row's `updated_at` cannot decide this — a fetch or an agent run
/// moves it too. Returns whether anything crossed.
pub(crate) fn carry_person_fields(from: &Item, into: &mut Item) -> bool {
    let mut any = false;
    for f in PERSON_FIELDS {
        let at = |m: &serde_json::Value| m["edited"][f].as_str().unwrap_or("").to_string();
        if at(&from.meta) <= at(&into.meta) {
            continue;
        }
        match f {
            "title" => into.title = from.title.clone(),
            "notes" => into.notes = from.notes.clone(),
            "summary" => into.summary = from.summary.clone(),
            "rating" => into.rating = from.rating,
            // Which tags are the machine's travels with the list: a tag the
            // person re-added there must not come out marked automatic.
            "tags" => {
                into.tags = from.tags.clone();
                into.auto_tags = from.auto_tags.clone();
            }
            "folderIds" => into.folder_ids = from.folder_ids.clone(),
            _ => into.trashed = from.trashed,
        }
        into.user_edited |= from.user_edited;
        into.meta["edited"][f] = from.meta["edited"][f].clone();
        any = true;
    }
    any
}

impl Library {
    pub fn device_id(&self) -> String {
        let p = self.data_dir.join("device-id");
        if let Ok(s) = std::fs::read_to_string(&p) {
            let s = s.trim().to_string();
            if !s.is_empty() {
                return s;
            }
        }
        let id = crate::model::new_id("d");
        let _ = std::fs::write(&p, &id);
        id
    }

    pub(crate) fn sync_dir(&self) -> Option<PathBuf> {
        let s = self.settings();
        if !s.sync_enabled {
            return None;
        }
        s.sync_dir.map(PathBuf::from).or_else(|| default_dir(&self.data_dir))
    }

    /// Write this device's snapshot + missing thumbs. Cheap enough to run on
    /// every change (debounced by the caller).
    pub fn sync_export(&self) -> Result<(), String> {
        let Some(dir) = self.sync_dir() else { return Ok(()) };
        let devices = dir.join("devices");
        std::fs::create_dir_all(&devices).map_err(|e| format!("{}: {e}", devices.display()))?;
        let (items, folders) = {
            let db = self.db.lock();
            (db.all_items_for_sync().map_err(|e| e.to_string())?, db.all_folders_for_sync().map_err(|e| e.to_string())?)
        };
        // Thumbs only; content-addressed so a re-copy is a no-op.
        let blobs = dir.join("blobs");
        for rel in items.iter().filter_map(|i| i.thumb.as_deref()) {
            let dst = blobs.join(rel);
            if !dst.exists() {
                if let Some(parent) = dst.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                let _ = std::fs::copy(self.blob_path(rel), &dst);
            }
        }
        let shots = blobs.join("shots");
        for rel in items.iter().filter_map(|i| i.page_shot.as_deref()) {
            let (src, dst) = (self.blob_path(rel), shots.join(rel));
            if !dst.exists() && src.exists() {
                if let Some(parent) = dst.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                // Written aside and renamed, so iCloud never ships half a picture.
                let tmp = dst.with_extension("part");
                if shrink(&src, &tmp) || std::fs::copy(&src, &tmp).is_ok() {
                    let _ = std::fs::rename(&tmp, &dst);
                }
            }
        }
        let file = DeviceFile { device: self.device_id(), exported_at: crate::model::now(), items, folders };
        let path = devices.join(format!("{}.json", file.device));
        let tmp = devices.join(format!("{}.json.tmp", file.device));
        std::fs::write(&tmp, serde_json::to_vec(&file).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, &path).map_err(|e| e.to_string())?;
        let mut st = self.sync_status.lock();
        st.dir = Some(dir.display().to_string());
        st.last_export = Some(file.exported_at);
        Ok(())
    }

    /// Merge every other device's snapshot. Returns how many rows changed.
    pub fn sync_import(&self) -> Result<usize, String> {
        let Some(dir) = self.sync_dir() else { return Ok(0) };
        let devices = dir.join("devices");
        let me = self.device_id();
        let mut changed = 0;
        let mut seen = 0;
        let entries = match std::fs::read_dir(&devices) {
            Ok(e) => e,
            Err(_) => return Ok(0), // nothing synced yet
        };
        // Read every file first, so the bar knows its length before it moves.
        let files: Vec<DeviceFile> = entries
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| p.extension().map(|x| x == "json").unwrap_or(false) && p.file_stem().map(|s| s != me.as_str()).unwrap_or(false))
            .filter_map(|p| serde_json::from_slice::<DeviceFile>(&std::fs::read(&p).ok()?).ok())
            .collect();
        {
            // A new merge, a clean slate: what this one skips is the problem
            // now. The export after it leaves the field alone, or the Sync
            // sheet would never get to say a row was skipped.
            let mut st = self.sync_status.lock();
            st.error = None;
            st.done = 0;
            st.total = files.iter().map(|f| f.items.len()).sum();
        }
        for file in &files {
            seen += 1;
            changed += self.merge(file, &dir.join("blobs"))?;
        }
        let mut st = self.sync_status.lock();
        st.total = 0;
        st.dir = Some(dir.display().to_string());
        st.last_import = Some(crate::model::now());
        st.devices = seen;
        st.imported += changed;
        drop(st);
        if changed > 0 {
            self.changed();
        }
        Ok(changed)
    }

    fn merge(&self, file: &DeviceFile, blobs: &Path) -> Result<usize, String> {
        let mut n = 0;
        for f in &file.folders {
            let db = self.db.lock();
            let local = db.get_folder_for_sync(&f.id).map_err(|e| e.to_string())?;
            if local.map(|l| l.updated_at < f.updated_at).unwrap_or(true) {
                db.upsert_folder_for_sync(f).map_err(|e| e.to_string())?;
                n += 1;
            }
        }
        for it in &file.items {
            self.sync_status.lock().done += 1;
            // One row that will not write is that row's problem, not the
            // library's: a `?` here used to end the merge on the first bad
            // item and leave every row after it on the other device.
            match self.merge_item(it, blobs) {
                Ok(true) => n += 1,
                Ok(false) => {}
                Err(e) => {
                    log::warn!("sync: {} not merged: {e}", it.id);
                    self.sync_status.lock().error = Some(format!("{}: {e}", it.id));
                }
            }
        }
        Ok(n)
    }

    fn merge_item(&self, it: &crate::model::Item, blobs: &Path) -> Result<bool, String> {
        {
            let local = self.db.lock().get_item_for_sync(&it.id).map_err(|e| e.to_string())?;
            // Whether the bytes are here is not a function of the row's
            // version. iCloud hands a phone the snapshot first and the blob
            // whenever the download finishes, so the copy is tried on every
            // pass — not only when the row itself is stale. Dropping the thumb
            // on the one pass that raced the download used to lose it for
            // good: the row then carried the exporter's own `updated_at`, and
            // the test below is a strict `<`, so it was never looked at again.
            let thumb = it.thumb.as_deref().filter(|rel| self.pull_blob(rel, blobs)).map(str::to_string);
            let shot = it.page_shot.as_deref().filter(|rel| self.pull_blob(rel, &blobs.join("shots"))).map(str::to_string);
            let stale = local.as_ref().map(|l| l.updated_at < it.updated_at).unwrap_or(true);
            let flagged = |m: &serde_json::Value| m["needsAgent"].as_bool().unwrap_or(false);
            // A late result from the iPad: it fetched a page this device has
            // already fetched and filed. Ours is the finished one. Keep it,
            // and stamp it again so it is the row that travels back.
            // A deletion is not a late result: that one goes through.
            if let Some(l) = local.as_ref().filter(|l| stale && it.deleted_at.is_none() && flagged(&it.meta) && !flagged(&l.meta) && matches!(l.status.as_str(), "ready" | "queued" | "enriching")) {
                log::info!("sync: {} came back unfiled from another device — kept ours", l.id);
                // Ours for what the fetch and the agent made; theirs for
                // each field the person set there later.
                let mut keep = l.clone();
                carry_person_fields(it, &mut keep);
                let l = &keep;
                self.db.lock().save_item(l).map_err(|e| e.to_string())?;
                self.changed();
                return Ok(false);
            }
            if stale {
                let mut row = it.clone();
                row.thumb = thumb;
                row.page_shot = shot;
                // Only "pending" is fetch work for whoever has a browser. The
                // other three belong to the device that wrote them: it is on
                // the page ("fetching") or past it and filing ("queued",
                // "enriching"). With two fetching devices, taking those over
                // loads the page a second time while the first is still busy.
                // A fetch its device abandoned is picked up by age instead
                // (`requeue_waiting`).
                // Their row is the newer one, and it may be newer only for a
                // fetch or a filing: what the person set here since they last
                // set it there (an archive, a rating) stays. A row changed
                // that way is no longer theirs, so it is stamped as ours and
                // travels back.
                let ours = local.as_ref().filter(|_| it.deleted_at.is_none()).map_or(false, |l| carry_person_fields(l, &mut row));
                let waiting = !row.trashed && row.status == "pending";
                self.db.lock().upsert_item_for_sync(&row).map_err(|e| e.to_string())?;
                if ours {
                    self.db.lock().save_item(&row).map_err(|e| e.to_string())?;
                    self.changed();
                }
                // Something another device could not finish — the phone has no
                // browser, so everything it captures arrives "waiting for a
                // browser" (§7.3). This is the device that can: put it on the
                // queue, or it sits pending forever with nobody looking at it.
                // Fetched by a device with a browser and no agent (the iPad):
                // the page is read and only the filing is owed.
                self.adopt_handoff(row.clone());
                if waiting && self.browser.available() {
                    log::info!("sync: taking over {} ({})", row.id, row.status);
                    self.queue_fetch(&row.id);
                }
                return Ok(true);
            } else if let Some(mut row) = local.filter(|l| {
                (l.thumb.is_none() && thumb.is_some())
                    // Only the same version: a newer row here may have dropped
                    // its pan on purpose (the page became one screen).
                    || (l.page_shot.is_none() && shot.is_some() && l.updated_at == it.updated_at)
            }) {
                // The row is ours or a tie — only a picture was missing, so
                // fill that in and leave every other column alone. Overwriting
                // with `it` here would undo a newer edit made on this device.
                row.thumb = row.thumb.or(thumb);
                if row.updated_at == it.updated_at {
                    row.page_shot = row.page_shot.or(shot);
                }
                self.db.lock().upsert_item_for_sync(&row).map_err(|e| e.to_string())?;
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Make `rel` local if it is not already; true when the bytes are here.
    fn pull_blob(&self, rel: &str, blobs: &Path) -> bool {
        let dst = self.blob_path(rel);
        if dst.exists() {
            return true;
        }
        let src = blobs.join(rel);
        if !src.exists() || dataless(&src) {
            return false;
        }
        if let Some(parent) = dst.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        std::fs::copy(&src, &dst).is_ok()
    }
}

/// The page shot as the other devices get it. macOS only — the one place a
/// page shot is taken; anywhere else (or if sips fails) the caller copies.
fn shrink(src: &Path, dst: &Path) -> bool {
    cfg!(target_os = "macos")
        && std::process::Command::new("/usr/bin/sips")
            .args(["-s", "format", "jpeg", "-s", "formatOptions", "70", "--resampleWidth", "1200"])
            .arg(src)
            .arg("--out")
            .arg(dst)
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false)
}

/// A file iCloud has listed but not downloaded. Copying one blocks until the
/// download finishes — a merge that copied each thumb as it went sat for
/// minutes on the first item of a fresh iPad. The row lands now; the app asks
/// iCloud for the pictures and a later pass picks them up (`merge_item`'s
/// thumb-only branch).
#[cfg(any(target_os = "ios", target_os = "macos"))]
fn dataless(p: &Path) -> bool {
    #[cfg(target_os = "ios")]
    use std::os::ios::fs::MetadataExt;
    #[cfg(target_os = "macos")]
    use std::os::macos::fs::MetadataExt;
    const SF_DATALESS: u32 = 0x4000_0000;
    std::fs::symlink_metadata(p).map(|m| m.st_flags() & SF_DATALESS != 0).unwrap_or(false)
}
#[cfg(not(any(target_os = "ios", target_os = "macos")))]
fn dataless(_: &Path) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use crate::browser::NoBrowser;
    use crate::model::CaptureInput;
    use crate::Library;
    use serde_json::json;
    use std::sync::Arc;

    /// Cannot actually fetch, but says a browser is here — enough to make this
    /// library the one that takes work off the queue. Records what it was asked
    /// to load so a test can prove the hand-off happened.
    struct RecordingBrowser(Arc<parking_lot::Mutex<Vec<String>>>);
    impl crate::browser::Browser for RecordingBrowser {
        fn navigate(&self, url: &str) -> crate::browser::Result<()> {
            self.0.lock().push(url.to_string());
            Err(crate::browser::BrowserError("recorded".into()))
        }
        fn eval(&self, _: &str) -> crate::browser::Result<String> {
            Err(crate::browser::BrowserError("recorded".into()))
        }
        fn snapshot_png(&self, _: bool) -> crate::browser::Result<Vec<u8>> {
            Err(crate::browser::BrowserError("recorded".into()))
        }
    }

    fn lib(sync: &std::path::Path) -> Arc<Library> {
        let dir = tempfile::tempdir().unwrap();
        let l = Library::open(dir.path(), Arc::new(NoBrowser)).unwrap();
        l.dispatch("settings", json!({ "syncEnabled": true, "syncDir": sync.display().to_string() })).unwrap();
        std::mem::forget(dir);
        l
    }

    #[test]
    fn two_devices_converge_through_a_shared_folder() {
        let shared = tempfile::tempdir().unwrap();
        let a = lib(shared.path());
        let b = lib(shared.path());
        assert_ne!(a.device_id(), b.device_id());

        // A captures, B sees it.
        let id = a.capture(CaptureInput { text: "a note from A".into(), ..Default::default() }).unwrap();
        a.sync_export().unwrap();
        assert_eq!(b.sync_import().unwrap(), 1);
        assert_eq!(b.db.lock().get_item(&id).unwrap().unwrap().title, "a note from A");
        // The bar ran to the end and put itself away.
        let st = b.sync_status.lock().clone();
        assert_eq!((st.done, st.total), (1, 0));

        // B edits later, A takes B's version.
        std::thread::sleep(std::time::Duration::from_millis(5));
        b.dispatch("update", json!({ "id": id, "patch": { "title": "renamed on B" } })).unwrap();
        b.sync_export().unwrap();
        assert!(a.sync_import().unwrap() >= 1);
        assert_eq!(a.db.lock().get_item(&id).unwrap().unwrap().title, "renamed on B");

        // A's stale export must not undo B's edit.
        a.sync_export().unwrap();
        b.sync_import().unwrap();
        assert_eq!(b.db.lock().get_item(&id).unwrap().unwrap().title, "renamed on B");

        // Deleting on A propagates as a tombstone.
        std::thread::sleep(std::time::Duration::from_millis(5));
        a.dispatch("deleteForever", json!({ "ids": [id] })).unwrap();
        a.sync_export().unwrap();
        b.sync_import().unwrap();
        assert!(b.db.lock().get_item(&id).unwrap().is_none());
        assert_eq!(b.snapshot().unwrap().items.len(), 0);

        // Folders travel too.
        let fid = b.create_folder("From B", None, Some("🅱️"), false).unwrap();
        b.sync_export().unwrap();
        a.sync_import().unwrap();
        assert!(a.db.lock().all_folders().unwrap().iter().any(|f| f.id == fid));
    }

    /// A link saved on the phone must not wait for the Mac to be restarted.
    ///
    /// The phone has no browser (§7.3), so it captures the URL as `pending` and
    /// sends it on. `open` re-queues mid-flight rows for a *previous* run, but
    /// a desktop that is already running used to merely write the row — nobody
    /// ever looked at it again.
    #[test]
    fn a_link_the_phone_could_not_fetch_is_taken_over_by_the_desktop() {
        let shared = tempfile::tempdir().unwrap();
        let phone = lib(shared.path()); // NoBrowser, like the real thing

        let seen = Arc::new(parking_lot::Mutex::new(Vec::new()));
        let dir = tempfile::tempdir().unwrap();
        let desk = Library::open(dir.path(), Arc::new(RecordingBrowser(seen.clone()))).unwrap();
        desk.dispatch("settings", json!({ "syncEnabled": true, "syncDir": shared.path().display().to_string() })).unwrap();
        std::mem::forget(dir);

        let id = phone
            .capture(CaptureInput { text: "https://example.com/saved-on-my-phone".into(), ..Default::default() })
            .unwrap();
        assert_eq!(phone.db.lock().get_item(&id).unwrap().unwrap().status, "pending");

        phone.sync_export().unwrap();
        assert_eq!(desk.sync_import().unwrap(), 1);

        // The desktop's worker should pick it up on its own.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            if seen.lock().iter().any(|u| u.contains("saved-on-my-phone")) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        panic!("the desktop never tried to fetch the phone's link: {:?}", seen.lock());
    }

    /// The iPad has a browser and no agent: what it fetches is flagged for a
    /// device that can file it, and a second device that cannot must leave it
    /// alone, or the two pass the row back and forth for ever.
    #[test]
    fn a_fetch_without_an_agent_asks_for_one_and_only_an_agent_host_answers() {
        let shared = tempfile::tempdir().unwrap();
        let open = |seen: &Arc<parking_lot::Mutex<Vec<String>>>| {
            let dir = tempfile::tempdir().unwrap();
            let l = Library::open(dir.path(), Arc::new(RecordingBrowser(seen.clone()))).unwrap();
            l.dispatch("settings", json!({ "agent": "off", "syncEnabled": true, "syncDir": shared.path().display().to_string() })).unwrap();
            std::mem::forget(dir);
            l
        };
        let other_seen = Arc::new(parking_lot::Mutex::new(Vec::new()));
        // A browser that reads the page: only a fetch that got something is
        // handed on. (No picture — the text is enough for an agent.)
        struct ReadingBrowser;
        impl crate::browser::Browser for ReadingBrowser {
            fn navigate(&self, _: &str) -> crate::browser::Result<()> {
                Ok(())
            }
            fn eval(&self, _: &str) -> crate::browser::Result<String> {
                Ok(r#"{"title":"A page","text":"words on the page","height":800,"links":[]}"#.into())
            }
            fn snapshot_png(&self, _: bool) -> crate::browser::Result<Vec<u8>> {
                Err(crate::browser::BrowserError("no picture".into()))
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let pad = Library::open(dir.path(), Arc::new(ReadingBrowser)).unwrap();
        pad.dispatch("settings", json!({ "agent": "off", "syncEnabled": true, "syncDir": shared.path().display().to_string() })).unwrap();
        std::mem::forget(dir);
        pad.agent_host.store(false, std::sync::atomic::Ordering::Relaxed); // as ffi.rs opens it on iOS
        let other = open(&other_seen); // a Mac with the agent switched off
        crate::seed::seed(&other).unwrap(); // somewhere for the rule to file into

        let id = pad.capture(CaptureInput { text: "https://example.com/read-on-the-sofa".into(), ..Default::default() }).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let done = loop {
            let it = pad.db.lock().get_item(&id).unwrap().unwrap();
            if matches!(it.status.as_str(), "ready" | "failed") {
                break it;
            }
            assert!(std::time::Instant::now() < deadline, "the fetch never finished: {}", it.status);
            std::thread::sleep(std::time::Duration::from_millis(20));
        };
        assert_eq!(done.meta["needsAgent"], json!(true));

        pad.sync_export().unwrap();
        assert_eq!(other.sync_import().unwrap(), 1);
        std::thread::sleep(std::time::Duration::from_millis(300));
        assert!(other_seen.lock().is_empty(), "a hand-off is filing work, never a second fetch: {:?}", other_seen.lock());
        // With its agent off, the Mac answers with the rule, as for its own saves.
        let filed = other.db.lock().get_item(&id).unwrap().unwrap();
        assert!(filed.meta["needsAgent"].is_null());
        assert!(!filed.folder_ids.is_empty(), "filed by rule");
    }

    /// A row the Mac is filing ("queued") reaches a device with a browser
    /// and no agent. That is not fetch work.
    #[test]
    fn a_hand_off_in_progress_is_not_fetched_again() {
        let shared = tempfile::tempdir().unwrap();
        let mac = lib(shared.path());
        let seen = Arc::new(parking_lot::Mutex::new(Vec::new()));
        let dir = tempfile::tempdir().unwrap();
        let pad = Library::open(dir.path(), Arc::new(RecordingBrowser(seen.clone()))).unwrap();
        pad.dispatch("settings", json!({ "agent": "off", "syncEnabled": true, "syncDir": shared.path().display().to_string() })).unwrap();
        std::mem::forget(dir);

        let id = mac.capture(CaptureInput { text: "https://example.com/being-filed".into(), ..Default::default() }).unwrap();
        let mut row = mac.db.lock().get_item(&id).unwrap().unwrap();
        // Flagged or not: "queued" is the Mac filing it, never fetch work.
        row.status = "queued".into();
        mac.db.lock().save_item(&row).unwrap();
        mac.sync_export().unwrap();
        assert_eq!(pad.sync_import().unwrap(), 1);
        std::thread::sleep(std::time::Duration::from_millis(300));
        assert!(seen.lock().is_empty(), "the iPad loaded a page that was only waiting for an agent: {:?}", seen.lock());
    }

    /// The Mac's finished row is newer than the iPad's copy, where the item
    /// was archived meanwhile. The filing arrives; the archive stays.
    #[test]
    fn a_newer_row_does_not_undo_an_edit_made_here() {
        let shared = tempfile::tempdir().unwrap();
        let (mac, pad) = (lib(shared.path()), lib(shared.path()));
        let id = pad.capture(CaptureInput { text: "https://example.com/archived-meanwhile".into(), ..Default::default() }).unwrap();
        pad.sync_export().unwrap();
        mac.sync_import().unwrap();

        pad.dispatch("addToFolder", json!({ "ids": [id], "folderId": Library::ARCHIVE_FOLDER })).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(5));
        let mut filed = mac.db.lock().get_item(&id).unwrap().unwrap();
        filed.status = "ready".into();
        filed.summary = Some("filed by the agent".into());
        mac.db.lock().save_item(&filed).unwrap();
        mac.sync_export().unwrap();
        pad.sync_import().unwrap();

        let got = pad.db.lock().get_item(&id).unwrap().unwrap();
        assert_eq!(got.summary.as_deref(), Some("filed by the agent"));
        assert!(got.folder_ids.contains(&Library::ARCHIVE_FOLDER.to_string()), "the archive made here stays");
    }

    /// The Mac fetched and filed a link; the iPad, which had not synced yet,
    /// fetched it too and its unfiled copy arrives later and newer. It must
    /// not replace the filed one (and so never earns a second agent run).
    #[test]
    fn a_late_unfiled_copy_does_not_replace_the_filed_one() {
        let shared = tempfile::tempdir().unwrap();
        let (mac, pad) = (lib(shared.path()), lib(shared.path()));
        let id = pad.capture(CaptureInput { text: "https://example.com/fetched-twice".into(), ..Default::default() }).unwrap();
        pad.sync_export().unwrap();
        mac.sync_import().unwrap();

        let mut filed = mac.db.lock().get_item(&id).unwrap().unwrap();
        filed.status = "ready".into();
        filed.summary = Some("filed by the agent".into());
        mac.db.lock().save_item(&filed).unwrap();

        std::thread::sleep(std::time::Duration::from_millis(5));
        let mut late = pad.db.lock().get_item(&id).unwrap().unwrap();
        late.status = "ready".into();
        late.meta["needsAgent"] = json!(true);
        pad.db.lock().save_item(&late).unwrap();
        // Rated on the iPad before it synced: the person's, and the newest.
        pad.dispatch("setRating", json!({ "id": id, "rating": 4 })).unwrap();
        pad.sync_export().unwrap();
        // The clocks are in milliseconds and the merge wants a later one.
        std::thread::sleep(std::time::Duration::from_millis(5));
        mac.sync_import().unwrap();

        let kept = mac.db.lock().get_item(&id).unwrap().unwrap();
        assert_eq!(kept.summary.as_deref(), Some("filed by the agent"));
        assert!(kept.meta["needsAgent"].is_null());
        assert_eq!(kept.rating, 4, "what the person did on the iPad is kept");
        assert_eq!(kept.title, filed.title, "and only that: the rating does not bring the iPad's other fields");

        // ...and the filed row is the one the iPad ends up with.
        mac.sync_export().unwrap();
        pad.sync_import().unwrap();
        assert_eq!(pad.db.lock().get_item(&id).unwrap().unwrap().summary.as_deref(), Some("filed by the agent"));
    }

    /// A thumb that iCloud has not materialised yet must not be lost for good.
    ///
    /// On a phone the shared `blobs/` arrive as placeholders, so at merge time
    /// `src.exists()` is false and the row is written with `thumb = None`. The
    /// file lands seconds later — but the row now carries the *same*
    /// `updated_at` as the exporter's, and the merge test is a strict `<`, so
    /// it is never reconsidered and the tile stays blank for good.
    #[test]
    fn a_thumb_that_arrives_late_still_reaches_the_other_device() {
        let shared = tempfile::tempdir().unwrap();
        let a = lib(shared.path());
        let b = lib(shared.path());

        let png = {
            use base64::Engine;
            let mut v = b"\x89PNG\r\n\x1a\n".to_vec();
            v.extend_from_slice(&[7u8; 64]);
            base64::engine::general_purpose::STANDARD.encode(v)
        };
        let id = a
            .capture(CaptureInput { image_base64: Some(png), ..Default::default() })
            .unwrap();
        let rel = a.db.lock().get_item(&id).unwrap().unwrap().thumb.unwrap();

        a.sync_export().unwrap();
        assert!(shared.path().join("blobs").join(&rel).exists(), "export publishes the thumb");

        // iCloud has not handed the phone the bytes yet: the name is there in
        // the snapshot, the file is not.
        std::fs::remove_file(shared.path().join("blobs").join(&rel)).unwrap();
        assert_eq!(b.sync_import().unwrap(), 1);
        assert_eq!(b.db.lock().get_item(&id).unwrap().unwrap().thumb, None, "nothing to copy yet");

        // …and now it lands, exactly as startDownloadingUbiquitousItem finishes.
        let dst = shared.path().join("blobs").join(&rel);
        std::fs::create_dir_all(dst.parent().unwrap()).unwrap();
        std::fs::copy(a.blob_path(&rel), &dst).unwrap();

        b.sync_import().unwrap();
        assert_eq!(
            b.db.lock().get_item(&id).unwrap().unwrap().thumb,
            Some(rel),
            "the thumb must come back once iCloud materialises it"
        );
    }

    /// The pan travels: the phone and the iPad get the page shot (as the
    /// shrunk copy under `blobs/shots/`), and a shot that lands after the row
    /// is filled in on a later pass like a late thumb.
    #[test]
    fn a_page_shot_reaches_the_other_device() {
        let shared = tempfile::tempdir().unwrap();
        let a = lib(shared.path());
        let b = lib(shared.path());
        let id = a.capture(CaptureInput { text: "a note".into(), ..Default::default() }).unwrap();
        let rel = a.put_blob(b"not really a png", "png").unwrap();
        let mut row = a.db.lock().get_item_for_sync(&id).unwrap().unwrap();
        row.page_shot = Some(rel.clone());
        a.db.lock().upsert_item_for_sync(&row).unwrap();

        a.sync_export().unwrap();
        let shared_shot = shared.path().join("blobs/shots").join(&rel);
        assert!(shared_shot.exists(), "export publishes the shot");
        let bytes = std::fs::read(&shared_shot).unwrap();
        std::fs::remove_file(&shared_shot).unwrap();
        b.sync_import().unwrap();
        assert_eq!(b.db.lock().get_item(&id).unwrap().unwrap().page_shot, None, "not downloaded yet");

        std::fs::write(&shared_shot, bytes).unwrap();
        b.sync_import().unwrap();
        assert_eq!(b.db.lock().get_item(&id).unwrap().unwrap().page_shot, Some(rel.clone()));
        assert!(b.blob_path(&rel).exists());
    }
}
