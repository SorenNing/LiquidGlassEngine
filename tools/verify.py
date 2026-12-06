#!/usr/bin/env python3
"""Strict serialized .deb verifier for LiquidGlassEngine (arm64 Rootless & arm64e RootHide)."""
from pathlib import Path, PurePosixPath
import io
import plistlib
import struct
import tarfile


def unpack_tar(data: bytes):
    files = {}
    directories = set()
    seen = set()
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as t:
        for item in t:
            name = item.name.removeprefix("./").rstrip("/") or "."
            path = PurePosixPath(name)
            assert not path.is_absolute() and ".." not in path.parts, ("unsafe tar path", name)
            assert name not in seen, ("duplicate tar path", name)
            seen.add(name)
            assert item.uid == 0 and item.gid == 0, ("non-root owner", name)
            for parent in path.parents:
                assert str(parent) in directories, ("missing preceding directory", name, str(parent))
            if item.isdir():
                assert (item.mode & 0o777) == 0o755, ("directory permissions", name)
                directories.add(name)
            else:
                assert item.isfile(), ("unexpected tar type", name)
                assert (item.mode & 0o777) in (0o644, 0o755), ("file permissions", name)
                files[name] = t.extractfile(item).read()
    return files, directories


def verify_deb(path, arch: str, check_resource_match: bool = True):
    b = Path(path).read_bytes()
    assert b[:8] == b"!<arch>\n"
    at = 8
    parts = {}
    while at < len(b):
        h = b[at : at + 60]
        assert len(h) == 60 and h[58:] == b"`\n"
        n = int(h[48:58])
        name = h[:16].decode().strip().rstrip("/")
        parts[name] = b[at + 60 : at + 60 + n]
        at += 60 + n + (n % 2)
    assert set(parts) == {"debian-binary", "control.tar.gz", "data.tar.gz"}
    assert parts["debian-binary"] == b"2.0\n"

    control_files, _ = unpack_tar(parts["control.tar.gz"])
    c = control_files["control"].decode()
    fields = dict(line.split(": ", 1) for line in c.splitlines() if ": " in line)
    assert fields["Package"] == "com.ning.liquidglass.engine"
    assert fields["Name"] == "液态玻璃引擎"
    assert fields["Architecture"] == "iphoneos-" + arch
    assert fields["Author"] == "Ning" and fields["Maintainer"] == "Ning"
    assert "Icon" not in fields, fields.get("Icon")
    assert not fields.get("Conflicts") and not fields.get("Replaces") and not fields.get("Breaks")

    files, directories = unpack_tar(parts["data.tar.gz"])
    prefix = "var/jb/" if arch == "arm64" else ""
    bb_dir = prefix + "Library/MobileSubstrate/DynamicLibraries/"
    sdk_lib = prefix + "usr/lib/libLiquidGlassEngine.dylib"
    inc_dir = prefix + "usr/include/LiquidGlassEngine/"
    pref = prefix + "Library/PreferenceBundles/LiquidGlassPrefs.bundle/"
    entry_path = prefix + "Library/PreferenceLoader/Preferences/LiquidGlassPrefs.plist"
    doc_path = prefix + "usr/share/doc/com.ning.liquidglass.engine/README.md"

    bb_plist = plistlib.loads(files[bb_dir + "LiquidGlassEngineBackboard.plist"])
    assert bb_plist["Filter"]["Bundles"] == ["com.apple.backboardd"]

    macho_paths = [
        bb_dir + "LiquidGlassEngineBackboard.dylib",
        sdk_lib,
        pref + "LiquidGlassPrefs",
    ]
    for name in macho_paths:
        data = files[name]
        magic, cpu, sub = struct.unpack_from("<III", data)
        assert magic == 0xfeedfacf and cpu == 0x100000c, (name, hex(magic), hex(cpu))
        assert sub == (0x80000002 if arch == "arm64e" else 0), (name, hex(sub), arch)
        ncmds = struct.unpack_from("<I", data, 16)[0]
        off = 32
        has_sig = False
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, off)
            assert size >= 8
            if cmd == 0x1d:
                pos, length = struct.unpack_from("<II", data, off + 8)
                has_sig = length > 0 and pos + length <= len(data)
            off += size
        assert has_sig, ("missing LC_CODE_SIGNATURE", name)

    entry = plistlib.loads(files[entry_path])["entry"]
    assert entry["isController"] and entry["detail"] == "LiquidGlassEngineListController"
    assert entry["bundle"] == "LiquidGlassPrefs" and entry["label"] == "液态玻璃引擎"
    assert "icon" not in entry, entry.get("icon")

    info = plistlib.loads(files[pref + "Info.plist"])
    assert info["CFBundleIdentifier"] == "com.ning.liquidglass.engine.preferences"
    assert info["CFBundleExecutable"] == "LiquidGlassPrefs"
    assert info["NSPrincipalClass"] == "LiquidGlassEngineListController"
    assert info["CFBundleShortVersionString"] == info["CFBundleVersion"] == fields["Version"]

    for spec in plistlib.loads(files[pref + "LiquidGlassEngine.plist"])["items"]:
        if "defaults" in spec:
            assert spec["defaults"] == "com.ning.liquidglass.engine"

    expected = {
        bb_dir + "LiquidGlassEngineBackboard.dylib",
        bb_dir + "LiquidGlassEngineBackboard.plist",
        sdk_lib,
        inc_dir + "LiquidGlassEngine.h",
        inc_dir + "LGEProtocol.h",
        pref + "LiquidGlassPrefs",
        pref + "LiquidGlassEngine.plist",
        pref + "Defaults.plist",
        pref + "Info.plist",
        entry_path,
        doc_path,
    }
    if check_resource_match:
        root = Path(__file__).resolve().parents[1]
        assert files[doc_path] == (root / "README.md").read_bytes()
    assert set(files) == expected, ("unexpected payload", set(files) ^ expected)
    print("PASS serialized package:", Path(path).name, len(files), "files", len(directories), "directories")
