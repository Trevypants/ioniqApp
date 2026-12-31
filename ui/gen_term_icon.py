#!/usr/bin/env python3
"""Draw the Terminal window and prompt."""
import sys

from _icon_common import parse_icon_args, render, sd_round_rect_outline, sd_segment, write_icon_png


def terminal(x, y, theme):
    frame = sd_round_rect_outline(x, y, 0, 0, 37, 32, 10)
    divider = sd_segment(x, y, -36, -15, 36, -15)
    prompt = min(sd_segment(x, y, -20, -2, -5, 8),
                 sd_segment(x, y, -5, 8, -20, 18))
    cursor = sd_segment(x, y, 5, 18, 21, 18)
    if theme == "kia":
        return min(frame, divider, prompt), cursor
    if theme == "genesis":
        # A brushed face with a cut-out prompt and a copper title bar.
        face = max(abs(x) - 34.5, abs(y - 7) - 22, 3.6 - min(prompt, cursor))
        return min(frame - 2.5, face), max(abs(x) - 30, abs(y + 22) - 4)
    return min(frame - 3, divider - 2, prompt - 3.2), cursor - 3.2


def generate_icon(out_path, brand="hyundai"):
    write_icon_png(out_path, render(terminal, brand))


if __name__ == "__main__":
    brand, out = parse_icon_args(sys.argv[1:], "build/icon_ioniq_terminal.png")
    generate_icon(out, brand)
