#!/usr/bin/env python3
"""Package an approved, already Developer ID-signed Atelier app without signing or uploading it."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
from datetime import datetime, timezone

EXECUTABLE_NAME = "AtelierFrancais-Direct"
APP_NAME = EXECUTABLE_NAME + ".app"
VOLUME_NAME = "Atelier Francais Direct"
ARCHITECTURES = {"arm64", "x86_64"}
PROVENANCE = (Path(__file__).resolve().parents[1] /
              "Modules/AtelierSpeech/Sources/AtelierSpeech/Resources/Recordings/provenance.json")
RESOURCES = {
    "AppIcon.icns", "Assets.car", "PrivacyInfo.xcprivacy", "automatic-voice-policy.json",
    "bundled-course-catalog.json", "course-download-catalog.json", "course.json", "atelier-a1-extended.json",
    "atelier-a2-b1-extended.json", "daily-reading-translations.json", "vocabulary-ipa.json",
    "en.lproj/Localizable.strings", "zh-Hans.lproj/Localizable.strings",
}
AUDIO_EXTENSIONS = {".aac", ".aif", ".aiff", ".caf", ".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav"}
CLOUD_IDS = "com.apple.developer.icloud-container-identifiers"
CLOUD_SERVICES = "com.apple.developer.icloud-services"
CLOUD_ENV = "com.apple.developer.icloud-container-environment"
APP_ID = "com.apple.application-identifier"
TEAM_ID = "com.apple.developer.team-identifier"
KEYCHAIN_GROUPS = "keychain-access-groups"
SANDBOX_GRANTS = ("com.apple.security.app-sandbox", "com.apple.security.network.client",
                  "com.apple.security.files.user-selected.read-write")
DISABLED_GRANTS = ("get-task-allow", "com.apple.security.get-task-allow")


class PackagingError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise PackagingError(message)


def run(*command):
    result = subprocess.run(command, check=False, stdin=subprocess.DEVNULL, capture_output=True,
                            env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        raise PackagingError(f"{Path(command[0]).name} {command[1]} failed (exit {result.returncode}).")
    return result


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def manifest(app):
    """Check this app-only bundle and fingerprint its files and modes before and after imaging."""
    result = {}
    todo = [app]
    while todo:
        path = todo.pop()
        relative = path.relative_to(app).as_posix()
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            require(mode & 0o005 == 0o005, f"Directory is not readable/traversable by other users: {relative}")
            todo.extend(path.iterdir())
            result[relative] = ("directory", stat.S_IMODE(mode))
        elif stat.S_ISREG(mode):
            require(mode & 0o004, f"File is not readable by other users: {relative}")
            result[relative] = (sha256(path), stat.S_IMODE(mode))
        else:
            raise PackagingError(f"Unexpected symlink or special file in the app-only bundle: {relative}")
    return result


def verify_bundle(app, files, args):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    require(info.get("CFBundlePackageType") == "APPL" and info.get("CFBundleSupportedPlatforms") == ["MacOSX"],
            "Expected a native macOS application, not a package, iOS or Catalyst product.")
    require(info.get("CFBundleIdentifier") == args.bundle_id, "Export does not have the approved bundle ID.")
    require(info.get("CFBundleShortVersionString") == args.version and info.get("CFBundleVersion") == args.build,
            "Export does not have the approved version/build.")
    cloud_enabled = info.get("AtelierCloudEnabled")
    require((cloud_enabled is True or cloud_enabled == "YES") and info.get("AtelierCloudContainer") == args.container,
            "Export is cloud-off or uses the wrong container; there is no guest-only fallback.")
    executable = info.get("CFBundleExecutable")
    require(executable == EXECUTABLE_NAME, f"Expected the direct-distribution executable {EXECUTABLE_NAME}.")
    executable = contents / "MacOS" / executable
    executable_mode = files.get(f"Contents/MacOS/{EXECUTABLE_NAME}", (None, 0))[1]
    require(executable.is_file() and executable_mode & 0o001, "Main executable is missing or not executable by other users.")

    provenance = json.loads(PROVENANCE.read_text(encoding="utf-8"))
    old_recordings = {clip["sha256"] for pack in provenance["packs"] for clip in pack["clips"]}
    require(old_recordings, "No historical recording fingerprints were found.")
    for relative, (digest, _) in files.items():
        path = Path(relative)
        excluded = {"recordings", "atelierspeech_atelierspeech.bundle", "provenance.json"} & {
            part.casefold() for part in path.parts
        }
        require(not excluded and path.suffix.casefold() not in AUDIO_EXTENSIONS and digest not in old_recordings,
                f"Unapproved recording payload: {relative}")
    actual_resources = {
        path.removeprefix("Contents/Resources/") for path, (digest, _) in files.items()
        if path.startswith("Contents/Resources/") and digest != "directory"
    }
    require(actual_resources == RESOURCES, "The resource files differ from the approved app-only inventory.")
    require(set(p.name for p in contents.iterdir()) <=
            {"Info.plist", "MacOS", "PkgInfo", "Resources", "_CodeSignature", "embedded.provisionprofile"} and
            set(p.name for p in executable.parent.iterdir()) == {executable.name},
            "Unexpected helper, framework or other top-level content in the app-only export.")

    require(set(run("/usr/bin/xcrun", "lipo", "-archs", executable).stdout.decode().split()) == ARCHITECTURES,
            "The main executable must be universal (arm64 and x86_64).")
    profile = contents / "embedded.provisionprofile"
    require(profile.is_file(), "The CloudKit app is missing its embedded Developer ID provisioning profile.")
    profile = plistlib.loads(run("/usr/bin/security", "cms", "-D", "-i", profile).stdout)
    expiry = profile.get("ExpirationDate")
    require(profile.get("ProvisionsAllDevices") is True and not profile.get("ProvisionedDevices") and
            profile.get("TeamIdentifier") == [args.team_id] and isinstance(expiry, datetime) and
            expiry.replace(tzinfo=timezone.utc) > datetime.now(timezone.utc),
            "Profile must be unexpired, all-device Developer ID provisioning from the approved team.")
    allowed = profile["Entitlements"]
    app_id = allowed.get(APP_ID)
    containers = allowed.get(CLOUD_IDS)
    services = allowed.get(CLOUD_SERVICES)
    environments = allowed.get(CLOUD_ENV)
    # Apple can use a scalar wildcard in the profile allowlist, not in the signed app's grants.
    allows_cloudkit = services == "*" or (isinstance(services, list) and "CloudKit" in services)
    require(isinstance(app_id, str) and re.fullmatch(r"[A-Z0-9]{10}\." + re.escape(args.bundle_id), app_id) and
            allowed.get(TEAM_ID) == args.team_id and isinstance(containers, list) and args.container in containers and
            allows_cloudkit and
            (environments == "Production" or isinstance(environments, list) and "Production" in environments),
            "Profile does not authorize this explicit App ID and Production CloudKit container.")

    # Use a Developer ID certificate requirement, not the export's potentially dual-channel designated requirement.
    requirement = (f'anchor apple generic and identifier "{args.bundle_id}" and '
                   'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                   f'certificate leaf[subject.OU] = "{args.team_id}"')
    run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", app)
    run("/usr/bin/codesign", "--verify", "--strict", "--all-architectures", "-R", "=" + requirement, app)
    expected = {APP_ID: app_id, TEAM_ID: args.team_id, CLOUD_IDS: [args.container],
                CLOUD_SERVICES: ["CloudKit"], CLOUD_ENV: "Production", **dict.fromkeys(SANDBOX_GRANTS, True)}
    for arch in sorted(ARCHITECTURES):
        platform = run("/usr/bin/xcrun", "vtool", "-arch", arch, "-show-build", executable).stdout.decode()
        require(re.findall(r"^\s*platform\s+(\S+)\s*$", platform, re.MULTILINE) == ["MACOS"],
                f"The {arch} Mach-O slice is not native macOS.")
        display = run("/usr/bin/codesign", "--display", "--verbose=4", "--architecture", arch, app).stderr.decode()
        require(re.search(r"\bflags=0x[0-9a-f]+\([^)]*\bruntime\b[^)]*\)", display) and
                re.search(r"^Timestamp=(?!none\s*$)\S.*$", display, re.MULTILINE | re.IGNORECASE),
                f"The {arch} signature must have hardened runtime and a secure timestamp.")
        entitlements = plistlib.loads(
            run("/usr/bin/codesign", "--display", "--architecture", arch, "--entitlements", "-", "--xml", app).stdout)
        for grant in DISABLED_GRANTS:
            if grant in entitlements:
                require(entitlements.pop(grant) is False, f"The {arch} signature authorizes debugging.")
        if KEYCHAIN_GROUPS in entitlements:
            require(entitlements.pop(KEYCHAIN_GROUPS) == [app_id],
                    f"The {arch} signature authorizes a keychain group other than its own App ID.")
        require(entitlements == expected, f"The {arch} signature does not have the expected standalone entitlements.")
    return executable


def verify_image(image, mount, expected):
    run("/usr/bin/hdiutil", "verify", image)
    image_info = plistlib.loads(run("/usr/bin/hdiutil", "imageinfo", "-plist", image).stdout)
    require(image_info.get("Format") == "UDZO", "Expected a compressed read-only UDZO image.")
    mount.mkdir(mode=0o700)
    try:
        attached = plistlib.loads(run("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                                      "-mountpoint", mount, "-plist", image).stdout)
        mounts = [item["mount-point"] for item in attached["system-entities"] if "mount-point" in item]
        require(mounts == [str(mount)] and os.path.ismount(mount), "Image did not mount solely at the private mountpoint.")
        require(mount.stat().st_mode & 0o005 == 0o005 and os.statvfs(mount).f_flag & os.ST_RDONLY,
                "The mounted volume must be readable and traversable by other users and read-only.")
        link = mount / "Applications"
        # macOS can add an empty Spotlight-suppression marker even to a plain HFS+ image.
        entries = set(p.name for p in mount.iterdir())
        marker = mount / ".metadata_never_index"
        if marker.name in entries and not marker.is_symlink() and marker.is_file() and marker.stat().st_size == 0:
            entries.remove(marker.name)
        require(entries == {APP_NAME, link.name} and link.is_symlink() and os.readlink(link) == "/Applications",
                "Image must contain only the app and a link to /Applications.")
        copied = mount / APP_NAME
        require(manifest(copied) == expected, "The mounted app files or permissions differ from the approved export.")
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", copied)
    finally:
        if os.path.ismount(mount):
            run("/usr/bin/hdiutil", "detach", mount)
            require(not os.path.ismount(mount), "The private disk image did not detach.")
    mount.rmdir()


def package(args):
    app = args.app.absolute()
    require(app.name == APP_NAME and app.is_dir() and not app.is_symlink(), f"Supply the exported {APP_NAME} directory.")
    app = app.resolve(strict=True)
    out = args.output.parent.resolve(strict=True) / args.output.name
    require(not out.is_relative_to(app), "The output directory must be outside the app.")
    require(not os.path.lexists(out), "Output directory already exists. Use a fresh private path.")
    files = manifest(app)
    executable = verify_bundle(app, files, args)
    out.mkdir(mode=0o700)
    scratch = out / ".staging"
    scratch.mkdir(mode=0o700)
    payload = scratch / "payload"
    payload.mkdir(mode=0o755)
    # The enclosing staging directory is private; the future volume root must not inherit umask 077.
    payload.chmod(0o755)
    copied = payload / app.name
    run("/usr/bin/ditto", app, copied)
    require(manifest(copied) == files, "Staging did not preserve the app files and permissions.")
    (payload / "Applications").symlink_to("/Applications")
    image = scratch / "staged.dmg"
    run("/usr/bin/hdiutil", "create", "-srcfolder", payload, "-fs", "HFS+", "-format", "UDZO",
        "-volname", VOLUME_NAME, "-nospotlight", image)
    verify_image(image, scratch / "mount", files)
    require(manifest(app) == files, "The input application changed during packaging.")
    name = f"{EXECUTABLE_NAME}-{args.version}-{args.build}-UNNOTARIZED.dmg"
    receipt = {
        "status": "Local packaging verified; disk image itself is unsigned, unnotarized and unstapled",
        "bundleIdentifier": args.bundle_id,
        "installedAppName": APP_NAME,
        "version": args.version,
        "build": args.build,
        "architectures": sorted(ARCHITECTURES),
        "appExecutableSHA256": files[executable.relative_to(app).as_posix()][0],
        "image": name,
        "imageSHA256": sha256(image),
    }
    staged_receipt = scratch / "packaging-receipt.json"
    with staged_receipt.open("x", encoding="utf-8") as file:
        json.dump(receipt, file, indent=2)
        file.write("\n")
    os.link(image, out / name)
    os.link(staged_receipt, out / staged_receipt.name)
    # Remove only the known copied files/directories, never a recursive tree containing the mountpoint.
    image.unlink()
    staged_receipt.unlink()
    (payload / "Applications").unlink()
    for relative, (kind, _) in sorted(files.items(), key=lambda row: len(Path(row[0]).parts), reverse=True):
        path = copied / relative
        if kind == "directory":
            path.rmdir()
        else:
            path.unlink()
    payload.rmdir()
    scratch.rmdir()
    return out / name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help=f"exported {APP_NAME} signed with Developer ID Application; never modified")
    parser.add_argument("output", type=Path, help="new private output directory under an existing directory")
    parser.add_argument("--team-id", required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--container", required=True, help="explicit owner-approved Production CloudKit container")
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    args = parser.parse_args()
    if (not re.fullmatch(r"[A-Z0-9]{10}", args.team_id) or
            not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", args.bundle_id) or
            not re.fullmatch(r"iCloud\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", args.container) or
            not all(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value) for value in (args.version, args.build))):
        parser.error("Supply an explicit team, bundle, CloudKit container, version and build.")
    if sys.platform != "darwin":
        parser.error("This packager requires macOS and Xcode command-line tools.")
    try:
        print(package(args))
    except (PackagingError, OSError, ValueError, KeyError, TypeError, AttributeError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Packaging stopped: {error}\nDo not distribute any partial output.\n")


if __name__ == "__main__":
    main()
