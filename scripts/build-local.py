#!/usr/bin/env python3
"""Build a native, ad-hoc signed app using Apple's Command Line Tools.

Xcode normally generates Item's Core Data class and compiles resources.
For this path, generate that class and reuse only the unchanged resource files
already tracked in the repository's app bundle. Never reuse its executable.
"""
from pathlib import Path
import argparse
import plistlib
import shutil
import subprocess

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--output", type=Path, default=root / "build/DockAnchor.app")
args = parser.parse_args()
app = args.output.resolve()
if app.name != "DockAnchor.app":
    parser.error("output must end with DockAnchor.app")
build = root / ".build/local"
build.mkdir(parents=True, exist_ok=True)
macos = app / "Contents/MacOS"
resources = app / "Contents/Resources"
macos.mkdir(parents=True, exist_ok=True)
resources.mkdir(parents=True, exist_ok=True)

for name in ("AppIcon.icns", "Assets.car", "DockAnchor.momd"):
    source = root / "DockAnchor.app/Contents/Resources" / name
    target = resources / name
    if source.is_dir():
        shutil.copytree(source, target, dirs_exist_ok=True)
    else:
        shutil.copy2(source, target)

item = build / "Item+CoreData.swift"
item.write_text('''import CoreData
@objc(Item)
public class Item: NSManagedObject {
    @NSManaged public var timestamp: Date?
}
''')
# The macOS 27 CLT SDK references SwiftUIMacros plugins shipped only in Xcode.
# The installed 26.5 SDK retains the compatible State property wrapper.
compatible_sdk = Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk")
sdk = str(compatible_sdk) if compatible_sdk.exists() else subprocess.check_output(
    ["xcrun", "--show-sdk-path"], text=True).strip()
sources = sorted((root / "DockAnchor").glob("*.swift"))
command = ["xcrun", "swiftc", "-swift-version", "5", "-O", "-whole-module-optimization",
           "-D", "DOCKANCHOR_COMMAND_LINE_BUILD", "-sdk", sdk,
           "-target", "arm64-apple-macosx15.4", "-module-name", "DockAnchor",
           "-module-cache-path", str(build / "module-cache"),
           *map(str, sources), str(item), "-o", str(macos / "DockAnchor")]
subprocess.run(command, check=True)
info = plistlib.loads((root / "DockAnchor/Info.plist").read_bytes())
info.update({
    "CFBundleDevelopmentRegion": "en",
    "CFBundleExecutable": "DockAnchor",
    "CFBundleIconFile": "AppIcon.icns",
    "CFBundleIdentifier": "bfaulk96.DockAnchor",
    "CFBundleName": "DockAnchor",
    "CFBundleDisplayName": "DockAnchor",
    "CFBundleShortVersionString": "2.1.0",
    "CFBundleVersion": "21001",
    "LSMinimumSystemVersion": "15.4",
    "LSApplicationCategoryType": "public.app-category.productivity",
    "DockAnchorLocalBuild": True,
})
with (app / "Contents/Info.plist").open("wb") as file:
    plistlib.dump(info, file)
(app / "Contents/PkgInfo").write_bytes(b"APPL????")
subprocess.run(["codesign", "--force", "--sign", "-", "--options", "runtime",
                "--identifier", "bfaulk96.DockAnchor", str(app)], check=True)
subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
print(app)
