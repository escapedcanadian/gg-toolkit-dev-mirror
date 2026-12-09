#!/usr/bin/env bash
# Render a report markdown file to PDF.
#
# Why this exists: power-lab-report.pdf was produced in September by a route nobody recorded, and
# it is not in git. When the next report needed a PDF the only visible option was Markdown Preview
# Enhanced's "Export -> PDF (prince)", which fails with "princexml needs to be installed" --
# PrinceXML being a commercial binary, not an extension.
#
# ⚠️ Do NOT install PrinceXML to fix that error. Its free licence is non-commercial only and stamps
# a logo in the upper-right of page 1 that you are contractually forbidden to remove; a commercial
# site licence starts around USD 2000/year. A report sent to a vendor's engineers is commercial use
# by their own FAQ ("you will need a Commercial Site License if you generate documents that you
# send to customers"). Chrome is already on this machine and leaves no mark.
#
# Usage:  ./md2pdf.sh <file.md> [out.pdf]
set -euo pipefail

SRC="${1:?usage: md2pdf.sh <file.md> [out.pdf]}"
[ -f "$SRC" ] || { echo "no such file: $SRC" >&2; exit 1; }
OUT="${2:-${SRC%.md}.pdf}"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
[ -x "$CHROME" ] || { echo "Chrome not found at $CHROME" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
HTML="$TMP/report.html"

# marked renders GitHub-flavoured markdown, so the pipe tables in these reports survive. --gfm is
# the default but is stated because a table rendering as literal pipes is the failure mode here.
BODY=$(npx --yes marked@12 --gfm < "$SRC")

cat > "$HTML" <<HTMLDOC
<!DOCTYPE html><html><head><meta charset="utf-8"><style>
  @page { size: letter; margin: 18mm 16mm; }
  body { font: 10.5pt/1.5 -apple-system, "Helvetica Neue", Arial, sans-serif;
         color: #1a1a1a; max-width: 100%; }
  h1 { font-size: 20pt; margin: 0 0 .3em; border-bottom: 2px solid #333; padding-bottom: .2em; }
  h2 { font-size: 14pt; margin: 1.6em 0 .5em; border-bottom: 1px solid #ccc; padding-bottom: .15em;
       /* a heading alone at the foot of a page reads as a missing section */
       break-after: avoid; page-break-after: avoid; }
  h3 { font-size: 11.5pt; margin: 1.2em 0 .4em; break-after: avoid; page-break-after: avoid; }
  table { border-collapse: collapse; width: 100%; margin: .8em 0; font-size: 9.5pt;
          break-inside: avoid; page-break-inside: avoid; }
  th, td { border: 1px solid #ccc; padding: 4px 7px; text-align: left; vertical-align: top; }
  th { background: #f0f0f0; font-weight: 600; }
  tr:nth-child(even) td { background: #fafafa; }
  code { font: 9pt/1.4 "SF Mono", Menlo, monospace; background: #f4f4f4;
         padding: 1px 4px; border-radius: 3px; }
  pre { background: #f6f6f6; border: 1px solid #e0e0e0; border-left: 3px solid #999;
        padding: 9px 11px; border-radius: 3px; overflow-x: auto;
        break-inside: avoid; page-break-inside: avoid; }
  pre code { background: none; padding: 0; font-size: 8.5pt; }
  blockquote { border-left: 3px solid #ccc; margin-left: 0; padding-left: 12px; color: #555; }
  hr { border: none; border-top: 1px solid #ddd; margin: 1.6em 0; }
  a { color: #1a1a1a; text-decoration: none; }
</style></head><body>
$BODY
</body></html>
HTMLDOC

# --no-pdf-header-footer drops Chrome's own date/URL furniture, which otherwise prints the local
# filesystem path of the source across the foot of every page of an outgoing report.
"$CHROME" --headless --disable-gpu --no-pdf-header-footer \
          --print-to-pdf="$OUT" "file://$HTML" 2>/dev/null

[ -s "$OUT" ] || { echo "Chrome produced no output" >&2; exit 1; }
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
