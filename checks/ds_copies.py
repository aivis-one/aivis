"""The design system's files copied into frontend/ stay equal to their manifest.

WHY THIS EXISTS. The cabinet serves the design system from copies under
frontend/; the system itself is not in this repository. A copy that is edited
here is a second source of truth that nothing notices. The manifest
frontend/src/styles/ds/SOURCE.sha256 states what each copy must be, one line
`<sha256>  <path>` per copy, so a change to the system arrives as copies and
manifest in one commit or the gate refuses.

WHO WRITES THE MANIFEST: the design system's own export, never a hand. A copy
is changed by changing the system and exporting it again.

WHAT IT ASSERTS:
  1. the manifest is there, holds lines, and every line is well formed;
  2. it lists frontend/src/styles/ds/{tokens,tokens-dark,components,fonts}.css,
     frontend/src/assets/icons/ds-icons.svg and every
     frontend/public/fonts/*.woff2, and nothing else;
  3. every listed file is there and has the listed sha256;
  4. every font that fonts.css names under /fonts/ is there.

WHAT IT CANNOT SEE: a change in the system that was never exported.

STANDARD LIBRARY ONLY.
"""
from __future__ import annotations

import glob
import hashlib
import os
import re
import shutil
import tempfile

STYLES = "frontend/src/styles/ds"
FONTS = "frontend/public/fonts"
MANIFEST = STYLES + "/SOURCE.sha256"
FONTS_CSS = STYLES + "/fonts.css"
FIXED = [
    STYLES + "/tokens.css",
    STYLES + "/tokens-dark.css",
    STYLES + "/components.css",
    FONTS_CSS,
    "frontend/src/assets/icons/ds-icons.svg",
]


def _read(root: str, path: str) -> bytes | None:
    try:
        with open(os.path.join(root, path), "rb") as handle:
            return handle.read()
    except OSError:
        return None


def _fonts(root: str) -> list[str]:
    return sorted(FONTS + "/" + os.path.basename(p)
                  for p in glob.glob(os.path.join(root, FONTS, "*.woff2")))


def run(root: str) -> tuple[bool, list[str]]:
    lines: list[str] = []
    raw = _read(root, MANIFEST)
    if raw is None:
        return False, ["manifest missing: %s" % MANIFEST]

    listed: dict[str, str] = {}
    for number, line in enumerate(raw.decode("utf-8", "replace").splitlines(), 1):
        match = re.fullmatch(r"([0-9a-f]{64})  (\S+)", line)
        if match is None:
            lines.append("manifest line %d is not `<sha256>  <path>`" % number)
        elif match.group(2) in listed:
            lines.append("manifest lists a path twice: %s" % match.group(2))
        else:
            listed[match.group(2)] = match.group(1)
    if not listed:
        return False, lines + ["manifest lists nothing: %s" % MANIFEST]

    fonts = _fonts(root)
    for path in sorted(set(FIXED + fonts) - set(listed)):
        lines.append("copy not listed in the manifest: %s" % path)
    for path, digest in sorted(listed.items()):
        data = _read(root, path)
        if path not in FIXED and not re.fullmatch(re.escape(FONTS) + r"/[^/]+\.woff2", path):
            lines.append("manifest lists a file that is not a design-system copy: %s" % path)
        elif data is None:
            lines.append("copy missing: %s" % path)
        elif hashlib.sha256(data).hexdigest() != digest:
            lines.append("copy differs from the manifest: %s" % path)

    named = re.findall(rb"url\(['\"]?/fonts/([^'\")]+)", _read(root, FONTS_CSS) or b"")
    if not named:
        lines.append("fonts.css names no font under /fonts/ -- the check has nothing to compare")
    for name in sorted({n.decode("utf-8", "replace") for n in named}):
        if FONTS + "/" + name not in fonts:
            lines.append("fonts.css names a font that is not there: %s/%s" % (FONTS, name))

    ok = not lines
    lines.insert(0, "copies held to the manifest       : %d (%d fonts)" % (len(listed), len(fonts)))
    return ok, lines


def selftest(root: str) -> list[str]:
    out: list[str] = []
    ok, _ = run(root)
    assert ok, "the real tree does not pass its own ds copies check"
    out.append("  the real tree passes")

    # The fixture lives inside checks/ and is removed in `finally`; the system
    # temp folder is not used.
    base = tempfile.mkdtemp(prefix="ds-copies-", dir=os.path.dirname(os.path.abspath(__file__)))
    try:
        for path in [MANIFEST] + FIXED + _fonts(root):
            dst = os.path.join(base, path)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copyfile(os.path.join(root, path), dst)
        clean, _ = run(base)
        assert clean, "the untouched fixture already fails"
        out.append("  an untouched copy passes")

        def plant(path: str, data: bytes | None, what: str) -> None:
            target = os.path.join(base, path)
            before = _read(base, path)
            assert data != before, "the plant did not change the file: " + what
            if data is None:
                os.remove(target)
            else:
                with open(target, "wb") as handle:
                    handle.write(data)
            bad, _ = run(base)
            assert not bad, "the check accepted " + what
            out.append("  refuses " + what)
            if before is None:
                os.remove(target)
            else:
                with open(target, "wb") as handle:
                    handle.write(before)
            again, _ = run(base)
            assert again, "the restored fixture fails after " + what

        def flipped(path: str) -> bytes:
            data = bytearray(_read(base, path) or b"")
            data[len(data) // 2] ^= 1
            return bytes(data)

        def without(path: str) -> bytes:
            text = _read(base, MANIFEST) or b""
            return b"".join(line for line in text.splitlines(True)
                            if not line.rstrip().endswith(("  " + path).encode("utf-8")))

        font = _fonts(root)[0]
        for path in FIXED + [font]:
            plant(path, flipped(path), "a one-byte change in " + path)
        plant(font, None, "a missing font copy")
        plant(FIXED[0], None, "a missing stylesheet copy")
        plant(FONTS + "/unlisted.woff2", b"font", "a font the manifest does not list")
        plant(MANIFEST, without(FIXED[0]), "a copy dropped from the manifest")
        plant(MANIFEST, None, "a missing manifest")
        plant(MANIFEST, b"", "an empty manifest")
        plant(MANIFEST, (_read(base, MANIFEST) or b"") + b"not a line\n", "a malformed manifest line")

        # A font removed together with its line: only fonts.css still names it.
        os.remove(os.path.join(base, font))
        with open(os.path.join(base, MANIFEST), "wb") as handle:
            handle.write(without(font))
        bad, _ = run(base)
        assert not bad, "the check accepted a font removed with its manifest line"
        out.append("  refuses a font removed with its manifest line")
    finally:
        shutil.rmtree(base, ignore_errors=True)
    return out
