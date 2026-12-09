#!/usr/bin/env python3
"""The "lit cores" video: all 9 film runs side by side in real time, one cell per core.

Every cell is one of the 192 Graviton4 cores of the c8g.48xlarge, lit by how busy it
was (from /proc/stat every 50 ms, recorded by bench/film.py at 192 threads). The top
six rows are NUMA node 0 (cores 0-95), the bottom six node 1. Panel timers are the
measured wall time of that film run; the end card shows the median of 3 timed runs.

    python3 video/render.py --still 0 --out out/video/still.png   # one frame
    python3 video/render.py --out out/video/lit-cores.mp4         # full video + sound
Needs numpy, Pillow, ffmpeg, and Inter TTFs in --fonts (default out/fonts).
"""
import argparse
import csv
import json
import math
import os
import statistics
import subprocess
import wave
from multiprocessing import Pool
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
FILM = ROOT / "results/c8g192/film"
SWEEP = ROOT / "results/c8g192/sweep.csv"

ORDER = ["c", "go", "java", "js", "python", "python-ft", "rust", "swift", "zig"]
NAMES = {"c": "C", "go": "Go", "java": "Java", "js": "JavaScript", "python": "Python",
         "python-ft": "Python no GIL", "rust": "Rust", "swift": "Swift", "zig": "Zig"}

W, H, FPS = 1080, 1350, 30
LEAD = 0.20          # the video starts 0.2 s after launch, so the first frame is already lit
START = 0.5          # film.py idles 0.5 s before each launch
CARD_GAP = 1.0       # seconds between the last finish and the end card
CARD_FADE = 0.5
CARD_HOLD = 5.0

BG = (11, 11, 11)
INK = (239, 239, 239)
INK2 = (156, 156, 156)
INK3 = (110, 110, 110)
OFF = (30, 30, 30)
GOOD = (83, 197, 86)         # success text, dark mode
BLUE = (51, 140, 237)
# sequential blue, dark → bright (palette steps 650, 550, 400, 250, 100)
RAMP = [(0.0, OFF), (0.3, (15, 74, 150)), (0.6, (27, 100, 190)), (0.85, (51, 140, 237)),
        (1.0, (132, 185, 243))]

# layout
COLS, ROWS = 16, 12
CELL, GAP = 17, 3
GRID_W = COLS * CELL + (COLS - 1) * GAP   # 317
PW = GRID_W
GX = 26                       # gap between panel columns
MX = (W - 3 * PW - 2 * GX) // 2           # 38
NUMA_GAP = 6                  # extra space between node 0 and node 1
GRID_H = ROWS * CELL + (ROWS - 1) * GAP + NUMA_GAP
PANEL_TOP = 214
NAME_H = 46
STATUS_H = 40
PH = NAME_H + GRID_H + STATUS_H
GY = (H - 92 - PANEL_TOP - 3 * PH) // 2


def fonts(d):
    d = Path(d)

    def f(name, size):
        return ImageFont.truetype(str(d / f"Inter-{name}.ttf"), size)
    return {"title": f("Bold", 46), "sub": f("Regular", 25), "name": f("SemiBold", 28),
            "timer": f("Medium", 30), "status": f("Regular", 20), "big": f("Bold", 54),
            "rank": f("SemiBold", 22), "foot": f("Regular", 21), "card_t": f("Bold", 44),
            "card_h": f("Medium", 21), "card_row": f("Medium", 34), "card_num": f("Regular", 34),
            "card_note": f("Regular", 23)}


def lut():
    xs = np.linspace(0, 1, 256)
    out = np.zeros((256, 3))
    for i, x in enumerate(xs):
        for (a, ca), (b, cb) in zip(RAMP, RAMP[1:]):
            if a <= x <= b:
                k = (x - a) / (b - a)
                out[i] = [ca[j] + (cb[j] - ca[j]) * k for j in range(3)]
                break
    return out.astype(np.float32)


def load():
    runs = {}
    for lang in ORDER:
        d = json.loads((FILM / f"{lang}.json").read_text())
        t = np.array([s[0] for s in d["samples"]], dtype=np.float64)
        busy = np.array([s[1] for s in d["samples"]], dtype=np.float32)
        runs[lang] = {"wall": d["wall_s"], "t": t, "busy": busy, "ok": d["ok"]}
    order = sorted(ORDER, key=lambda l: runs[l]["wall"])
    for i, l in enumerate(order):
        runs[l]["rank"] = i + 1
    med = {}
    with open(SWEEP) as f:
        rows = list(csv.DictReader(f))
    for lang in ORDER:
        for n in (1, 192):
            v = [float(r["wall_s"]) for r in rows if r["lang"] == lang and int(r["threads"]) == n
                 and r["ok"] in ("1", "True")]
            med[(lang, n)] = statistics.median(v)
    return runs, med


def timeline(runs):
    race_end = max(START + r["wall"] for r in runs.values()) - (START + LEAD)
    card = race_end + CARD_GAP
    return race_end, card, card + CARD_FADE + CARD_HOLD


def busy_at(run, td):
    t, b = run["t"], run["busy"]
    if td <= t[0]:
        return b[0] * 0
    if td >= t[-1]:
        return b[-1] * 0
    i = int(np.searchsorted(t, td))
    k = (td - t[i - 1]) / (t[i] - t[i - 1])
    return b[i - 1] * (1 - k) + b[i] * k


def panel_xy(i):
    r, c = divmod(i, 3)
    return MX + c * (PW + GX), PANEL_TOP + r * (PH + GY)


def cell_index_map():
    """Per pixel: which core (0..191) of which panel it belongs to, or -1."""
    idx = np.full((H, W), -1, dtype=np.int32)
    yy, xx = np.mgrid[0:CELL, 0:CELL]
    r = 3.5
    cx = np.minimum(xx + 0.5, CELL - xx - 0.5)
    cy = np.minimum(yy + 0.5, CELL - yy - 0.5)
    corner = (cx < r) & (cy < r) & ((r - cx) ** 2 + (r - cy) ** 2 > r * r)
    mask = ~corner
    for p in range(9):
        px, py = panel_xy(p)
        gy0 = py + NAME_H
        for core in range(192):
            row, col = divmod(core, COLS)
            x = px + col * (CELL + GAP)
            y = gy0 + row * (CELL + GAP) + (NUMA_GAP if row >= ROWS // 2 else 0)
            sub = idx[y:y + CELL, x:x + CELL]
            sub[mask] = p * 192 + core
    return idx


def text_tab(draw, xy, s, font, fill, anchor_right=False):
    """Tabular figures: every digit gets the width of '0'."""
    dw = font.getlength("0")
    widths = [dw if ch.isdigit() else font.getlength(ch) for ch in s]
    x, y = xy
    if anchor_right:
        x -= sum(widths)
    for ch, w in zip(s, widths):
        off = (w - font.getlength(ch)) / 2
        draw.text((x + off, y), ch, font=font, fill=fill)
        x += w


def ordinal(n):
    return {1: "1st", 2: "2nd", 3: "3rd"}.get(n, f"{n}th")


def fmt_s(v):
    return f"{v:.2f} s"


def mmss(v):
    s = round(v)
    return f"{s // 60}:{s % 60:02d}"


class Renderer:
    def __init__(self, font_dir):
        self.runs, self.med = load()
        self.race_end, self.card, self.total = timeline(self.runs)
        self.f = fonts(font_dir)
        self.lut = lut()
        self.idx = cell_index_map()
        self.valid = self.idx >= 0
        self.flat_idx = self.idx[self.valid]

    def frame(self, tv):
        td = START + LEAD + min(tv, self.race_end + 0.6)
        values = np.zeros(9 * 192, dtype=np.float32)
        state = []
        for p, lang in enumerate(ORDER):
            run = self.runs[lang]
            b = busy_at(run, td)
            values[p * 192:(p + 1) * 192] = b
            elapsed = td - START
            done = elapsed >= run["wall"]
            state.append((lang, run, min(elapsed, run["wall"]), done, int((b > 0.5).sum())))

        img = np.empty((H, W, 3), dtype=np.float32)
        img[:] = BG
        v = values[self.flat_idx]
        cols = self.lut[np.clip((v * 255).astype(np.int32), 0, 255)]
        img[self.valid] = cols
        # glow: blur the lit part and add it back
        lit = np.zeros((H // 2, W // 2, 3), dtype=np.float32)
        lit_full = np.zeros((H, W, 3), dtype=np.float32)
        lit_full[self.valid] = cols * (v[:, None] ** 2)
        lit[:] = lit_full[::2, ::2]
        glow = Image.fromarray(np.clip(lit, 0, 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(7))
        glow = np.asarray(glow.resize((W, H), Image.BILINEAR), dtype=np.float32)
        img = img + glow * 0.45
        im = Image.fromarray(np.clip(img, 0, 255).astype(np.uint8))
        d = ImageDraw.Draw(im, "RGBA")

        d.text((MX, 52), "Count every word in Wikipedia", font=self.f["title"], fill=INK)
        d.text((MX, 118), "119 GB of text · 192 cores · 9 languages, each written by Claude",
               font=self.f["sub"], fill=INK2)

        for p, (lang, run, elapsed, done, nbusy) in enumerate(state):
            px, py = panel_xy(p)
            d.text((px, py + 2), NAMES[lang], font=self.f["name"], fill=INK)
            text_tab(d, (px + PW, py + 2), f"{elapsed:.2f} s", self.f["timer"],
                     GOOD if done else INK, anchor_right=True)
            gy0 = py + NAME_H
            sy = gy0 + GRID_H + 9
            if done:
                d.rectangle((px - 2, gy0 - 2, px + GRID_W + 2, gy0 + GRID_H + 2), fill=(11, 11, 11, 150))
                cx, cy = px + GRID_W / 2, gy0 + GRID_H / 2
                d.text((cx, cy - 24), ordinal(run["rank"]), font=self.f["rank"], fill=INK2, anchor="ms")
                d.text((cx, cy + 34), fmt_s(run["wall"]), font=self.f["big"], fill=INK, anchor="ms")
                d.text((px, sy), "✓ done, output correct" if run["ok"] else "wrong output",
                       font=self.f["status"], fill=GOOD)
            else:
                d.text((px, sy), f"{nbusy} of 192 cores busy", font=self.f["status"], fill=INK2)

        d.text((MX, H - 62), "@maximbilan", font=self.f["foot"], fill=INK2)
        d.text((W - MX, H - 62), "real time · AWS c8g.48xlarge, 192 Graviton4 cores",
               font=self.f["foot"], fill=INK3, anchor="ra")

        if tv >= self.card:
            a = min(1.0, (tv - self.card) / CARD_FADE)
            im = self.end_card(im, a)
        return im

    def end_card(self, im, alpha):
        over = Image.new("RGBA", (W, H), (11, 11, 11, int(255 * alpha)))
        d = ImageDraw.Draw(over)
        a = int(255 * alpha)
        ink, ink2, ink3 = INK + (a,), INK2 + (a,), INK3 + (a,)
        langs = sorted(ORDER, key=lambda l: self.med[(l, 192)])
        x0, xr1, xr2 = MX + 20, 760, W - MX - 20
        y = 250
        d.text((x0, y), "Results", font=self.f["card_t"], fill=ink)
        d.text((x0, y + 64), "Median of 3 runs on 192 cores; one run on 1 core.",
               font=self.f["card_note"], fill=ink2)
        y += 140
        d.text((xr1, y), "192 cores", font=self.f["card_h"], fill=ink2, anchor="ra")
        d.text((xr2, y), "1 core", font=self.f["card_h"], fill=ink2, anchor="ra")
        y += 44
        rank, prev = 0, None
        for i, l in enumerate(langs):
            s192 = fmt_s(self.med[(l, 192)])
            if s192 != prev:   # equal to the hundredth of a second = same place
                rank, prev = i + 1, s192
            d.line((x0, y - 12, xr2, y - 12), fill=(48, 48, 48, a), width=1)
            d.text((x0, y), f"{rank}", font=self.f["card_num"], fill=ink3)
            d.text((x0 + 56, y), NAMES[l], font=self.f["card_row"], fill=ink)
            text_tab(d, (xr1, y), s192, self.f["card_num"], ink, anchor_right=True)
            text_tab(d, (xr2, y), mmss(self.med[(l, 1)]), self.f["card_num"], ink, anchor_right=True)
            y += 66
        y += 30
        notes = ["Each program was written by a fresh Claude agent (Opus 5.5)",
                 "from the same prompt, with no human edits. All 9 printed",
                 "the same answer: 15,747,966,971 words, 54,965,682 unique."]
        for line in notes:
            d.text((x0, y), line, font=self.f["card_note"], fill=ink2)
            y += 36
        d.text((x0, H - 62), "@maximbilan", font=self.f["foot"], fill=ink2)
        return Image.alpha_composite(im.convert("RGBA"), over).convert("RGB")


R = None


def _init(font_dir):
    global R
    R = Renderer(font_dir)


def _frame(i):
    return R.frame(i / FPS).tobytes()


def sound(r, path, sr=48000):
    """Original synthesized sound: a fan-like hum that follows how many cores are busy,
    and a chime when each program finishes (higher for the earlier finishers)."""
    n = int(r.total * sr)
    t = np.arange(n) / sr
    # activity per sample: share of all 9x192 cores busy
    fr = np.arange(0, r.total + 1 / FPS, 1 / FPS)
    act = []
    for tv in fr:
        td = START + LEAD + min(tv, r.race_end + 0.6)
        act.append(np.mean([busy_at(r.runs[l], td).mean() for l in ORDER]))
    act = np.interp(t, fr, act)
    k = int(0.08 * sr)
    act = np.convolve(act, np.ones(k) / k, mode="same")
    rng = np.random.default_rng(192)
    noise = rng.standard_normal(n)
    # two one-pole lowpasses: a soft whoosh
    a1 = math.exp(-2 * math.pi * 900 / sr)
    y = np.empty(n)
    acc = 0.0
    for i in range(n):  # cheap enough at 48 kHz for ~35 s
        acc = (1 - a1) * noise[i] + a1 * acc
        y[i] = acc
    hum = 0.55 * np.sin(2 * np.pi * 98 * t) + 0.25 * np.sin(2 * np.pi * 196.4 * t) + 0.12 * np.sin(2 * np.pi * 294 * t)
    bed = (0.9 * y / (np.abs(y).max() + 1e-9) + 0.35 * hum) * (0.05 + 0.32 * act)
    out = bed
    notes = [1318.5, 1174.7, 987.8, 880.0, 784.0, 659.3, 587.3, 493.9, 440.0]  # E6 … A4
    for l in ORDER:
        run = r.runs[l]
        tf = START + run["wall"] - (START + LEAD)
        f0 = notes[run["rank"] - 1]
        i0 = int(tf * sr)
        m = min(n - i0, int(2.5 * sr))
        if m <= 0:
            continue
        tt = np.arange(m) / sr
        env = np.exp(-tt * 3.2) * np.minimum(1, tt / 0.004)
        out[i0:i0 + m] += 0.22 * env * (np.sin(2 * np.pi * f0 * tt) + 0.3 * np.sin(2 * np.pi * 2 * f0 * tt))
    i0 = int(r.card * sr)
    m = n - i0
    tt = np.arange(m) / sr
    env = np.minimum(1, tt / 0.6) * np.exp(-tt * 0.5)
    for f0 in (220.0, 277.2, 329.6, 440.0):
        out[i0:] += 0.06 * env * np.sin(2 * np.pi * f0 * tt)
    fade = np.minimum(1, (n - np.arange(n)) / (0.6 * sr))
    out = out * fade
    out = out / max(1.0, np.abs(out).max() / 0.85)
    pcm = (out * 32767).astype(np.int16)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(pcm.tobytes())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(ROOT / "out/video/lit-cores.mp4"))
    ap.add_argument("--fonts", default=str(ROOT / "out/fonts"))
    ap.add_argument("--still", type=float, action="append", help="render frames at these video times (s)")
    ap.add_argument("--jobs", type=int, default=os.cpu_count())
    args = ap.parse_args()
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    if args.still:
        r = Renderer(args.fonts)
        for s in args.still:
            p = out if len(args.still) == 1 else out.with_name(f"{out.stem}-{s:05.2f}{out.suffix}")
            r.frame(s).save(p)
            print(p)
        return
    r = Renderer(args.fonts)
    nframes = int(round(r.total * FPS))
    wav = out.with_suffix(".wav")
    sound(r, wav)
    print(f"{nframes} frames, {r.total:.1f} s, race ends {r.race_end:.2f} s, card at {r.card:.2f} s", flush=True)
    ff = subprocess.Popen(["ffmpeg", "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
                           "-s", f"{W}x{H}", "-r", str(FPS), "-i", "-", "-i", str(wav),
                           "-c:v", "libx264", "-preset", "slow", "-crf", "14", "-pix_fmt", "yuv420p",
                           "-c:a", "aac", "-b:a", "192k", "-shortest", "-movflags", "+faststart", str(out)],
                          stdin=subprocess.PIPE)
    with Pool(args.jobs, initializer=_init, initargs=(args.fonts,)) as pool:
        for i, buf in enumerate(pool.imap(_frame, range(nframes), chunksize=4)):
            ff.stdin.write(buf)
            if i % 150 == 0:
                print(f"frame {i}/{nframes}", flush=True)
    ff.stdin.close()
    ff.wait()
    print(out, "ok" if ff.returncode == 0 else f"ffmpeg exit {ff.returncode}")


if __name__ == "__main__":
    main()
