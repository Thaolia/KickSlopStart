"""Map the colours of a tests/reqpen_probe.sh capture back to the pens of the requester (issue #48).

The probe's custom screen is lores, 3 planes, colour n of pen n (black, white, red, green, blue, yellow, magenta,
cyan); variant "s" makes colour 2 equal to colour 1. Amiberry's IPC capture shows the screen's top-left at (76, 38),
one lores pixel as 2 x 2 capture pixels (1 x 2 for the hires Workbench screen of variant "b"). The requester window
sits at (0, 0) of the screen, 320 x 72.

Regions, in window coordinates (screen pixels, lines), chosen inside the frames so that they hold text only:
  body   x 20-200, y 14-44 : the three lines of the body
  gadget x 24-72,  y 53-61 : inside the Retry gadget, between its inner frame lines
  fill   x 10-300, y 14-44 : the requester's background (most frequent colour)

1.3 draws every text of dos's requester in pen 0 on pen 1, JAM2 (docs/analysis/intuition-requesters-v34.md §5.2.2).
Output: "PEN fill=<p> body=<p> gadget=<p>", where <p> lists the pens of the colours other than the fill colour found in
the region ("-" for none: the text is not visible), then OK or FAIL: FAIL unless fill is pen 1 and both texts pen 0.
On the Workbench screen (option "hires") pens are not checked against the probe palette: only visibility is.
Usage: python3 -I tests/reqpen_check.py <capture.png> [hires]
"""
import sys
from collections import Counter

from PIL import Image

ORIGIN = (76, 38)
COLOURS = [(0, 0, 0), (255, 255, 255), (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0), (255, 0, 255),
           (0, 255, 255)]


def region(im, sx, x0, x1, y0, y1):
    c = Counter()
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            c[im.getpixel((ORIGIN[0] + sx * x, ORIGIN[1] + 2 * y))] += 1
    return c


def pens(rgb):
    return "/".join(str(i) for i, c in enumerate(COLOURS) if c == rgb) or "?%02X%02X%02X" % rgb


def main():
    im = Image.open(sys.argv[1]).convert("RGB")
    hires = len(sys.argv) > 2 and sys.argv[2] == "hires"
    sx = 1 if hires else 2
    fill = region(im, sx, 10, 300, 14, 44).most_common(1)[0][0]
    found = {}
    for name, box in (("body", (20, 200, 14, 44)), ("gadget", (24, 72, 53, 61))):
        found[name] = sorted((pens(rgb) for rgb in region(im, sx, *box) if rgb != fill))
    if hires:
        ok = all(found.values())
    else:
        ok = pens(fill).split("/")[0] == "1" and all(v == ["0"] for v in found.values())
    print("PEN fill=%s body=%s gadget=%s %s" % (pens(fill), ",".join(found["body"]) or "-",
                                                ",".join(found["gadget"]) or "-", "OK" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
