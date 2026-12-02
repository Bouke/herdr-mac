# For the debug harness's `tearprobe`: frames of a 60x10 block at the top left, each one colour
# (frame N: red, green, blue, yellow, cyan, magenta by N mod 6), each in synchronized output
# (ESC[?2026h ... ESC[?2026l). Run it in a throwaway terminal:
#   hc run --bg -- python3 scripts/tearpattern.py [fps=120] [burst=1] [titles per second=0]
# argv[1]: frames per second (0: as fast as possible).
import sys, time
fps = float(sys.argv[1]) if len(sys.argv) > 1 else 120
# argv[2]: frames written back to back per tick (a burst), at fps/burst ticks per second.
burst = int(sys.argv[2]) if len(sys.argv) > 2 else 1
# argv[3]: title changes per second (a program animating its title), 0: none.
titles = float(sys.argv[3]) if len(sys.argv) > 3 else 0
spin = "✢✳✶✻✽"
pal = [(255,0,0),(0,255,0),(0,0,255),(255,255,0),(0,255,255),(255,0,255)]
out = sys.stdout.buffer
out.write(b"\x1b[?25l\x1b[2J\x1b[3J")
cols, rows = 60, 10  # a fixed block, inside any window's grid
n = 0
t0 = time.monotonic()
while True:
    r, g, b = pal[n % 6]
    line = b" " * cols
    parts = [b"\x1b[?2026h", b"\x1b[48;2;%d;%d;%dm" % (r, g, b)]
    for y in range(1, rows + 1):
        parts.append(b"\x1b[%d;1H" % y)
        parts.append(line)
    parts.append(b"\x1b[0m\x1b[?2026l")
    if titles > 0 and n % max(1, int(fps / titles)) == 0:
        parts.append(("\x1b]0;%s Tear test\x07" % spin[(n // max(1, int(fps / titles))) % len(spin)]).encode())
    out.write(b"".join(parts))
    out.flush()
    n += 1
    if fps > 0 and n % burst == 0:
        nxt = t0 + n / fps
        d = nxt - time.monotonic()
        if d > 0: time.sleep(d)
