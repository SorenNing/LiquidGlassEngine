#!/usr/bin/env python3
"""Generate backboard/LGEGlassShader.inc byte array from backboard/LGEGlassShader.metal."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
METAL = ROOT / "backboard" / "LGEGlassShader.metal"
INC = ROOT / "backboard" / "LGEGlassShader.inc"

data = METAL.read_bytes()
lines = []
for i in range(0, len(data), 16):
    chunk = data[i : i + 16]
    lines.append("    " + ", ".join(f"0x{b:02x}" for b in chunk) + ",")
INC.write_text("\n".join(lines) + "\n")
print(f"GENERATED {INC.relative_to(ROOT)} ({len(data)} bytes)")
