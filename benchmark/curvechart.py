#!/usr/bin/env python3
"""
Build the Phase 4 performance-curve charts from the measured sweep.

One deployment per rung, so every point sits at identical cluster uptime.
Each row is the 12-minute measurement window of that rung's own deployment.
"""
import math, json, html, os
_B = os.path.dirname(os.path.abspath(__file__))

OUT = os.path.join(_B, "curve-out", "performance-curve.html")
os.makedirs(os.path.dirname(OUT), exist_ok=True)

# rung, ops-in-flight, ops/s, p50, p90, p99, p99.9, p99.99, srv cpu %, cores busy, ipc, client cpu %
ROWS = [
    ("c1",    5,  30960, 0.188, 0.259, 0.317, 0.398,  0.994,  5.25, 0.415, 0.375,  3.3),
    ("c2",   10,  49141, 0.234, 0.357, 0.478, 0.601,  1.788,  8.05, 0.640, 0.365,  5.1),
    ("c4",   23,  83556, 0.265, 0.407, 0.559, 0.953,  3.679, 12.00, 0.965, 0.350,  8.9),
    ("c8",   42, 129953, 0.329, 0.510, 1.073, 2.265,  4.723, 16.65, 1.330, 0.350, 13.7),
    ("c16",  92, 180538, 0.483, 0.748, 1.175, 2.891, 10.031, 21.50, 1.720, 0.345, 20.8),
    ("c24", 140, 191977, 0.582, 1.340, 2.567, 5.139, 12.679, 21.60, 1.730, 0.350, 24.3),
    ("c48", 286, 217369, 1.030, 2.503, 4.111,10.431, 21.183, 22.85, 1.830, 0.360, 33.8),
]

SERIES = [
    ("p50",   3, "p50"),
    ("p90",   4, "p90"),
    ("p99",   5, "p99"),
    ("p999",  6, "p99.9"),
    ("p9999", 7, "p99.99"),
]

# Stall cycles as a share of all cycles, node 129.40.56.124 (node .120 agrees within ~1 point).
# Measured with the POWER completion-stall counters, four events per group so nothing multiplexes.
# label, % at 6 in flight, % at 288 in flight
STALL_SYNC = [
    ("Heavyweight barrier (hwsync)",   27.13, 25.24),
    ("Store-conditional / CAS (stcx)",  5.47,  5.87),
    ("Lightweight barrier (lwsync)",    1.26,  1.30),
]
STALL_MEM = [
    ("Data miss, served by L2/L3",      4.01,  4.59),
    ("Data miss, missed L3",            3.00,  6.18),
    ("Data miss, from local memory",    0.44,  1.12),
]

# Capacity actually in use, from 30 thread dumps per rung on each node (~432 threads a dump).
# label, % of capacity at 6 in flight, % at 288, raw-at-6, raw-at-288
#
# ⚠️ "Stripe threads doing work" is RUNNABLE *minus* the ones sitting in StripeConcurrentQueue.take,
# which is the spin before parking on an EMPTY queue. Counting RUNNABLE alone would say 3.7 of 8
# threads busy at the ceiling; 62% of those were spinning with nothing to do. The same trap applies
# to the 64 NIO selector threads, which report 100% RUNNABLE while blocked in epoll_wait.
THREADS = [
    ("Physical cores busy (of 8 per node)",      5.3, 22.9, "0.42 cores",  "1.83 cores"),
    ("Stripe threads doing work (of 8)",         1.7, 17.5, "0.13 threads", "1.40 threads"),
    ("Connector threads mid-operation (of 256)", 0.4, 26.1, "1.1 threads",  "66.8 threads"),
    ("Threads blocked on a lock (of 432)",       0.0,  0.0, "0",            "0"),
]

W, H = 780, 430
ML, MR, MT, MB = 70, 116, 20, 52
PW, PH = W - ML - MR, H - MT - MB


def esc(s):
    return html.escape(str(s))


# ---------------------------------------------------------------- scales
def lin(v, lo, hi, a, b):
    return a + (v - lo) / (hi - lo) * (b - a)


def logs(v, lo, hi, a, b):
    return a + (math.log10(v) - math.log10(lo)) / (math.log10(hi) - math.log10(lo)) * (b - a)


def fmt_k(v):
    return f"{v/1000:.0f}K" if v else "0"


def path_of(pts):
    return "M " + " L ".join(f"{x:.1f} {y:.1f}" for x, y in pts)


# ================================================================ CHART 1
# Latency percentiles vs achieved throughput. Ordinal ramp, log y.
def chart_latency():
    xlo, xhi = 0, 230000
    ylo, yhi = 0.15, 26.0
    X = lambda v: lin(v, xlo, xhi, ML, ML + PW)
    Y = lambda v: lin(math.log10(v), math.log10(ylo), math.log10(yhi), MT + PH, MT)

    s = []
    # gridlines
    yticks = [0.2, 0.5, 1, 2, 5, 10, 20]
    for t in yticks:
        y = Y(t)
        s.append(f'<line class="grid" x1="{ML}" y1="{y:.1f}" x2="{ML+PW}" y2="{y:.1f}"/>')
        lab = f"{t:g}"
        s.append(f'<text class="tick" x="{ML-10}" y="{y+4:.1f}" text-anchor="end">{lab}</text>')
    for t in [0, 50000, 100000, 150000, 200000]:
        x = X(t)
        s.append(f'<text class="tick" x="{x:.1f}" y="{MT+PH+22}" text-anchor="middle">{fmt_k(t)}</text>')
    s.append(f'<line class="axis" x1="{ML}" y1="{MT+PH}" x2="{ML+PW}" y2="{MT+PH}"/>')

    # series
    for key, idx, label in SERIES:
        pts = [(X(r[2]), Y(r[idx])) for r in ROWS]
        s.append(f'<path class="ln" d="{path_of(pts)}" stroke="var(--{key})"/>')
    for key, idx, label in SERIES:
        for r in ROWS:
            s.append(f'<circle class="dot" cx="{X(r[2]):.1f}" cy="{Y(r[idx]):.1f}" r="4" '
                     f'fill="var(--{key})"/>')
    # direct end labels (well separated on a log axis at the right edge)
    for key, idx, label in SERIES:
        r = ROWS[-1]
        s.append(f'<line x1="{X(r[2])+6:.1f}" y1="{Y(r[idx]):.1f}" x2="{ML+PW+12}" '
                 f'y2="{Y(r[idx]):.1f}" stroke="var(--{key})" stroke-width="2"/>')
        s.append(f'<text class="endlab" x="{ML+PW+18}" y="{Y(r[idx])+4:.1f}">{label}'
                 f'<tspan class="endval"> {r[idx]:g}</tspan></text>')

    # hover layer
    for i, r in enumerate(ROWS):
        x = X(r[2])
        s.append(f'<rect class="hit" data-i="{i}" x="{x-26:.1f}" y="{MT}" width="52" '
                 f'height="{PH}" fill="transparent"/>')
    s.append(f'<line class="cross" x1="0" y1="{MT}" x2="0" y2="{MT+PH}" style="display:none"/>')

    body = "\n".join(s)
    return f'''<svg viewBox="0 0 {W} {H}" class="chart" id="c1svg" role="img"
     aria-label="Latency percentiles against achieved throughput, log scale">
  <text class="axtitle" x="{ML+PW/2}" y="{H-8}" text-anchor="middle">Achieved throughput (operations / second)</text>
  <text class="axtitle" transform="translate(16,{MT+PH/2}) rotate(-90)" text-anchor="middle">Latency (ms, log scale)</text>
  {body}
</svg>'''


# ================================================================ CHART 2
# Throughput vs offered load. Single series -> no legend.
def chart_throughput():
    w, h = 780, 330
    ml, mr, mt, mb = 70, 60, 20, 52
    pw, ph = w - ml - mr, h - mt - mb
    xlo, xhi = 4, 330
    X = lambda v: lin(math.log10(v), math.log10(xlo), math.log10(xhi), ml, ml + pw)
    Y = lambda v: lin(v, 0, 240000, mt + ph, mt)
    s = []
    for t in [0, 50000, 100000, 150000, 200000]:
        y = Y(t)
        s.append(f'<line class="grid" x1="{ml}" y1="{y:.1f}" x2="{ml+pw}" y2="{y:.1f}"/>')
        s.append(f'<text class="tick" x="{ml-10}" y="{y+4:.1f}" text-anchor="end">{fmt_k(t)}</text>')
    for t in [5, 10, 25, 50, 100, 200, 300]:
        s.append(f'<text class="tick" x="{X(t):.1f}" y="{mt+ph+22}" text-anchor="middle">{t}</text>')
    s.append(f'<line class="axis" x1="{ml}" y1="{mt+ph}" x2="{ml+pw}" y2="{mt+ph}"/>')
    pts = [(X(r[1]), Y(r[2])) for r in ROWS]
    s.append(f'<path class="ln" d="{path_of(pts)}" stroke="var(--s1)"/>')
    for r in ROWS:
        s.append(f'<circle class="dot" cx="{X(r[1]):.1f}" cy="{Y(r[2]):.1f}" r="4" fill="var(--s1)"/>')
    # label only the extremes -- never a number on every point
    r0, rl = ROWS[0], ROWS[-1]
    s.append(f'<text class="endlab" x="{X(r0[1])+10:.1f}" y="{Y(r0[2])+4:.1f}">{r0[2]:,}</text>')
    s.append(f'<text class="endlab" x="{X(rl[1]):.1f}" y="{Y(rl[2])-12:.1f}" text-anchor="end">{rl[2]:,}</text>')
    for i, r in enumerate(ROWS):
        s.append(f'<rect class="hit2" data-i="{i}" x="{X(r[1])-26:.1f}" y="{mt}" width="52" '
                 f'height="{ph}" fill="transparent"/>')
    body = "\n".join(s)
    return f'''<svg viewBox="0 0 {w} {h}" class="chart" id="c2svg" role="img"
     aria-label="Achieved throughput against offered load">
  <text class="axtitle" x="{ml+pw/2}" y="{h-8}" text-anchor="middle">Operations in flight (log scale)</text>
  <text class="axtitle" transform="translate(16,{mt+ph/2}) rotate(-90)" text-anchor="middle">Throughput (ops/s)</text>
  {body}
</svg>'''


# ================================================================ CHART 3
# Capacity: two small multiples, one measure each. Never a dual axis.
def panel(title, idx, ymax, ylab, fmtf, sub, nt=4):
    w, h = 380, 300
    ml, mr, mt, mb = 56, 24, 30, 52
    pw, ph = w - ml - mr, h - mt - mb
    X = lambda v: lin(v, 0, 230000, ml, ml + pw)
    Y = lambda v: lin(v, 0, ymax, mt + ph, mt)
    s = []
    for k in range(nt + 1):
        t = ymax * k / nt
        y = Y(t)
        s.append(f'<line class="grid" x1="{ml}" y1="{y:.1f}" x2="{ml+pw}" y2="{y:.1f}"/>')
        s.append(f'<text class="tick" x="{ml-8}" y="{y+4:.1f}" text-anchor="end">{fmtf(t)}</text>')
    for t in [0, 100000, 200000]:
        s.append(f'<text class="tick" x="{X(t):.1f}" y="{mt+ph+22}" text-anchor="middle">{fmt_k(t)}</text>')
    s.append(f'<line class="axis" x1="{ml}" y1="{mt+ph}" x2="{ml+pw}" y2="{mt+ph}"/>')
    pts = [(X(r[2]), Y(r[idx])) for r in ROWS]
    s.append(f'<path class="ln" d="{path_of(pts)}" stroke="var(--s1)"/>')
    for r in ROWS:
        s.append(f'<circle class="dot" cx="{X(r[2]):.1f}" cy="{Y(r[idx]):.1f}" r="4" fill="var(--s1)"/>')
    rl = ROWS[-1]
    lx, ly = X(rl[2]), Y(rl[idx])
    s.append(f'<line x1="{lx:.1f}" y1="{ly-8:.1f}" x2="{lx:.1f}" y2="{ly-17:.1f}" '
             f'stroke="var(--axis)" stroke-width="1"/>')
    s.append(f'<text class="endlab" x="{lx+4:.1f}" y="{ly-22:.1f}" text-anchor="end">{sub}</text>')
    body = "\n".join(s)
    return f'''<figure class="panel">
<figcaption>{esc(title)}</figcaption>
<svg viewBox="0 0 {w} {h}" class="chart" role="img" aria-label="{esc(title)}">
  <text class="axtitle" x="{ml+pw/2}" y="{h-8}" text-anchor="middle">Throughput (ops/s)</text>
  <text class="axtitle" transform="translate(14,{mt+ph/2}) rotate(-90)" text-anchor="middle">{esc(ylab)}</text>
  {body}
</svg></figure>'''


# ================================================================ CHART 4
# Where the cycles go. Grouped horizontal bars; the two load levels are ORDERED, so they take two
# steps of one hue rather than two colours -- the reader sees "more load" as "deeper" without
# consulting the legend.
def hbar(x0, x1, y, h, r=4):
    """Square at the baseline, rounded at the data end -- never rounded at both."""
    if x1 - x0 <= r:
        return f'M {x0:.1f} {y:.1f} L {x1:.1f} {y:.1f} L {x1:.1f} {y+h:.1f} L {x0:.1f} {y+h:.1f} Z'
    return (f'M {x0:.1f} {y:.1f} L {x1-r:.1f} {y:.1f} Q {x1:.1f} {y:.1f} {x1:.1f} {y+r:.1f} '
            f'L {x1:.1f} {y+h-r:.1f} Q {x1:.1f} {y+h:.1f} {x1-r:.1f} {y+h:.1f} '
            f'L {x0:.1f} {y+h:.1f} Z')


def chart_stalls():
    w = 780
    ml, mr, mt, mb = 252, 74, 14, 48
    pw = w - ml - mr
    pitch, bh, gap, head = 40, 12, 2, 26
    rows = len(STALL_SYNC) + len(STALL_MEM)
    ph = 2 * head + rows * pitch
    h = mt + ph + mb
    xmax = 30.0
    X = lambda v: ml + v / xmax * pw
    s = []
    for t in [0, 5, 10, 15, 20, 25, 30]:
        x = X(t)
        s.append(f'<line class="grid" x1="{x:.1f}" y1="{mt}" x2="{x:.1f}" y2="{mt+ph}"/>')
        s.append(f'<text class="tick" x="{x:.1f}" y="{mt+ph+20}" text-anchor="middle">{t}%</text>')
    s.append(f'<line class="axis" x1="{ml}" y1="{mt}" x2="{ml}" y2="{mt+ph}"/>')

    y = mt
    for title, block in (("SYNCHRONISATION", STALL_SYNC), ("MEMORY", STALL_MEM)):
        s.append(f'<text class="grouphead" x="0" y="{y+16:.1f}">{esc(title)}</text>')
        y += head
        for lab, lo, hi in block:
            s.append(f'<text class="rowlab" x="{ml-14}" y="{y+16:.1f}" text-anchor="end">{esc(lab)}</text>')
            for v, var in ((lo, "lo"), (hi, "hi")):
                yy = y + (0 if var == "lo" else bh + gap)
                s.append(f'<path d="{hbar(ml, X(v), yy, bh)}" fill="var(--{var})"/>')
                s.append(f'<text class="barval" x="{X(v)+7:.1f}" y="{yy+bh-2.5:.1f}">{v:.1f}</text>')
            s.append(f'<rect class="hit3" data-k="{esc(lab)}" data-lo="{lo}" data-hi="{hi}" '
                     f'x="{ml}" y="{y-3:.1f}" width="{pw}" height="{2*bh+gap+6}" fill="transparent"/>')
            y += pitch
    body = "\n".join(s)
    return f'''<svg viewBox="0 0 {w} {h}" class="chart" id="c4svg" role="img"
     aria-label="Stall cycles by cause, as a share of all cycles, at two load levels">
  <text class="axtitle" x="{ml+pw/2}" y="{h-8}" text-anchor="middle">Share of all cycles</text>
  {body}
</svg>'''


def chart_threads():
    w = 780
    ml, mr, mt, mb = 300, 70, 14, 48
    pw = w - ml - mr
    pitch, bh, gap = 46, 12, 2
    ph = len(THREADS) * pitch
    h = mt + ph + mb
    X = lambda v: ml + v / 100.0 * pw
    s = []
    for t in [0, 25, 50, 75, 100]:
        x = X(t)
        s.append(f'<line class="grid" x1="{x:.1f}" y1="{mt}" x2="{x:.1f}" y2="{mt+ph}"/>')
        s.append(f'<text class="tick" x="{x:.1f}" y="{mt+ph+20}" text-anchor="middle">{t}%</text>')
    s.append(f'<line class="axis" x1="{ml}" y1="{mt}" x2="{ml}" y2="{mt+ph}"/>')
    y = mt + 4
    for lab, lo, hi, rlo, rhi in THREADS:
        s.append(f'<text class="rowlab" x="{ml-14}" y="{y+16:.1f}" text-anchor="end">{esc(lab)}</text>')
        for v, var in ((lo, "lo"), (hi, "hi")):
            yy = y + (0 if var == "lo" else bh + gap)
            # A zero value draws no bar -- the absent mark IS the reading, and a 1px sliver
            # would misread as "a little contention".
            if v > 0:
                s.append(f'<path d="{hbar(ml, X(v), yy, bh)}" fill="var(--{var})"/>')
            s.append(f'<text class="barval" x="{X(v)+7:.1f}" y="{yy+bh-2.5:.1f}">{v:.1f}</text>')
        s.append(f'<rect class="hit5" data-k="{esc(lab)}" data-lo="{esc(rlo)}" data-hi="{esc(rhi)}" '
                 f'x="{ml}" y="{y-3:.1f}" width="{pw}" height="{2*bh+gap+6}" fill="transparent"/>')
        y += pitch
    body = "\n".join(s)
    return f'''<svg viewBox="0 0 {w} {h}" class="chart" id="c5svg" role="img"
     aria-label="Share of capacity in use, at two load levels">
  <text class="axtitle" x="{ml+pw/2}" y="{h-8}" text-anchor="middle">Share of capacity in use</text>
  {body}
</svg>'''


def table_threads():
    rows = ""
    for lab, lo, hi, rlo, rhi in THREADS:
        rows += (f"<tr><td>{esc(lab)}</td><td>{esc(rlo)}</td><td>{lo:.1f}%</td>"
                 f"<td>{esc(rhi)}</td><td>{hi:.1f}%</td></tr>")
    return ('<table><caption>Capacity in use, per node</caption><thead><tr><th>Resource</th>'
            '<th>6 in flight</th><th>%</th><th>288 in flight</th><th>%</th>'
            '</tr></thead><tbody>' + rows + '</tbody></table>')


def table_stalls():
    rows = ""
    for title, block in (("Synchronisation", STALL_SYNC), ("Memory", STALL_MEM)):
        sl = sum(b[1] for b in block); sh = sum(b[2] for b in block)
        for lab, lo, hi in block:
            rows += f"<tr><td>{esc(title)}</td><td>{esc(lab)}</td><td>{lo:.2f}%</td><td>{hi:.2f}%</td></tr>"
        rows += (f"<tr><td></td><td><strong>{esc(title)} subtotal</strong></td>"
                 f"<td><strong>{sl:.2f}%</strong></td><td><strong>{sh:.2f}%</strong></td></tr>")
    return ('<table><caption>Stall cycles by cause, as a share of all cycles</caption><thead><tr>'
            '<th>Family</th><th>Cause</th><th>6 in flight</th><th>288 in flight</th>'
            '</tr></thead><tbody>' + rows + '</tbody></table>')


# ================================================================ tables
def table_latency():
    head = "".join(f"<th>{esc(l)}</th>" for _, _, l in SERIES)
    rows = ""
    for r in ROWS:
        cells = "".join(f"<td>{r[i]:g}</td>" for _, i, _ in SERIES)
        rows += (f"<tr><td>{r[1]}</td><td>{r[2]:,}</td>{cells}</tr>")
    return (f'<table><caption>Latency percentiles by rung (ms)</caption><thead><tr>'
            f'<th>In flight</th><th>ops/s</th>{head}</tr></thead><tbody>{rows}</tbody></table>')


def table_capacity():
    rows = ""
    for r in ROWS:
        rows += (f"<tr><td>{r[1]}</td><td>{r[2]:,}</td><td>{r[9]:.2f}</td>"
                 f"<td>{r[8]:.1f}%</td><td>{r[10]:.2f}</td><td>{r[11]:.1f}%</td></tr>")
    return ('<table><caption>Capacity and efficiency by rung</caption><thead><tr>'
            '<th>In flight</th><th>ops/s</th><th>Cores busy (of 8)</th>'
            '<th>Reported CPU</th><th>IPC</th><th>Client CPU</th>'
            '</tr></thead><tbody>' + rows + '</tbody></table>')


DATA = [{"rung": r[0], "flight": r[1], "ops": r[2], "p50": r[3], "p90": r[4],
         "p99": r[5], "p999": r[6], "p9999": r[7], "cores": r[9], "ipc": r[10],
         "cli": r[11], "srv": r[8]} for r in ROWS]

CSS = """
:root { color-scheme: light dark; }
.viz-root{
  color-scheme: light;
  --surface-1:#ffffff; --plane:#f9f9f9;
  --text-primary:#191919; --text-secondary:#666666;
  --grid:#e7e7e7; --axis:#c2c2c2; --border:rgba(11,11,11,0.10);
  --s1:#257de0;
  --p50:#84b9f3; --p90:#519ced; --p99:#257de0; --p999:#1b64be; --p9999:#0f4a96;
  --lo:#84b9f3; --hi:#1b64be;
}
@media (prefers-color-scheme: dark){
  :root:where(:not([data-theme="light"])) .viz-root{
    color-scheme: dark;
    --surface-1:#191919; --plane:#0b0b0b;
    --text-primary:#efefef; --text-secondary:#9c9c9c;
    --grid:#303030; --axis:#474747; --border:rgba(255,255,255,0.10);
    --s1:#338ced;
    --p50:#1757ac; --p90:#2370cd; --p99:#338ced; --p999:#6aabf1; --p9999:#9dc8f7;
    --lo:#1757ac; --hi:#9dc8f7;
  }
}
:root[data-theme="dark"] .viz-root{
  color-scheme: dark;
  --surface-1:#191919; --plane:#0b0b0b;
  --text-primary:#efefef; --text-secondary:#9c9c9c;
  --grid:#303030; --axis:#474747; --border:rgba(255,255,255,0.10);
  --s1:#338ced;
  --p50:#1757ac; --p90:#2370cd; --p99:#338ced; --p999:#6aabf1; --p9999:#9dc8f7;
  --lo:#1757ac; --hi:#9dc8f7;
}
*{box-sizing:border-box}
body{margin:0;background:var(--plane);font-family:system-ui,-apple-system,"Segoe UI",sans-serif;}
.viz-root{background:var(--plane);color:var(--text-primary);padding:28px 24px 60px;}
.wrap{max-width:860px;margin:0 auto;}
h1{font-size:23px;font-weight:600;margin:0 0 6px;letter-spacing:-0.01em}
.sub{color:var(--text-secondary);font-size:13.5px;line-height:1.55;margin:0 0 4px;}
.card{background:var(--surface-1);border:1px solid var(--border);border-radius:10px;
      padding:20px 20px 10px;margin:22px 0;}
.card h2{font-size:16px;font-weight:600;margin:0 0 3px;}
.card p.note{color:var(--text-secondary);font-size:13px;line-height:1.55;margin:0 0 10px;}
.chart{width:100%;height:auto;display:block;overflow:visible}
.grid{stroke:var(--grid);stroke-width:1}
.axis{stroke:var(--axis);stroke-width:1}
.tick{fill:var(--text-secondary);font-size:11.5px;font-variant-numeric:tabular-nums}
.axtitle{fill:var(--text-secondary);font-size:12px}
.ln{fill:none;stroke-width:2;stroke-linejoin:round;stroke-linecap:round}
.dot{stroke:var(--surface-1);stroke-width:2}
.endlab{fill:var(--text-primary);font-size:12px;font-weight:600}
.grouphead{fill:var(--text-secondary);font-size:10.5px;font-weight:600;letter-spacing:0.08em}
.rowlab{fill:var(--text-primary);font-size:12px}
.barval{fill:var(--text-secondary);font-size:11.5px;font-variant-numeric:tabular-nums}
.endval{fill:var(--text-secondary);font-weight:400}
.cross{stroke:var(--axis);stroke-width:1}
.legend{display:flex;flex-wrap:wrap;gap:14px;margin:4px 0 12px;}
.legend span{display:inline-flex;align-items:center;gap:6px;font-size:12.5px;
             color:var(--text-secondary)}
.legend i{width:16px;height:2px;border-radius:1px;display:block}
.legend b{width:12px;height:12px;border-radius:3px;display:block}
code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:0.92em}
.panels{display:flex;gap:16px;flex-wrap:wrap}
.panel{flex:1 1 320px;margin:0}
.panel figcaption{font-size:13px;font-weight:600;margin:0 0 2px;}
table{border-collapse:collapse;width:100%;font-size:12.5px;
      font-variant-numeric:tabular-nums;margin-top:6px}
caption{text-align:left;color:var(--text-secondary);font-size:12px;padding-bottom:6px}
th,td{text-align:right;padding:5px 8px;border-bottom:1px solid var(--grid)}
th:first-child,td:first-child{text-align:left}
th{color:var(--text-secondary);font-weight:600}
.tv{display:none;margin-top:10px}
.tv.on{display:block}
button.toggle{background:none;border:1px solid var(--border);color:var(--text-secondary);
  border-radius:6px;padding:4px 10px;font-size:12px;cursor:pointer;font-family:inherit}
button.toggle:hover{color:var(--text-primary)}
.bar{display:flex;justify-content:space-between;align-items:center;gap:10px;
     padding-top:8px;border-top:1px solid var(--grid);margin-top:10px}
#tip{position:fixed;pointer-events:none;background:var(--surface-1);
  border:1px solid var(--border);border-radius:8px;padding:9px 11px;font-size:12px;
  box-shadow:0 4px 16px rgba(0,0,0,.14);display:none;z-index:9;min-width:150px}
#tip .tt{font-size:11.5px;color:var(--text-secondary);margin-bottom:6px}
#tip .rw{display:flex;align-items:center;gap:7px;line-height:1.75}
#tip .rw i{width:12px;height:2px;border-radius:1px;flex:none}
#tip .rw b{font-weight:600;color:var(--text-primary);
           font-variant-numeric:tabular-nums;min-width:52px;text-align:right}
#tip .rw span{color:var(--text-secondary)}
.foot{color:var(--text-secondary);font-size:12px;line-height:1.6;margin-top:26px}
"""

JS = """
const D = __DATA__;
const SER = [["p50","p50"],["p90","p90"],["p99","p99"],["p999","p99.9"],["p9999","p99.99"]];
const tip = document.getElementById('tip');
function css(v){return getComputedStyle(document.querySelector('.viz-root')).getPropertyValue(v);}
function show(e, i, mode){
  const d = D[i];
  tip.textContent = '';
  const t = document.createElement('div'); t.className='tt';
  t.textContent = d.ops.toLocaleString()+' ops/s  ·  '+d.flight+' in flight';
  tip.appendChild(t);
  const rows = mode==='lat'
    ? SER.map(([k,l])=>[k,l,d[k].toFixed(3)+' ms'])
    : [["s1","Throughput",d.ops.toLocaleString()+' ops/s'],
       ["s1","Cores busy",d.cores.toFixed(2)+' / 8'],
       ["s1","IPC",d.ipc.toFixed(2)],
       ["s1","Client CPU",d.cli.toFixed(1)+'%']];
  for(const [k,l,v] of rows){
    const r=document.createElement('div'); r.className='rw';
    const sw=document.createElement('i'); sw.style.background=css('--'+k);
    const nm=document.createElement('span'); nm.textContent=l;
    const b=document.createElement('b'); b.textContent=v;
    r.append(sw,nm,b); tip.appendChild(r);
  }
  tip.style.display='block';
  const w=tip.offsetWidth, h=tip.offsetHeight;
  let x=e.clientX+16, y=e.clientY-h/2;
  if(x+w>innerWidth-8) x=e.clientX-w-16;
  tip.style.left=Math.max(8,x)+'px';
  tip.style.top=Math.min(Math.max(8,y),innerHeight-h-8)+'px';
}
function hide(){ tip.style.display='none';
  const c=document.querySelector('.cross'); if(c) c.style.display='none'; }
document.querySelectorAll('.hit').forEach(el=>{
  const i=+el.dataset.i;
  const on=e=>{ show(e,i,'lat');
    const c=document.querySelector('.cross');
    const x=+el.getAttribute('x')+ +el.getAttribute('width')/2;
    c.setAttribute('x1',x); c.setAttribute('x2',x); c.style.display='';
  };
  el.addEventListener('pointermove',on);
  el.addEventListener('pointerenter',on);
  el.addEventListener('pointerleave',hide);
});
document.querySelectorAll('.hit2').forEach(el=>{
  const i=+el.dataset.i;
  const on=e=>show(e,i,'cap');
  el.addEventListener('pointermove',on);
  el.addEventListener('pointerenter',on);
  el.addEventListener('pointerleave',hide);
});
document.querySelectorAll('.hit3').forEach(el=>{
  const on=e=>{
    tip.textContent='';
    const t=document.createElement('div'); t.className='tt';
    t.textContent=el.dataset.k; tip.appendChild(t);
    for(const [k,l,v] of [["lo","6 in flight",el.dataset.lo],["hi","288 in flight",el.dataset.hi]]){
      const r=document.createElement('div'); r.className='rw';
      const sw=document.createElement('i'); sw.style.background=css('--'+k);
      const nm=document.createElement('span'); nm.textContent=l;
      const b=document.createElement('b'); b.textContent=(+v).toFixed(2)+'% of cycles';
      r.append(sw,nm,b); tip.appendChild(r);
    }
    tip.style.display='block';
    const w=tip.offsetWidth,h=tip.offsetHeight;
    let x=e.clientX+16,y=e.clientY-h/2;
    if(x+w>innerWidth-8) x=e.clientX-w-16;
    tip.style.left=Math.max(8,x)+'px';
    tip.style.top=Math.min(Math.max(8,y),innerHeight-h-8)+'px';
  };
  el.addEventListener('pointermove',on);
  el.addEventListener('pointerenter',on);
  el.addEventListener('pointerleave',hide);
});
document.querySelectorAll('.hit5').forEach(el=>{
  const on=e=>{
    tip.textContent='';
    const t=document.createElement('div'); t.className='tt';
    t.textContent=el.dataset.k; tip.appendChild(t);
    for(const [k,l,v] of [["lo","6 in flight",el.dataset.lo],["hi","288 in flight",el.dataset.hi]]){
      const r=document.createElement('div'); r.className='rw';
      const sw=document.createElement('i'); sw.style.background=css('--'+k);
      const nm=document.createElement('span'); nm.textContent=l;
      const b=document.createElement('b'); b.textContent=v;
      r.append(sw,nm,b); tip.appendChild(r);
    }
    tip.style.display='block';
    const w=tip.offsetWidth,h=tip.offsetHeight;
    let x=e.clientX+16,y=e.clientY-h/2;
    if(x+w>innerWidth-8) x=e.clientX-w-16;
    tip.style.left=Math.max(8,x)+'px';
    tip.style.top=Math.min(Math.max(8,y),innerHeight-h-8)+'px';
  };
  el.addEventListener('pointermove',on);
  el.addEventListener('pointerenter',on);
  el.addEventListener('pointerleave',hide);
});
document.querySelectorAll('button.toggle').forEach(b=>{
  b.addEventListener('click',()=>{
    const t=document.getElementById(b.dataset.target);
    const on=t.classList.toggle('on');
    b.textContent = on ? 'Hide table' : 'Show table';
  });
});
const tg=document.getElementById('themeBtn');
tg.addEventListener('click',()=>{
  const cur=document.documentElement.getAttribute('data-theme');
  const dark=matchMedia('(prefers-color-scheme: dark)').matches;
  const now = cur ? cur : (dark?'dark':'light');
  document.documentElement.setAttribute('data-theme', now==='dark'?'light':'dark');
});
"""

legend = "".join(
    f'<span><i style="background:var(--{k})"></i>{esc(l)}</span>' for k, _, l in SERIES)

doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>GridGain 8 on IBM Power11 — performance curve</title>
<meta name="claude:search" content="A performance report for a GridGain 8 in-memory database cluster
benchmarked on IBM Power11 hardware. The main chart plots five latency percentiles (p50 through p99.99)
against achieved throughput on a log scale, so a reader can bring their own latency budget and read off the
throughput it allows; further charts show where throughput saturates, how much CPU capacity remains unused, how stall cycles divide between synchronisation and memory, and how little of each pool and core is actually in use.
Hover any point for a full readout, or open the table view under each chart. Also known as a latency-throughput
curve, a saturation curve, or a database benchmark results page.">
<style>{CSS}</style>
</head>
<body>
<div class="viz-root"><div class="wrap">

<div style="display:flex;justify-content:space-between;align-items:flex-start;gap:16px">
<h1>GridGain 8 on IBM Power11 — performance curve</h1>
<button class="toggle" id="themeBtn" style="flex:none">Light / dark</button></div>
<p class="sub">Two cluster nodes, eight physical cores each (SMT&nbsp;8), 50/50 put/get of 1&nbsp;KB
values uniformly over a bounded two-million-key space. Durable configuration throughout:
memory-mapped WAL on DAX persistent memory, ParallelGC, striped pool sized to physical cores.</p>
<p class="sub"><strong>One deployment per point.</strong> Every rung was measured on a freshly
deployed cluster over the last twelve minutes of a fifteen-minute run, so each point sits at
identical cluster uptime and the far-tail percentiles are comparable to one another.</p>

<div class="card">
  <h2>Latency against achieved throughput</h2>
  <p class="note">Bring your own latency budget: find it on the vertical axis, read across to the
  percentile you must honour, then down to the throughput it allows.</p>
  <div class="legend">{legend}</div>
  {chart_latency()}
  <div class="bar"><span style="color:var(--text-secondary);font-size:12px">
    Every plotted value is in the table.</span>
    <button class="toggle" data-target="t1">Show table</button></div>
  <div class="tv" id="t1">{table_latency()}</div>
</div>

<div class="card">
  <h2>Throughput against offered load</h2>
  <p class="note">Where the cluster stops converting extra concurrency into extra work. Tripling
  the load above 92 operations in flight buys 20% more throughput.</p>
  {chart_throughput()}
  <div class="bar"><span style="color:var(--text-secondary);font-size:12px">
    Values shared with the capacity table below.</span>
    <button class="toggle" data-target="t2">Show table</button></div>
  <div class="tv" id="t2">{table_capacity()}</div>
</div>

<div class="card">
  <h2>Why there is capacity left</h2>
  <p class="note">Fewer than two of the eight physical cores per node are ever occupied, and
  instructions per cycle does not move across a sevenfold increase in throughput. The ceiling is not
  the hardware running out of capacity, it is work that never reaches the cores. Stall counters
  locate the cost of the work that does arrive: about a third of those cycles drain memory barriers
  and about a tenth wait on cache or memory, and neither share grows with load.</p>
  <div class="panels">
    {panel("Physical cores occupied, per node", 9, 8.0, "Cores (of 8)", lambda v: f"{v:g}", "1.83 of 8")}
    {panel("Instructions per cycle, per node", 10, 0.5, "IPC", lambda v: f"{v:.1f}", "flat at 0.35", nt=5)}
  </div>
  <div class="bar"><span style="color:var(--text-secondary);font-size:12px">
    Hover either panel for the full reading.</span>
    <button class="toggle" data-target="t3">Show table</button></div>
  <div class="tv" id="t3">{table_capacity()}</div>
</div>

<div class="card">
  <h2>Where the cores' time goes</h2>
  <p class="note">Stall cycles by cause, at the quiet end of the range and at the ceiling.
  Memory barriers are the largest single cost — <code>hwsync</code> alone outweighs the entire
  memory hierarchy. Synchronisation totals 33.9% of cycles at 6 operations in flight and 32.4% at
  288: a fixed cost per operation rather than contention, which would climb with concurrency. The
  memory share does grow, 7.0% to 10.8%, from a much smaller base.</p>
  <div class="legend">
    <span><b style="background:var(--lo)"></b>6 operations in flight</span>
    <span><b style="background:var(--hi)"></b>288 operations in flight</span>
  </div>
  {chart_stalls()}
  <div class="bar"><span style="color:var(--text-secondary);font-size:12px">
    Subtotals per family are in the table.</span>
    <button class="toggle" data-target="t4">Show table</button></div>
  <div class="tv" id="t4">{table_stalls()}</div>
</div>

<div class="card">
  <h2>Nothing is saturated</h2>
  <p class="note">What every candidate bottleneck was actually using at the ceiling, from 30 thread
  dumps per load level. The pool that executes cache operations does real work on 1.4 of its 8
  threads — most of its apparent activity is spinning on an empty queue. Not one thread observation
  in 12,965 was blocked on a lock, at either load. No pool, no lock and no core runs out, so the
  cluster is waiting on work in flight rather than queueing behind a resource.</p>
  <div class="legend">
    <span><b style="background:var(--lo)"></b>6 operations in flight</span>
    <span><b style="background:var(--hi)"></b>288 operations in flight</span>
  </div>
  {chart_threads()}
  <div class="bar"><span style="color:var(--text-secondary);font-size:12px">
    Hover a row for the underlying counts.</span>
    <button class="toggle" data-target="t5">Show table</button></div>
  <div class="tv" id="t5">{table_threads()}</div>
</div>

<p class="foot">Drift control: the 92-in-flight rung was measured twice inside its own deployment,
fifteen minutes apart — 180,538 then 180,109 ops/s, p99.9 2.891 then 2.983&nbsp;ms. Within one
deployment at this spacing the curve is stable; the far tail is known to climb over much longer
uptimes, which is a property of the platform rather than of the load.</p>

</div></div>
<div id="tip" role="status" aria-live="polite"></div>
<script>{JS.replace("__DATA__", json.dumps(DATA))}</script>
</body></html>
"""

with open(OUT, "w") as f:
    f.write(doc)
print("wrote", OUT, len(doc), "bytes")
