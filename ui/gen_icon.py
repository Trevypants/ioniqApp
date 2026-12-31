#!/usr/bin/env python3
"""Draw the wireless signal and two switches on the Control tile."""
import math
import sys

from _icon_common import parse_icon_args, render, sd_round_rect_outline, sd_top_arc, write_icon_png


def control(x, y, theme):
    waves = min(sd_top_arc(x, y, 0, -9, r, 0.766, 0.643) for r in (16, 27))
    top = math.hypot(max(abs(x) - 23, 0), y - 2) - 11
    bottom = sd_round_rect_outline(x, y, 0, 30, 32, 9, 9)
    on = math.hypot(x - 23, y - 2)
    off = math.hypot(x + 23, y - 30)
    if theme == "kia":
        track = sd_round_rect_outline(x, y, 0, 30, 34, 11, 11)
        return min(waves, abs(top), track), min(abs(on - 3.5), abs(off - 3.5))

    body = min(waves - 3.4, max(top, 7 - on), bottom - 2.3)
    return body, off - 5.3


def generate_icon(out_path, brand="hyundai"):
    write_icon_png(out_path, render(control, brand))


if __name__ == "__main__":
    brand, out = parse_icon_args(sys.argv[1:], "build/icon_ioniq_control.png")
    generate_icon(out, brand)
