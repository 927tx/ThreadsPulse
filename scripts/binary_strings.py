#!/usr/bin/env python3
"""Rewrites the bundle's Localizable.strings as binary plists, in place, before `make package` on Linux.

Theos converts .strings files with plistutil there, and plistutil drops backslashes: the /regex/
examples in Muted Keywords then no longer match their translations. Files that are already binary
are left alone by Theos. Meant for a build machine's checkout; don't commit the result.
"""
import glob
import os
import plistlib
import re

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "layout")
LINE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', re.M | re.S)
ESCAPES = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "'": "'"}


def unescape(s):
    def repl(m):
        if m[1] == "U" and m[2]:
            return chr(int(m[2], 16))
        return ESCAPES.get(m[3], m[3])
    return re.sub(r"\\(?:(U)([0-9a-fA-F]{4})|(.))", repl, s, flags=re.S)


for path in sorted(glob.glob(os.path.join(ROOT, "**", "*.strings"), recursive=True)):
    with open(path, "rb") as f:
        raw = f.read()
    if raw.startswith(b"bplist"):
        continue
    text = re.sub(r"^\s*/\*.*?\*/", "", raw.decode("utf-8"), flags=re.S | re.M)
    pairs = LINE.findall(text)
    rest = re.sub(r"/\*.*?\*/", "", LINE.sub("", text), flags=re.S)
    rest = re.sub(r"^\s*//.*", "", rest, flags=re.M).strip()
    strings = {unescape(k): unescape(v) for k, v in pairs}
    if rest or len(strings) != len(pairs):
        raise SystemExit(f"{path}: can't read this line, or a line is there twice: {rest[:200]}")
    with open(path, "wb") as f:
        plistlib.dump(strings, f, fmt=plistlib.FMT_BINARY)
    print(os.path.basename(os.path.dirname(path)), len(strings))
