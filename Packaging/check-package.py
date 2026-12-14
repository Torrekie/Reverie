#!/usr/bin/env python3

import argparse
import hashlib
import io
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tarfile
import tempfile


LOADER = "Library/MobileSubstrate/DynamicLibraries/Reverie.dylib"
SENSORS = "Library/MobileSubstrate/DynamicLibraries/ReverieSensors.dylib"
PREFERENCES = "Library/PreferenceBundles/ReveriePreferences.bundle/ReveriePreferences"
PRESENTER = "usr/libexec/ReverieClipboardPresenter"
PRESENTER_ID = "dev.torrekie.reverie.clipboard-presenter"
PRESENTER_JOB = f"Library/Reverie/{PRESENTER_ID}.plist"
ACTIVE_JOB = f"Library/LaunchDaemons/{PRESENTER_ID}.plist"
ORIGIN_DIRECTORY = Path("Library/Reverie")
ORIGIN_SOCKET = ORIGIN_DIRECTORY / "clipboard-origin"
PRESENTER_SERVICE = f"cy:{PRESENTER_ID}"
PREFERENCE_ENTRY = "Library/PreferenceLoader/Preferences/Reverie.plist"
TWEAK_FILTER = "Library/MobileSubstrate/DynamicLibraries/Reverie.plist"
COMPONENTS = {
    LOADER: ("6", {"CydiaSubstrate"}),
    SENSORS: ("6", {"CydiaSubstrate"}),
    PREFERENCES: ("6", {"AltList", "Cephei"}),
    PRESENTER: ("2", set()),
}
PACKAGE_LAYOUTS = {
    "rootful": ("", "iphoneos-arm", "dev.torrekie.reverie", "14.0", "0x80"),
    "rootless": ("/var/jb", "iphoneos-arm64", "dev.torrekie.reverie", "15.0", "0x80"),
    "legacy": ("", "iphoneos-arm", "dev.torrekie.reverie.legacy", "12.0", "0x00"),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_binary(binary, relative, prefix, minimum, arm64e_caps, otool, nm, ldid):
    filetype, dependencies = COMPONENTS[relative]
    output = subprocess.check_output(
        [otool, "-arch", "all", "-h", "-l", binary], text=True, env={**os.environ, "LC_ALL": "C"}
    )
    sections = re.split(r"^Mach header\n[ \t]+magic[^\n]*\n", output, flags=re.MULTILINE)[1:]
    architectures = set()
    for section in sections:
        header = section.splitlines()[0].split()
        require(len(header) >= 5 and header[:2] == ["0xfeedfacf", "16777228"],
                f"{relative}: expected a 64-bit ARM Mach-O slice")
        _, _, subtype, caps, actual_type = header[:5]
        arch = {"0": "arm64", "2": "arm64e"}.get(subtype)
        require(arch and arch not in architectures, f"{relative}: unexpected or duplicate CPU subtype {subtype}")
        architectures.add(arch)
        where = f"{relative} ({arch})"
        expected_caps = arm64e_caps if arch == "arm64e" else "0x00"
        require(actual_type == filetype, f"{where}: expected Mach-O file type {filetype}, found {actual_type}")

        loads = []
        rpaths = []
        minimums = []
        install_names = []
        for command in re.split(r"^Load command \d+[ \t]*$", section, flags=re.MULTILINE)[1:]:
            fields = dict(line.strip().split(None, 1) for line in command.splitlines() if len(line.split()) > 1)
            name = fields.get("cmd", "")
            if name.startswith(("LC_LOAD_", "LC_REEXPORT_", "LC_LAZY_LOAD_")) and "name" in fields:
                loads.append((name, fields["name"].split(" (offset ", 1)[0]))
            elif name == "LC_RPATH":
                rpaths.append(fields["path"].split(" (offset ", 1)[0])
            elif name == "LC_ID_DYLIB":
                install_names.append(fields["name"].split(" (offset ", 1)[0])
            elif name == "LC_VERSION_MIN_IPHONEOS":
                minimums.append(fields["version"])
            elif name == "LC_BUILD_VERSION":
                require(fields.get("platform") in {"2", "IOS", "iOS"}, f"{where}: expected iOS platform")
                minimums.append(fields["minos"])

        actual_minimum = ", ".join(minimums) or "unspecified"
        require(minimums == [minimum] and caps == expected_caps,
                f"{where}: expected iOS {minimum} and ABI capabilities {expected_caps}, "
                f"found iOS {actual_minimum} and ABI capabilities {caps}")
        system_libraries = [(kind, path) for kind, path in loads
                            if Path(path).name in {"libSystem.B.dylib", "librecompat.0.dylib"}]
        require(system_libraries == [("LC_LOAD_DYLIB", "/usr/lib/libSystem.B.dylib")],
                f"{where}: expected Apple's system library, found {system_libraries}")

        framework_directory = "@rpath" if prefix else "/Library/Frameworks"
        for framework in sorted(dependencies):
            suffix = f"/{framework}.framework/{framework}"
            expected = f"{framework_directory}{suffix}"
            actual = [(kind, path) for kind, path in loads if path.endswith(suffix)]
            require(actual == [("LC_LOAD_DYLIB", expected)],
                    f"{where}: expected a strong dependency on {expected}, found {actual}")

        if relative in {LOADER, PRESENTER}:
            require(not any(path.endswith("/Cephei.framework/Cephei") for _, path in loads),
                    f"{where}: Cephei must load only after process selection")
            backend_path = f"{prefix}/Library/Frameworks/Cephei.framework/Cephei".encode()
            require(backend_path in binary.read_bytes(), f"{where}: missing layout-specific preferences backend")

        if prefix and dependencies:
            framework_rpath = f"{prefix}/Library/Frameworks"
            require(framework_rpath in rpaths, f"{where}: missing framework rpath {framework_rpath}")
        elif not prefix:
            require(not any(path == "/var/jb" or path.startswith("/var/jb/") for path in rpaths),
                    f"{where}: unexpected rootless rpath in {rpaths}")
        if relative == PREFERENCES:
            install_name = f"{prefix}/{relative}"
            require(install_names == [install_name], f"{where}: expected install name {install_name}, found {install_names}")

    expected_architectures = {"arm64"} if relative == PRESENTER else {"arm64", "arm64e"}
    require(architectures == expected_architectures,
            f"{relative}: expected {', '.join(sorted(expected_architectures))}, "
            f"found {', '.join(sorted(architectures)) or 'no Mach-O slices'}")
    # Upstream Clang may emit these for empty Objective-C collection literals.
    # Some supported Objective-C runtimes do not export them.
    imports = subprocess.check_output([nm, "-arch", "all", "-um", binary], text=True)
    empty_collections = set(re.findall(
        r"^\s*\(undefined\) external (___NSArray0__|___NSDictionary0__)(?:\s|$)", imports, re.MULTILINE))
    require(not empty_collections,
            f"{relative}: unsupported strong empty collection imports {', '.join(sorted(empty_collections))}")
    if relative == PRESENTER:
        signing = subprocess.check_output([ldid, "-h", binary], text=True)
        identifiers = re.findall(r"^Identifier=(.+)$", signing, flags=re.MULTILINE)
        require(identifiers == [PRESENTER_ID] * len(architectures),
                f"{relative}: unexpected signing identifiers {identifiers}")
        entitlements = plistlib.loads(subprocess.check_output([ldid, "-e", binary]))
        require(entitlements == {
            "com.apple.springboard.CFUserNotification": True,
        }, f"{relative}: expected only the notification entitlement")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inspect_tweak_filter(path):
    data = path.read_bytes()
    try:
        actual = plistlib.loads(data)
    except plistlib.InvalidFileException:
        # Accept the shipped OpenStep spelling without requiring a host converter.
        shipped_filter = (
            rb'\{\s*Filter\s*=\s*\{\s*Bundles\s*=\s*'
            rb'\(\s*"com\.apple\.Foundation"\s*\)\s*;\s*\}\s*;\s*\}'
        )
        if re.fullmatch(shipped_filter, data.strip()):
            return
        xml = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", "--", path])
        actual = plistlib.loads(xml)
    require(actual == {"Filter": {"Bundles": ["com.apple.Foundation"]}},
            f"{TWEAK_FILTER}: expected com.apple.Foundation as the injection filter")


def inspect_presenter_permissions(package, layout, dpkg_deb):
    # Extracting as a non-root builder changes file owners. Check the archive itself.
    prefix = Path(PACKAGE_LAYOUTS[layout][0].lstrip("/"))
    files = {prefix / PRESENTER, prefix / PRESENTER_JOB}
    origin_directory = prefix / ORIGIN_DIRECTORY
    paths = files | {origin_directory, prefix / Path(ACTIVE_JOB).parent}
    expected = paths | {parent for path in paths for parent in path.parents if parent != Path(".")}
    found = set()
    data = subprocess.check_output([dpkg_deb, "--fsys-tarfile", package])
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as payload:
        for member in payload:
            path = Path(member.name)
            if path not in expected:
                continue
            require(member.uid == 0 and not (member.mode & 0o022),
                    f"{path}: presenter install path must be root-owned and protected from writes")
            if path in files:
                require(member.isfile() and not (member.mode & 0o6000),
                        f"{path}: expected a regular file without set-ID bits")
            else:
                require(member.isdir(), f"{path}: expected a directory")
            if path == origin_directory:
                require(member.gid == 0 and member.mode == 0o755,
                        f"{path}: expected the presenter registration directory to be root:wheel 0755")
            found.add(path)
    require(found == expected, f"presenter archive paths missing: {expected - found}")


def inspect_payload(root, layout, otool, nm, ldid, presenter_suffix, staged=None, before_archive=False):
    prefix, architecture, package, minimum, caps = PACKAGE_LAYOUTS[layout]
    # Theos inserts the rootless path prefix when it builds the archive.
    payload_prefix = "" if before_archive else prefix
    payload = root / payload_prefix.lstrip("/")
    staged_payload = staged / prefix.lstrip("/") if staged else None
    fields = dict(line.split(": ", 1) for line in (root / "DEBIAN/control").read_text().splitlines() if ": " in line)
    require(fields.get("Package") == package, f"expected package ID {package}, found {fields.get('Package')}")
    require(fields.get("Architecture") == architecture, f"expected package architecture {architecture}, found {fields.get('Architecture')}")
    require(fields.get("Version"), "missing package version")
    version = fields["Version"]
    if presenter_suffix:
        require(version.endswith(presenter_suffix), f"expected the {presenter_suffix} version suffix")
    else:
        require("~presenter" not in version, "the presenter candidate and development suffixes require their package mode")
    cephei_minimum = "2.0" if prefix else "1.17.1"
    required_dependencies = {
        "mobilesubstrate", "preferenceloader", "com.opa334.altlist",
        f"firmware (>= {minimum})", f"ws.hbang.common (>= {cephei_minimum})",
    }
    if layout == "legacy":
        required_dependencies.add("firmware (<< 14.0)")
        require("dev.torrekie.reverie" in fields.get("Conflicts", "").split(", "),
                "legacy package must conflict with the main package")
    missing_dependencies = required_dependencies - set(fields.get("Depends", "").split(", "))
    require(not missing_dependencies, f"missing package dependencies {', '.join(sorted(missing_dependencies))}")

    require(not any(root.rglob("ReverieCheck.app")), "ReverieCheck must be packaged as a separate IPA")
    panel_dir = Path(PREFERENCES).parent
    entry_tables = tuple(str(panel_dir / lang / table) for lang in ("en.lproj", "zh-Hans.lproj")
                         for table in ("Localizable.strings", "Reverie.strings", "ClipboardQuestion.strings"))
    metadata = [PREFERENCE_ENTRY, TWEAK_FILTER, PRESENTER_JOB, str(panel_dir / "Info.plist"), *entry_tables]
    origin_directories = set(root.glob("**/Library/Reverie"))
    require(not any(root.glob("**/Library/Reverie/clipboard-origin")),
            "the obsolete clipboard socket must not be packaged")
    require(not any(root.glob(f"**/{ACTIVE_JOB}")), "the supported runtime creates its launchd job during installation")
    require(not any(root.glob("**/Library/Reverie/.clipboard-presenter-installed")),
            "the installation must create its own launchd registration receipt")
    require(origin_directories == {payload / ORIGIN_DIRECTORY} and
            (payload / ORIGIN_DIRECTORY).is_dir() and not (payload / ORIGIN_DIRECTORY).is_symlink(),
            f"expected the presenter registration directory only at {payload_prefix}/{ORIGIN_DIRECTORY}")
    presenter_script = Path(__file__).with_name("presenter-maintainer.in").read_text()
    scripts = {
        "postinst": Path(__file__).with_name("settings-postinst.in").read_text() + presenter_script,
        "prerm": presenter_script,
    }
    for name, template in scripts.items():
        path = root / "DEBIAN" / name
        expected = f"#!{prefix}/bin/sh\nset -e\n" + template.replace("@PREFIX@", prefix).replace("@SCRIPT@", name)
        require(path.is_file() and not path.is_symlink() and os.access(path, os.X_OK) and path.read_text() == expected,
                f"DEBIAN/{name}: unexpected maintainer script")
    for relative in (*COMPONENTS, *metadata):
        path = payload / relative
        require(path.is_file() and not path.is_symlink(), f"missing package file {payload_prefix}/{relative}")
        if payload_prefix:
            require(not (root / relative).exists(), f"duplicate file outside {payload_prefix}: /{relative}")
        else:
            require(not (root / "var/jb" / relative).exists(), f"unexpected rootless copy of /{relative}")
        if staged_payload and relative in metadata:
            require(path.read_bytes() == (staged_payload / relative).read_bytes(),
                    f"{relative}: packed metadata differs from the staged build")

    inspect_tweak_filter(payload / TWEAK_FILTER)
    job = plistlib.loads((payload / PRESENTER_JOB).read_bytes())
    require(job == {
        "Label": PRESENTER_ID,
        "ProgramArguments": [f"{prefix}/{PRESENTER}"],
        "UserName": "mobile",
        "RunAtLoad": True,
        "MachServices": {PRESENTER_SERVICE: True},
    }, f"{PRESENTER_JOB}: unexpected presenter activation settings")
    registration = plistlib.loads((payload / PREFERENCE_ENTRY).read_bytes())
    entry = registration.get("entry") if isinstance(registration, dict) else None
    require(isinstance(entry, dict) and entry.get("bundle") == "ReveriePreferences" and
            entry.get("detail") == "SGRootController" and entry.get("isController") is True,
            f"{PREFERENCE_ENTRY}: expected ReveriePreferences with the SGRootController entry")
    require(entry.get("label") == "REVERIE_SETTINGS_TITLE",
            f"{PREFERENCE_ENTRY}: expected the localized Settings title key")
    panel = payload / PREFERENCES
    info = plistlib.loads(panel.with_name("Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "dev.torrekie.reverie.preferences" and
            info.get("CFBundleExecutable") == panel.name, f"{PREFERENCES}: unexpected bundle identifier or executable")

    digests = {}
    for relative in COMPONENTS:
        binary = payload / relative
        require(binary.stat().st_mode & 0o111, f"{relative}: file is not executable")
        inspect_binary(binary, relative, prefix, minimum, caps, otool, nm, ldid)
        digests[relative] = digest(binary)
        if staged_payload:
            require(digests[relative] == digest(staged_payload / relative), f"{relative}: packed binary differs from the staged build")
    origin_path = f"{prefix}/{ORIGIN_SOCKET}".encode() + b"\0"
    loader = (payload / LOADER).read_bytes()
    require(origin_path not in loader, f"{LOADER}: obsolete clipboard origin socket path")
    service = PRESENTER_SERVICE.encode() + b"\0"
    require(service in loader, f"{LOADER}: missing clipboard Mach service")
    presenter = (payload / PRESENTER).read_bytes()
    require(origin_path not in presenter and service in presenter,
            f"{PRESENTER}: expected the Mach service without the obsolete socket path")
    if presenter_suffix != "~presenter2":
        probe = b"dev.torrekie.reverie.clipboard-probe."
        require(probe not in loader and probe not in presenter,
                "release packages must omit development probes")
    return fields["Version"], digests


def main():
    parser = argparse.ArgumentParser(description="Validate a complete Reverie Debian package or staging directory.")
    parser.add_argument("layout", choices=PACKAGE_LAYOUTS)
    parser.add_argument("input", type=Path, help="the .deb or its staging directory")
    parser.add_argument("--before-archive", action="store_true", help="check the staging tree before Theos applies a rootless prefix")
    presenter_mode = parser.add_mutually_exclusive_group()
    presenter_mode.add_argument("--presenter-development", action="store_true", help="check a presenter development package")
    presenter_mode.add_argument("--legacy-presenter", action="store_true", help="check a legacy presenter candidate without development probes")
    parser.add_argument("--staged", type=Path, help="compare binaries and metadata in the .deb to this staging directory")
    parser.add_argument("--otool", default="otool")
    parser.add_argument("--nm", default="nm")
    parser.add_argument("--ldid", default="ldid")
    parser.add_argument("--dpkg-deb", default="dpkg-deb")
    args = parser.parse_args()
    try:
        require(not args.legacy_presenter or args.layout == "legacy", "--legacy-presenter requires the legacy layout")
        presenter_suffix = None
        if args.presenter_development:
            presenter_suffix = "~presenter2"
        elif args.legacy_presenter:
            presenter_suffix = "~presenter-candidate"
        if args.input.is_dir():
            require(not args.staged, "--staged requires a .deb input")
            inspect_payload(args.input, args.layout, args.otool, args.nm, args.ldid, presenter_suffix, before_archive=args.before_archive)
        else:
            require(not args.before_archive, "--before-archive requires a staging directory")
            inspect_presenter_permissions(args.input, args.layout, args.dpkg_deb)
            with tempfile.TemporaryDirectory(prefix="reverie-package-") as temp:
                subprocess.run([args.dpkg_deb, "-R", args.input, temp], check=True)
                version, digests = inspect_payload(Path(temp), args.layout, args.otool, args.nm, args.ldid, presenter_suffix, args.staged)
            print(f"Verified {args.layout} {version}")
            for relative, checksum in digests.items():
                print(f"{checksum}  {relative}")
            print(f"{digest(args.input)}  {args.input}")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, tarfile.TarError) as error:
        sys.exit(f"{args.input}: {error}")


if __name__ == "__main__":
    main()
