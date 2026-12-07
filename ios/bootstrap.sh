#!/usr/bin/env bash
# Bootstrap the iOS app: build the Rust core xcframework, vendor the Swift
# binding, copy the brand assets, generate the Xcode project.
# Run after a fresh checkout and whenever the FFI surface or the icon changes.
set -euo pipefail
cd "$(dirname "$0")" # ios/
[ -x "$HOME/.cargo/bin/rustup" ] && export PATH="$HOME/.cargo/bin:$PATH"

echo "▸ 1/3 building the shared Rust core xcframework"
../core/build-ios-xcframework.sh

echo "▸ 2/3 vendoring the Swift binding + brand assets"
mkdir -p Generated Assets.xcassets
cp ../target/uniffi-swift/membox_core.swift Generated/membox_core.swift
rm -rf Assets.xcassets/AppIcon.appiconset Assets.xcassets/LaunchBackground.colorset Assets.xcassets/LaunchMark.imageset
cp -R ../brand/generated/ios/AppIcon.appiconset ../brand/generated/ios/LaunchBackground.colorset ../brand/generated/ios/LaunchMark.imageset Assets.xcassets/
# Apple Vision Pro wants a layered icon and draws the depth itself: the flat
# icon at the back, two clear layers in front of it.
V=Assets.xcassets/AppIcon-vision.solidimagestack
rm -rf "$V"
python3 - "$V" ../brand/generated/ios/AppIcon.appiconset/icon-1024.png <<'PY'
import os, shutil, struct, sys, zlib
out, icon = sys.argv[1:]
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
clear = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, 6, 0, 0, 0))
         + chunk(b"IDAT", zlib.compress((b"\0" + b"\0" * 4096) * 1024, 9)) + chunk(b"IEND", b""))
info = '"info":{"author":"xcode","version":1}'
layers = ["Front", "Middle", "Back"]
os.makedirs(out)
open(f"{out}/Contents.json", "w").write('{%s,"layers":[%s]}' % (info, ",".join('{"filename":"%s.solidimagestacklayer"}' % l for l in layers)))
for l in layers:
    d = f"{out}/{l}.solidimagestacklayer/Content.imageset"
    os.makedirs(d)
    open(f"{out}/{l}.solidimagestacklayer/Contents.json", "w").write("{%s}" % info)
    name = "icon.png" if l == "Back" else "clear.png"
    if l == "Back": shutil.copy(icon, f"{d}/{name}")
    else: open(f"{d}/{name}", "wb").write(clear)
    open(f"{d}/Contents.json", "w").write('{"images":[{"idiom":"vision","scale":"2x","filename":"%s"}],%s}' % (name, info))
PY
[ -f Assets.xcassets/Contents.json ] || echo '{ "info" : { "author" : "membox", "version" : 1 } }' > Assets.xcassets/Contents.json

echo "▸ 3/3 generating the Xcode project"
xcodegen generate

echo "✓ bootstrapped — ./build.sh to build+run on the simulator, or open Membox.xcodeproj"
