#!/usr/bin/env python3
"""Split the curve page into one standalone HTML per chart, for 2x PNG export."""
import re, os
_B = os.path.dirname(os.path.abspath(__file__))

SRC = os.path.join(_B, "curve-out", "performance-curve.html")
OUTDIR = os.path.join(_B, "curve-out", "figures")
os.makedirs(OUTDIR, exist_ok=True)

h = open(SRC).read()
css = h.split("<style>")[1].split("</style>")[0]

# cards are top-level <div class="card"> ... </div> blocks; split on the opening tag
parts = h.split('<div class="card">')[1:]
names = ["fig1-latency-vs-throughput", "fig2-throughput-vs-load", "fig3-capacity", "fig4-stall-causes", "fig5-nothing-saturated"]

for name, p in zip(names, parts):
    # take up to the matching close: the card ends right before the next card or the foot para
    body = p.split('</div>\n\n<div class="card">')[0]
    body = body.split('<p class="foot">')[0]
    # drop the table-toggle bar and the hidden table -- a static figure has no toggle
    body = re.sub(r'<div class="bar">.*?</div>\s*<div class="tv".*?</table></div>', '',
                  body, flags=re.S)
    body = body.rstrip().rstrip('</div>').rstrip()
    out = f"""<!DOCTYPE html><html><head><meta charset="utf-8">
<style>{css}
body{{background:#fff}} .viz-root{{background:#fff;padding:0}}
.wrap{{max-width:880px;margin:0}} .card{{margin:0;border:none;padding:18px 20px 8px}}
</style></head><body><div class="viz-root"><div class="wrap">
<div class="card">{body}</div></div></div></body></html>"""
    with open(f"{OUTDIR}/{name}.html", "w") as f:
        f.write(out)
    print("wrote", name)
