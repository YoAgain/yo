#!/usr/bin/env python3
"""round_buttons.py PNG ...: screenshots of the list (dev/sim.sh; also an Android's): the Yo button's and the camera button's
glass, bottom left and right, in pixels. Fails where one is not as wide as it is high, or the two are not the same size.
Not in camera mode: the picture lies under the glass there."""

import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile


def pixels(path):
    """Width, height and a reader of (r, g, b), through a BMP: sips on the Mac, ImageMagick elsewhere."""
    with tempfile.TemporaryDirectory() as folder:
        bmp = pathlib.Path(folder) / "shot.bmp"
        convert = (["sips", "-s", "format", "bmp", path, "--out", str(bmp)] if shutil.which("sips")
                   else ["magick", path, "-alpha", "off", "-type", "TrueColor", "-depth", "8", f"BMP3:{bmp}"])
        subprocess.run(convert, check=True, capture_output=True)
        raw = bmp.read_bytes()
    start, = struct.unpack_from("<I", raw, 10)
    width, height, _, bits = struct.unpack_from("<iihH", raw, 18)
    step, line = bits // 8, (width * bits // 8 + 3) // 4 * 4

    def at(x, y):
        spot = start + (y if height < 0 else height - 1 - y) * line + x * step
        return raw[spot + 2], raw[spot + 1], raw[spot]
    return width, abs(height), at


def glass(at, left, right, top, bottom, ground):
    """The button between these edges: whatever is lighter than the list's own colour (its shadow is darker)."""
    def on(x, y):
        return max(a - b for a, b in zip(at(x, y), ground)) > 12
    columns = [x for x in range(left, right) if sum(on(x, y) for y in range(top, bottom)) >= 8]
    rows = [y for y in range(top, bottom) if sum(on(x, y) for x in range(left, right)) >= 8]
    return (columns[-1] - columns[0] + 1, rows[-1] - rows[0] + 1) if columns and rows else None


def main(paths):
    wrong = 0
    for path in paths:
        width, height, at = pixels(path)
        # Above the home indicator (or Android's gesture bar).
        top, bottom = height - height // 7, height - height // 40
        ground = at(width // 2, top + 20)
        yo, camera = (glass(at, a, b, top, bottom, ground) for a, b in ((0, width // 3), (width - width // 3, width)))
        ok = yo is not None and yo == camera and abs(yo[0] - yo[1]) <= 1
        wrong += not ok
        print(f"{'ok   ' if ok else 'WRONG'} {pathlib.Path(path).name}: Yo {yo}, camera {camera}")
    return 1 if wrong or not paths else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
