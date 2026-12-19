"""Check privacy manifest packaging in the unsigned iOS app before signing."""

from pathlib import Path
import plistlib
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


def read_manifest(path):
    try:
        data = plistlib.loads(path.read_bytes())
    except (OSError, ValueError, ExpatError, plistlib.InvalidFileException) as error:
        sys.exit(f"Cannot read {path}: {error}")
    if not isinstance(data, dict):
        sys.exit(f"Expected a privacy manifest dictionary in {path}")
    return data


def verify(app):
    filename = "PrivacyInfo.xcprivacy"
    root = Path(__file__).resolve().parents[3]
    if read_manifest(app / filename) != read_manifest(root / "flutter/ios/Runner" / filename):
        sys.exit(f"Runner privacy manifest mismatch in {app}")

    missing = []
    for sdk in SDKS:
        framework = app / "Frameworks" / f"{sdk}.framework"
        # CocoaPods can put an SDK's manifest inside its own resource bundle.
        manifests = list(framework.rglob(filename))
        if not manifests:
            missing.append(sdk)
        for manifest in manifests:
            read_manifest(manifest)
    if missing:
        sys.exit(f"Missing SDK privacy manifests in {app}: {', '.join(missing)}")
    print(f"Verified privacy manifest packaging for Runner and {len(SDKS)} SDKs")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: verify.py /path/to/Runner.app")
    verify(Path(sys.argv[1]))
