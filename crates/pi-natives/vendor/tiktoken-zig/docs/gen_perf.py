#!/usr/bin/env python3
"""Generate docs/perf.svg — tiktoken-zig throughput before/after chart.

Run:  python3 docs/gen_perf.py
Data lives in the arrays below; regenerate after re-running the benchmark
(zig build -Doptimize=ReleaseFast bench --) and updating README's table.
"""

TOKENIZERS = ["r50k", "p50k", "p50k_edit", "cl100k", "o200k", "o200k_harmony"]

# (before, after) single-thread encodeOrdinary, MB/s
BEFORE = [15.0, 14.5, 15.5, 15.8, 7.4, 7.1]
AFTER = [53.1, 53.7, 53.6, 53.1, 23.0, 23.4]

# (seq, parallel) encodeOrdinaryBatch / BatchParallel, MB/s
BATCH_SEQ = [53.9, 53.7, 55.1, 48.3, 22.2, 22.1]
BATCH_PAR = [286.5, 285.3, 292.8, 263.4, 132.9, 135.2]

# Layout (light theme via CSS variables; dark mode handled by the media query)
X0, X1 = 100.0, 904.0  # plot area
GW = (X1 - X0) / len(TOKENIZERS)
BAR_W, BAR_GAP, BAR_R = 44, 8, 4
PLOT_Y0_1, PLOT_Y1_1 = 352, 112  # chart 1: bottom, top
PLOT_Y0_2, PLOT_Y1_2 = 712, 472  # chart 2: bottom, top
SCALE_1, SCALE_2 = 60, 300       # axis max
TICKS_1, TICKS_2 = range(0, 61, 10), range(0, 301, 50)

CSS = """<style>
  svg { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
  svg { --ink:#1f2328; --muted:#59636e; --grid:#d0d7de; --axis:#1f2328;
         --panel:#f6f8fa; --before:#9aa4b0; --after:#2da44e; --speedup:#c00000; }
  @media (prefers-color-scheme: dark) {
    svg { --ink:#e6edf3; --muted:#8b949e; --grid:#21262d; --axis:#e6edf3;
           --panel:#161b22; --before:#6e7681; --after:#3fb950; --speedup:#f85149; }
  }
</style>"""


def bar_path(x, top, base):
    """Rounded-top-only bar path from baseline `base` up to `top`."""
    r = BAR_R
    return (
        f'M{x:.1f},{base} L{x:.1f},{top + r:.1f} '
        f'Q{x:.1f},{top:.1f} {x + r:.1f},{top:.1f} '
        f'L{x + BAR_W - r:.1f},{top:.1f} '
        f'Q{x + BAR_W:.1f},{top:.1f} {x + BAR_W:.1f},{top + r:.1f} '
        f'L{x + BAR_W:.1f},{base} Z'
    )


def chart(data_a, data_b, y_top, y_base, scale, ticks, panel_y, title, leg_a, leg_b):
    parts = [
        f'<rect x="24" y="{panel_y}" width="912" height="336" rx="10" fill="var(--panel)"/>',
        f'<text x="40" y="{panel_y + 24}" font-size="14" font-weight="600" fill="var(--ink)">{title}</text>',
        f'<rect x="764" y="{panel_y + 12}" width="13" height="13" rx="3" fill="var(--before)"/>',
        f'<text x="783" y="{panel_y + 23}" font-size="12" fill="var(--ink)">{leg_a}</text>',
        f'<rect x="840" y="{panel_y + 12}" width="13" height="13" rx="3" fill="var(--after)"/>',
        f'<text x="859" y="{panel_y + 23}" font-size="12" fill="var(--ink)">{leg_b}</text>',
    ]
    # grid + y-axis labels
    for v in ticks:
        y = y_base - v * (y_base - y_top) / scale
        if v:
            parts.append(f'<line x1="{X0}" y1="{y:.1f}" x2="{X1}" y2="{y:.1f}" stroke="var(--grid)" stroke-width="0.5"/>')
        parts.append(f'<text x="{X0 - 8}" y="{y + 4:.1f}" font-size="11" text-anchor="end" fill="var(--muted)">{v}</text>')
    parts.append(f'<line x1="{X0}" y1="{y_base}" x2="{X0}" y2="{y_top}" stroke="var(--axis)" stroke-width="1"/>')
    parts.append(f'<line x1="{X0}" y1="{y_base}" x2="{X1}" y2="{y_base}" stroke="var(--axis)" stroke-width="1"/>')
    # bars
    for i, name in enumerate(TOKENIZERS):
        cx = X0 + GW * (i + 0.5)
        x1, x2 = cx - (BAR_W + BAR_GAP) / 2, cx + BAR_GAP / 2
        t1 = y_base - data_a[i] * (y_base - y_top) / scale
        t2 = y_base - data_b[i] * (y_base - y_top) / scale
        parts.append(f'<path d="{bar_path(x1, t1, y_base)}" fill="var(--before)"/>')
        parts.append(f'<path d="{bar_path(x2, t2, y_base)}" fill="var(--after)"/>')
        parts.append(f'<text x="{x1 + BAR_W / 2:.1f}" y="{t1 - 6:.1f}" font-size="10.5" text-anchor="middle" fill="var(--muted)">{data_a[i]:.1f}</text>')
        parts.append(f'<text x="{x2 + BAR_W / 2:.1f}" y="{t2 - 6:.1f}" font-size="11" font-weight="700" text-anchor="middle" fill="var(--after)">{data_b[i]:.1f}</text>')
        parts.append(f'<text x="{cx:.1f}" y="{t2 - 22:.1f}" font-size="12" font-weight="700" text-anchor="middle" fill="var(--speedup)">{data_b[i] / data_a[i]:.1f}x</text>')
        parts.append(f'<text x="{cx:.1f}" y="{y_base + 22:.1f}" font-size="12" font-weight="500" text-anchor="middle" fill="var(--ink)">{name}</text>')
    return parts


parts = [
    '<svg xmlns="http://www.w3.org/2000/svg" width="960" height="812" viewBox="0 0 960 812" '
    'role="img" aria-label="tiktoken-zig tokenizer throughput: single-thread encodeOrdinary is '
    '3.1x to 3.7x faster than before; parallel batch encode scales 5.3x to 6.1x over sequential.">',
    CSS,
]
parts += chart(BEFORE, AFTER, PLOT_Y1_1, PLOT_Y0_1, SCALE_1, TICKS_1, 64,
               "Single-thread encode — encodeOrdinary (MB/s)", "before", "after")
parts += chart(BATCH_SEQ, BATCH_PAR, PLOT_Y1_2, PLOT_Y0_2, SCALE_2, TICKS_2, 424,
               "Batch encode — 69k texts, sequential vs thread pool (MB/s)", "sequential", "parallel")
parts.append(
    '<text x="480" y="790" font-size="11" fill="var(--muted)" text-anchor="middle">'
    'Hardware: Ryzen 5 5500 (6C/12T) · zig build -Doptimize=ReleaseFast bench -- · '
    '~4.4 MB public-domain corpus · 8 iterations · higher is better</text>'
)
parts.append('</svg>')

with open("docs/perf.svg", "w") as f:
    f.write("\n".join(parts))
print("wrote docs/perf.svg")
