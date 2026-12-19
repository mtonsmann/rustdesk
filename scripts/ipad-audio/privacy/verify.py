"""Check minimum OS versions and privacy manifests before signing the iOS app."""

from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError

# Dynamic SDKs in this build, including path_provider and wakelock successors.
# https://developer.apple.com/support/third-party-SDK-requirements/
SDKS = (
    "Flutter", "device_info_plus", "DKImagePickerController", "DKPhotoGallery",
    "file_picker", "FMDB", "image_picker_ios", "package_info_plus",
    "path_provider_foundation", "SDWebImage", "sqflite", "SwiftyGif",
    "url_launcher_ios", "video_player_avfoundation", "wakelock_plus",
)


def read_plist(path):
    try:
        data = plistlib.loads(path.read_bytes())
    except (OSError, ValueError, ExpatError, plistlib.InvalidFileException) as error:
        sys.exit(f"Cannot read {path}: {error}")
    if not isinstance(data, dict):
        sys.exit(f"Expected a property list dictionary in {path}")
    return data


def verify_minimum_os(bundle):
    info = read_plist(bundle / "Info.plist")
    executable = bundle / info["CFBundleExecutable"]
    declared = info.get("MinimumOSVersion")
    try:
        output = subprocess.check_output(
            ["xcrun", "vtool", "-show-build", str(executable)], text=True
        )
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Cannot inspect {executable}: {error}")
    versions = set(re.findall(r"^\s*minos\s+([\d.]+)", output, re.MULTILINE))
    if versions != {declared}:
        sys.exit(f"{bundle.name} declares MinimumOSVersion {declared}, "
                 f"but Mach-O minos is {', '.join(sorted(versions)) or 'missing'}")
    print(f"{bundle.name} MinimumOSVersion matches Mach-O minos {declared}")


def verify(app):
    verify_minimum_os(app)
    # Flutter 3.24.5 compiles App.framework for iOS 12 independently of Runner.
    # https://github.com/flutter/flutter/pull/178253
    verify_minimum_os(app / "Frameworks/App.framework")
    filename = "PrivacyInfo.xcprivacy"
    root = Path(__file__).resolve().parents[3]
    if read_plist(app / filename) != read_plist(root / "flutter/ios/Runner" / filename):
        sys.exit(f"Runner privacy manifest mismatch in {app}")

    missing = []
    for sdk in SDKS:
        framework = app / "Frameworks" / f"{sdk}.framework"
        # CocoaPods can put an SDK's manifest inside its own resource bundle.
        manifests = list(framework.rglob(filename))
        if not manifests:
            missing.append(sdk)
        for manifest in manifests:
            read_plist(manifest)
    if missing:
        sys.exit(f"Missing SDK privacy manifests in {app}: {', '.join(missing)}")
    print(f"Verified privacy manifest packaging for Runner and {len(SDKS)} SDKs")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: verify.py /path/to/Runner.app")
    verify(Path(sys.argv[1]))
