# membox iOS

SwiftUI over the shared Rust core (UniFFI). Same SQLite, same `dispatch`
action names as the desktop.

```sh
./bootstrap.sh   # builds ../target/MemboxCore.xcframework, vendors the Swift
                 # binding + brand assets, runs xcodegen
./build.sh       # build for the simulator, install, launch
```

- `Sources/Store.swift` — the core behind an `ObservableObject`; the change
  listener refreshes a whole-library snapshot. The library opens on a detached
  task, so the UI says "Opening your library…" until it lands.
- `Sources/CloudSync.swift` — pulls the other devices' iCloud snapshots
  (materialising placeholders first) and pushes this one.
- `ShareExtension/` — "Add to membox" in the share sheet, into the same
  library in the App Group container.

- `Sources/DeskView.swift` — the iPad at full width: the Mac's sidebar, grid
  and inspector. A narrow Split View falls back to the phone's stack.

`../bin/ios-release --upload` puts a build on TestFlight (iPhone and iPad);
`./deploy-device.sh` is the quick lane to a paired device.

- `Sources/PageBrowser.swift`: the iPad's own browser. It loads, reads and
  screenshots a saved link; the Mac files it later without loading it again.
- `Sources/VisionDeck.swift`: Apple Vision Pro, the same target. A deck of
  saves, the page in a window, and an immersive arc.

`../bin/ios-ota` (add `vision` for Apple Vision Pro) puts a development build
on an install page on this Mac's Tailscale name.

The phone and Apple Vision Pro are viewers: they open the core with no browser, so a link
captured there waits for the Mac or the iPad to fetch it.

Signing uses `DEVELOPMENT_TEAM` in `project.yml` — set it to your own Apple
team id before `bootstrap.sh`.
