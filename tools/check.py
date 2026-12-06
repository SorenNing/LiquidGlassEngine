#!/usr/bin/env python3
"""Static isolation audit, C99 forward-declaration audit, shader/plist sync, C++ SDF tests, packaging & dual-arch syntax."""
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def check_isolation():
    forbidden = [
        r"com\.ning\.clock(?![A-Za-z0-9_])",
        r"com\.ning\.liquidclock",
        r"\bFTClock",
        r"\bLQC[A-Z]",
        r"ClockPrefs",
        r"ADTNumeric",
    ]
    patterns = [re.compile(pat) for pat in forbidden]
    for p in sorted(ROOT.rglob("*")):
        if not p.is_file():
            continue
        if any(part in {".git", "__pycache__", "build", "dist"} for part in p.parts):
            continue
        if p.name == "check.py" or p.suffix in {".png", ".pyc"}:
            continue
        txt = p.read_text(errors="replace")
        for pat in patterns:
            assert not pat.search(txt), f"Forbidden clock token '{pat.pattern}' leaked into {p.relative_to(ROOT)}"
    print("ISOLATION_OK zero clock-specific tokens across standalone LiquidGlassEngine")


def check_shader_and_plists():
    metal_bytes = (ROOT / "backboard/LGEGlassShader.metal").read_bytes()
    inc_text = (ROOT / "backboard/LGEGlassShader.inc").read_text()
    parsed = bytes(int(tok, 16) for tok in re.findall(r"0x[0-9a-fA-F]{2}", inc_text))
    assert parsed == metal_bytes, "backboard/LGEGlassShader.inc out of sync with LGEGlassShader.metal"

    # Confirm shader contains 1-tap early-out and zero legacy 12-direction ray-march loop
    metal_txt = metal_bytes.decode()
    assert "if (sd > 2.8)" in metal_txt and "if (sd > 2.5)" in metal_txt
    assert "directionCount = 12" not in metal_txt

    defaults = plistlib.loads((ROOT / "prefs/Defaults.plist").read_bytes())
    items = plistlib.loads((ROOT / "prefs/LiquidGlassEngine.plist").read_bytes())["items"]
    for idx, item in enumerate(items):
        if "defaults" in item:
            assert item["defaults"] == "com.ning.liquidglass.engine", item
        key = item.get("key")
        if key and "default" in item and key in defaults:
            assert defaults[key] == item["default"], f"Mismatch for {key}"
        if item.get("cell") == "PSSliderCell":
            assert idx > 0 and items[idx - 1].get("cell") == "PSStaticTextCell", (
                f"Slider {key} missing preceding PSStaticTextCell title"
            )

    info = plistlib.loads((ROOT / "prefs/Info.plist").read_bytes())
    entry = plistlib.loads((ROOT / "resources/LiquidGlassPrefs.plist").read_bytes())["entry"]
    assert info["NSPrincipalClass"] == entry["detail"] == "LiquidGlassEngineListController"
    assert entry["bundle"] == info["CFBundleExecutable"] == "LiquidGlassPrefs"
    assert "icon" not in entry

    # Zero NSOperationQueue.mainQueue synchronous observers & zero CADisplayLink polling in engine
    for mm in sorted(list((ROOT / "backboard").glob("*.mm")) + list((ROOT / "sdk").glob("*.mm")) + list((ROOT / "prefs").glob("*.mm"))):
        t = re.sub(r"//.*?$|/\*.*?\*/", "", mm.read_text(), flags=re.M | re.S)
        assert "NSOperationQueue.mainQueue" not in t and "[NSOperationQueue mainQueue]" not in t, (
            f"Forbidden mainQueue observer in {mm.name}"
        )
        assert "CADisplayLink" not in t, f"Forbidden CADisplayLink polling in {mm.name}"
    print("SYNC_AND_SAFETY_OK shader bytes, plist slider titles, zero DisplayLink, zero mainQueue deadlock verified")


def check_c99_forward_decls():
    mm_files = sorted(list((ROOT / "backboard").glob("*.mm")) + list((ROOT / "sdk").glob("*.mm")) + list((ROOT / "prefs").glob("*.mm")))
    for p in mm_files:
        txt = p.read_text()
        for m in re.finditer(
            r"^static\s+(?!const\b|constexpr\b|dispatch_once|char\b|id\b|BOOL\b|int\b|uint|float|double|unsigned|NSHashTable|NSMutable|NSDictionary|NSArray|NSString|NSUInteger|NSInteger|IMP\b|LGE|os_unfair|__thread|void\s*\(\*)[A-Za-z0-9_:*\s]+\b([A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\)\s*\{",
            txt,
            re.M,
        ):
            fn = m.group(1)
            def_line = txt[: m.start()].count("\n") + 1
            calls = [cm.start() for cm in re.finditer(rf"\b{re.escape(fn)}\s*\(", txt[: m.start()])]
            decls = list(re.finditer(rf"static\b[^\n;]*\b{re.escape(fn)}\s*\([^;]*\)\s*;", txt[: m.start()]))
            for cpos in calls:
                call_line = txt[:cpos].count("\n") + 1
                if not any(d.start() < cpos for d in decls):
                    raise AssertionError(f"Static call before declaration: {fn} in {p.name} line {call_line} < def {def_line}")
    print("C99_DECLS_OK all static functions declared before first use")


def run_cpp_test():
    out_bin = "/tmp/lge_test_sdf_and_protocol"
    cxx = "clang++" if sys.platform == "darwin" or Path("/usr/bin/clang++").exists() else "g++"
    subprocess.run(
        [cxx, "-std=c++17", "-O2", "-Wall", "-Werror", str(ROOT / "tools/test_sdf_and_protocol.cpp"), "-o", out_bin],
        check=True,
    )
    subprocess.run([out_bin], check=True)


def check_dual_arch_syntax():
    if sys.platform == "darwin":
        sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
        cxx = ["xcrun", "--sdk", "iphoneos", "clang++"]
    else:
        sdk = "/var/minis/shared/sdks/iPhoneOS16.5.sdk"
        if not Path(sdk).exists():
            print("DUAL_ARCH_SYNTAX_SKIPPED no iOS SDK in sandbox")
            return
        cxx = ["clang++"]

    groups = (
        sorted((ROOT / "backboard").glob("*.mm")),
        sorted((ROOT / "sdk").glob("*.mm")),
        [ROOT / "prefs/LiquidGlassPrefs.mm"],
    )
    for arch in ("arm64", "arm64e"):
        common = [
            *cxx, "-target", f"{arch}-apple-ios15.0", "-isysroot", sdk,
            "-std=c++17", "-fobjc-arc", "-fblocks", "-fvisibility=hidden",
            "-Wall", "-Werror", "-Wno-deprecated-declarations", "-fsyntax-only",
        ]
        for group in groups:
            for src in group:
                print(f"  syntax [{arch}] {src.relative_to(ROOT)}", flush=True)
                subprocess.run([*common, str(src)], check=True)
    print("DUAL_ARCH_SYNTAX_OK arm64 + arm64e strict clang++ -Werror syntax check passed for all targets")


def main():
    check_isolation()
    check_shader_and_plists()
    check_c99_forward_decls()
    run_cpp_test()
    subprocess.run([sys.executable, str(ROOT / "tools/test_packaging.py")], check=True)
    check_dual_arch_syntax()
    print("ALL_CHECKS_PASSED")


if __name__ == "__main__":
    main()
