#!/usr/bin/env python3
"""Verify arm64 (Rootless) and arm64e (RootHide) .deb generation & verify_deb roundtrip."""
from pathlib import Path
import shutil
import struct
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build  # noqa: E402


def fake_macho(arch: str) -> bytes:
    sub = 0x80000002 if arch == "arm64e" else 0
    hdr = struct.pack("<IIIIIIII", 0xfeedfacf, 0x100000c, sub, 6, 1, 16, 0, 0)
    sig_cmd = struct.pack("<IIII", 0x1d, 16, 48, 16)
    return hdr + sig_cmd + b"LGE_FAKE_SIGDATA"


with tempfile.TemporaryDirectory() as td:
    td_path = Path(td)
    for arch in ("arm64", "arm64e"):
        stage = td_path / f"stage_{arch}"
        root = stage / ("var/jb" if arch == "arm64" else "")
        bb = root / "Library/MobileSubstrate/DynamicLibraries"
        usr_lib = root / "usr/lib"
        usr_inc = root / "usr/include/LiquidGlassEngine"
        prefs = root / "Library/PreferenceBundles/LiquidGlassPrefs.bundle"
        entry = root / "Library/PreferenceLoader/Preferences"
        docs = root / "usr/share/doc/com.ning.liquidglass.engine"
        for d in (bb, usr_lib, usr_inc, prefs, entry, docs):
            d.mkdir(parents=True, exist_ok=True)

        (bb / "LiquidGlassEngineBackboard.dylib").write_bytes(fake_macho(arch))
        shutil.copyfile(ROOT / "LiquidGlassEngineBackboard.plist", bb / "LiquidGlassEngineBackboard.plist")
        (usr_lib / "libLiquidGlassEngine.dylib").write_bytes(fake_macho(arch))
        shutil.copyfile(ROOT / "include/LiquidGlassEngine.h", usr_inc / "LiquidGlassEngine.h")
        shutil.copyfile(ROOT / "common/LGEProtocol.h", usr_inc / "LGEProtocol.h")
        (prefs / "LiquidGlassPrefs").write_bytes(fake_macho(arch))
        for p in (ROOT / "prefs").glob("*.plist"):
            shutil.copyfile(p, prefs / p.name)
        shutil.copyfile(ROOT / "resources/LiquidGlassPrefs.plist", entry / "LiquidGlassPrefs.plist")
        shutil.copyfile(ROOT / "README.md", docs / "README.md")

        deb_out = td_path / f"test_{arch}.deb"
        build.make_deb(stage, deb_out, arch, verify_resource_match=True)

print("PACKAGING_TEST_OK arm64 + arm64e LiquidGlassEngine deb roundtrip passed")
