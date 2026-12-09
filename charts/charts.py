#!/usr/bin/env python3
"""Charts for the lang-192 posts, from results/c8g192/sweep.csv.

    uv run --with matplotlib charts/charts.py [--out out/charts]

Writes <name>-light.png and <name>-dark.png (2160x2700, 4:5) for:
  time192   seconds on 192 cores, one bar per language
  time1     minutes on 1 core
  speedup   3x3 small multiples: speedup vs cores, ideal line, the others in gray
  scaling   speedup at 192 cores, one bar per language
  java      Java's time from 16 to 192 cores (it gets slower after 96)
Colors and marks follow the dataviz reference palette (one series hue, text inks).
"""
import argparse
import csv
import statistics
from collections import defaultdict
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib import font_manager  # noqa: E402
from matplotlib.path import Path as MPath  # noqa: E402
from matplotlib.patches import PathPatch  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
CSV = ROOT / "results/c8g192/sweep.csv"

NAMES = {"c": "C", "go": "Go", "java": "Java", "js": "JavaScript", "python": "Python",
         "python-ft": "Python (no GIL)", "rust": "Rust", "swift": "Swift", "zig": "Zig"}

THEMES = {
    "light": dict(surface="#ffffff", ink="#191919", ink2="#666666", grid="#e7e7e7",
                  base="#c2c2c2", series="#257de0", context="#d9d9d9"),
    "dark": dict(surface="#191919", ink="#efefef", ink2="#9c9c9c", grid="#303030",
                 base="#474747", series="#338ced", context="#3a3a3a"),
}

W, H, DPI = 5.4, 6.75, 400          # 2160 x 2700 px
PX = DPI / 200                      # 1 "design px" at 1080 wide = 2 output px

FOOT = ("Each program written by a fresh Claude agent from the same prompt. "
        "All 9 outputs byte-identical.\n"
        "English Wikipedia dump 2026-12-01 (119 GB) · AWS c8g.48xlarge, 192 Graviton4 cores · @maximbilan")


def fonts():
    for f in ["SF-Pro-Text-Regular.otf", "SF-Pro-Text-Medium.otf", "SF-Pro-Text-Semibold.otf",
              "SF-Pro-Display-Bold.otf", "SF-Pro-Display-Semibold.otf"]:
        p = Path("/Library/Fonts") / f
        if p.exists():
            font_manager.fontManager.addfont(str(p))
    fams = {f.name for f in font_manager.fontManager.ttflist}
    fam = "SF Pro Text" if "SF Pro Text" in fams else "DejaVu Sans"
    plt.rcParams.update({"font.family": fam, "font.size": 8.5, "axes.titlesize": 9})
    return "SF Pro Display" if "SF Pro Display" in fams else fam


def load():
    runs = defaultdict(list)
    with open(CSV) as f:
        for r in csv.DictReader(f):
            if r["ok"] in ("1", "True"):
                runs[(r["lang"], int(r["threads"]))].append(float(r["wall_s"]))
    med = {k: statistics.median(v) for k, v in runs.items()}
    n = {k: len(v) for k, v in runs.items()}
    return med, n


def figure(t, display, title, subtitle, foot=FOOT):
    fig = plt.figure(figsize=(W, H), dpi=DPI, facecolor=t["surface"])
    fig.text(0.06, 0.955, title, fontsize=15, fontweight="bold", color=t["ink"],
             family=display, va="top")
    sub_y = 0.905 if "\n" not in title else 0.858
    fig.text(0.06, sub_y, subtitle, fontsize=8.5, color=t["ink2"], va="top", linespacing=1.45)
    fig.text(0.06, 0.03, foot, fontsize=6.2, color=t["ink2"], va="bottom", linespacing=1.6)
    return fig


def hbar(ax, y, value, height, t, r_px=4):
    """A bar anchored at x=0 with a rounded data end (r_px design px)."""
    inv = ax.transData.inverted()
    x0, y0 = inv.transform((0, 0))
    x1, y1 = inv.transform((r_px * PX, r_px * PX))  # display units = output px
    rx, ry = abs(x1 - x0), abs(y1 - y0)
    rx = min(rx, value / 2)
    ry = min(ry, height / 2)
    k = 0.5523  # quarter circle as a cubic
    top, bot, end = y + height / 2, y - height / 2, value
    verts = [(0, bot), (end - rx, bot),
             (end - rx + k * rx, bot), (end, bot + ry - k * ry), (end, bot + ry),
             (end, top - ry),
             (end, top - ry + k * ry), (end - rx + k * rx, top), (end - rx, top),
             (0, top), (0, bot)]
    codes = [MPath.MOVETO, MPath.LINETO, MPath.CURVE4, MPath.CURVE4, MPath.CURVE4, MPath.LINETO,
             MPath.CURVE4, MPath.CURVE4, MPath.CURVE4, MPath.LINETO, MPath.CLOSEPOLY]
    ax.add_patch(PathPatch(MPath(verts, codes), facecolor=t["series"], edgecolor="none", zorder=3))


def bars(fig, t, items, fmt, xmax, rect=(0.27, 0.13, 0.62, 0.72)):
    """items: [(label, value)] top to bottom; single series, direct value labels, no x axis."""
    ax = fig.add_axes(rect, facecolor=t["surface"])
    n = len(items)
    ax.set_xlim(0, xmax)
    ax.set_ylim(n - 0.5, -0.5)
    for s in ax.spines.values():
        s.set_visible(False)
    ax.set_xticks([])
    ax.set_yticks(range(n))
    ax.set_yticklabels([lab for lab, _ in items], color=t["ink"], fontsize=9.5)
    ax.tick_params(axis="y", length=0, pad=8)
    ax.axvline(0, color=t["base"], lw=1, zorder=4)
    fig.canvas.draw()
    for i, (_, v) in enumerate(items):
        hbar(ax, i, v, 0.62, t)
        ax.text(v + xmax * 0.012, i, fmt(v), va="center", ha="left", color=t["ink"], fontsize=9)
    return ax


def mmss(s):
    s = round(s)
    return f"{s // 60}:{s % 60:02d}"


def chart_time192(t, display, med, n):
    langs = sorted(NAMES, key=lambda l: med[(l, 192)])
    fig = figure(t, display, "192 cores: who counts\nWikipedia fastest?",
                 "Seconds to count all 15.7 billion words in the 119 GB English\n"
                 "Wikipedia dump. Median of 3 runs. Lower is better.")
    bars(fig, t, [(NAMES[l], med[(l, 192)]) for l in langs], lambda v: f"{v:.2f} s", 33.5,
         rect=(0.27, 0.13, 0.60, 0.62))
    return fig


def chart_time1(t, display, med, n):
    langs = sorted(NAMES, key=lambda l: med[(l, 1)])
    fig = figure(t, display, "1 core: the same\nprograms, no parallelism",
                 "Minutes:seconds to count every word in the 119 GB dump\n"
                 "on a single core. One run each. Lower is better.")
    bars(fig, t, [(NAMES[l], med[(l, 1)] / 60) for l in langs], lambda v: mmss(v * 60), 56,
         rect=(0.27, 0.13, 0.60, 0.62))
    return fig


def chart_scaling(t, display, med, n):
    sp = {l: med[(l, 1)] / med[(l, 192)] for l in NAMES}
    langs = sorted(NAMES, key=lambda l: -sp[l])
    fig = figure(t, display, "Python scaled the best,\nJava the worst",
                 "How many times faster each program got on 192 cores than\n"
                 "on 1 core (1-core run vs median of 3 on 192). Perfect = 192×.")
    bars(fig, t, [(NAMES[l], sp[l]) for l in langs], lambda v: f"{v:.0f}×", 140,
         rect=(0.27, 0.13, 0.60, 0.62))
    return fig


def chart_speedup(t, display, med, n):
    threads = sorted({k[1] for k in med})
    langs = sorted(NAMES, key=lambda l: med[(l, 192)])
    curves = {l: [med[(l, 1)] / med[(l, c)] for c in threads] for l in NAMES}
    fig = figure(t, display, "Speedup from 1 to 192 cores",
                 "Times faster than the same program on 1 core. Dashed: perfect\n"
                 "scaling. Gray: the other 8 languages. Ordered by time on 192 cores.")
    left, right, top, bottom = 0.10, 0.96, 0.80, 0.15
    gw, gh = 0.035, 0.055
    pw = (right - left - 2 * gw) / 3
    ph = (top - bottom - 2 * gh) / 3
    for i, l in enumerate(langs):
        r, c = divmod(i, 3)
        ax = fig.add_axes((left + c * (pw + gw), top - (r + 1) * ph - r * gh, pw, ph),
                          facecolor=t["surface"])
        ax.set_xlim(0, 200)
        ax.set_ylim(0, 200)
        for s in ("top", "right"):
            ax.spines[s].set_visible(False)
        for s in ("left", "bottom"):
            ax.spines[s].set_color(t["base"])
            ax.spines[s].set_linewidth(0.6)
        ax.set_xticks([0, 96, 192])
        ax.set_yticks([0, 96, 192])
        ax.tick_params(colors=t["ink2"], labelsize=6.2, length=2, width=0.6, pad=2)
        if c:
            ax.set_yticklabels([])
        if r < 2:
            ax.set_xticklabels([])
        ax.grid(color=t["grid"], lw=0.5, zorder=0)
        ax.set_axisbelow(True)
        ax.plot([0, 192], [0, 192], color=t["ink2"], lw=0.8, ls=(0, (3, 2.5)), zorder=1)
        for o in NAMES:
            if o != l:
                ax.plot(threads, curves[o], color=t["context"], lw=0.8, zorder=2,
                        solid_capstyle="round")
        ax.plot(threads, curves[l], color=t["series"], lw=1.6, zorder=4, solid_capstyle="round",
                solid_joinstyle="round")
        ax.plot([192], [curves[l][-1]], "o", ms=3.6, color=t["series"], zorder=5,
                markeredgecolor=t["surface"], markeredgewidth=0.8)
        ax.set_title(NAMES[l], loc="left", color=t["ink"], fontsize=8.5, fontweight="semibold",
                     pad=4)
        ax.text(192, curves[l][-1] + 12, f"{curves[l][-1]:.0f}×", ha="right", va="bottom",
                color=t["ink"], fontsize=7.2, zorder=6)
    fig.text(left + 1.5 * pw + gw, bottom - 0.045, "cores", ha="center", color=t["ink2"], fontsize=7)
    fig.text(0.035, bottom + (top - bottom) / 2, "times faster", rotation=90, va="center",
             color=t["ink2"], fontsize=7)
    return fig


def chart_java(t, display, med, n):
    threads = [c for c in sorted({k[1] for k in med}) if c >= 16]
    ys = [med[("java", c)] for c in threads]
    fig = figure(t, display, "Java got slower\nafter 96 cores",
                 "Seconds for Java, median of 3 runs. Lower is better.\n"
                 "Same code, same input: more threads, more time.",
                 foot="CPU time spent: 347 s at 96 cores, 1,171 s at 192. The garbage collector is off "
                      "(Epsilon GC),\nso it isn't GC. The cause isn't profiled yet. "
                      "AWS c8g.48xlarge, 192 Graviton4 cores · @maximbilan")
    ax = fig.add_axes((0.12, 0.19, 0.82, 0.55), facecolor=t["surface"])
    ax.set_xlim(0, 200)
    ax.set_ylim(0, 18)
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
    for s in ("left", "bottom"):
        ax.spines[s].set_color(t["base"])
        ax.spines[s].set_linewidth(0.6)
    ax.set_xticks([16, 32, 48, 64, 96, 128, 160, 192])
    ax.set_yticks([0, 4, 8, 12, 16])
    ax.set_yticklabels(["0", "4", "8", "12", "16 s"])
    ax.tick_params(colors=t["ink2"], labelsize=7, length=2, width=0.6)
    ax.grid(axis="y", color=t["grid"], lw=0.5)
    ax.set_axisbelow(True)
    ax.plot(threads, ys, color=t["series"], lw=1.6, solid_joinstyle="round", zorder=3)
    ax.plot(threads, ys, "o", ms=4, color=t["series"], markeredgecolor=t["surface"],
            markeredgewidth=0.9, zorder=4)
    best = threads[ys.index(min(ys))]
    ax.annotate(f"fastest: {min(ys):.2f} s\non {best} cores", (best, min(ys)), (best, min(ys) - 0.9),
                ha="center", va="top", color=t["ink"], fontsize=8)
    ax.annotate(f"{ys[-1]:.2f} s on 192 cores", (192, ys[-1]), (192, ys[-1] + 0.8), ha="right",
                va="bottom", color=t["ink"], fontsize=8)
    ax.set_xlabel("cores", color=t["ink2"], fontsize=7, labelpad=6)
    return fig


CHARTS = {"time192": chart_time192, "time1": chart_time1, "scaling": chart_scaling,
          "speedup": chart_speedup, "java": chart_java}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(ROOT / "out/charts"))
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    display = fonts()
    med, n = load()
    for name, fn in CHARTS.items():
        if args.only and name not in args.only.split(","):
            continue
        for theme, t in THEMES.items():
            fig = fn(t, display, med, n)
            p = out / f"{name}-{theme}.png"
            fig.savefig(p, dpi=DPI, facecolor=t["surface"])
            plt.close(fig)
            print(p)


if __name__ == "__main__":
    main()
