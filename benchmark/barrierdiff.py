#!/usr/bin/env python3
"""Differential barrier attribution.

perf stat says ~25% of cycles on this workload go to hwsync barriers. It cannot say WHICH CODE
issues them. This reads the perf-record captures written by bench.sh's LAB_PERFREC probe at two
write mixes and reports, per symbol, how its share of pm_cmpl_stall_hwsync samples MOVES from
read-heavy to write-heavy. Symbols that grow are on the write path.

The absolute share at one mix answers a different and much weaker question. A symbol can own 38%
of barriers at every mix and still be irrelevant to the write ceiling -- an idle spin does exactly
that. Only the difference separates "big" from "load-bearing".

Usage:  barrierdiff.py [capture-dir] [--read c48w10] [--write c48w100]
Default dir: $LAB_CAPTURE_DIR, else ~/.cache/gridgain-bench/hdr/barrier2-out
"""
import os, re, sys, glob
from collections import defaultdict

# ⚠️ Matches the FLAT report only (--no-call-graph). A tree line can also begin with a percentage
# ("|--2.33%--void java...") and would be counted as a second, bogus entry for the same symbol, so
# anchor on the "NN.NN%  [x] " shape that only a flat ranking row has.
ROW = re.compile(r'^\s+(\d+\.\d+)%\s+\[(.)\]\s+(.+?)\s{2,}(\S.*?)\s*$')
SELF_START = '### REPORT (self, by symbol)'
SELF_END = '### REPORT (callers'


def parse(path):
    """symbol -> percent, from the flat self-report section of one capture file."""
    out, inside = {}, False
    with open(path, errors='replace') as fh:
        for line in fh:
            if line.startswith(SELF_START):
                inside = True
                continue
            if line.startswith(SELF_END):
                break
            if not inside:
                continue
            m = ROW.match(line.rstrip('\n'))
            if m:
                pct, _kind, sym, dso = m.groups()
                # One symbol can appear twice with different dso (JIT recompile, tid split).
                out[short(sym, dso)] = out.get(short(sym, dso), 0.0) + float(pct)
    if not inside:
        raise SystemExit(f"{path}: no '{SELF_START}' section -- probe did not complete")
    return out


def short(sym, dso):
    """Readable symbol: drop the Java return type and the package prefix, keep Class.method."""
    if dso.startswith('[kernel'):
        return f'[kernel] {sym}'
    s = sym
    # A JIT symbol is "<return-type> <fqcn>.<method>(args)". The return type is the first token
    # only when a space precedes the fqcn; constructors and some frames have none.
    if ' ' in s and '(' in s and s.index(' ') < s.index('('):
        s = s.split(' ', 1)[1]
    s = s.split('(')[0]
    parts = s.split('.')
    return '.'.join(parts[-2:]) if len(parts) > 2 else s


def mean(vals):
    return sum(vals) / len(vals) if vals else 0.0


def collect(d, tag):
    """Average a rung's symbol shares across the server hosts."""
    files = sorted(glob.glob(os.path.join(d, f'perfrec-*-{tag}-run*-*.txt')))
    if not files:
        raise SystemExit(f'no captures for rung {tag} in {d}')
    per_host = [parse(f) for f in files]
    syms = set().union(*per_host)
    return {s: mean([h.get(s, 0.0) for h in per_host]) for s in syms}, files


def main():
    argv = sys.argv[1:]
    d = os.path.expanduser(os.environ.get('LAB_CAPTURE_DIR')
                           or '~/.cache/gridgain-bench/hdr/barrier2-out')
    read_tag, write_tag = 'c48w10', 'c48w100'
    rest = []
    i = 0
    while i < len(argv):
        if argv[i] == '--read':
            read_tag = argv[i + 1]; i += 2
        elif argv[i] == '--write':
            write_tag = argv[i + 1]; i += 2
        else:
            rest.append(argv[i]); i += 1
    if rest:
        d = os.path.expanduser(rest[0])

    print(f'captures: {d}')
    r, rf = collect(d, read_tag)
    w, wf = collect(d, write_tag)
    print(f'  read  {read_tag:9s} {len(rf)} hosts, {len(r)} symbols, {sum(r.values()):5.1f}% attributed')
    print(f'  write {write_tag:9s} {len(wf)} hosts, {len(w)} symbols, {sum(w.values()):5.1f}% attributed')

    rows = []
    for s in set(r) | set(w):
        a, b = r.get(s, 0.0), w.get(s, 0.0)
        rows.append((b - a, a, b, s))
    rows.sort(reverse=True)

    def table(title, sel):
        print(f'\n{title}')
        print(f'  {"delta":>7}  {"read":>6}  {"write":>6}   symbol')
        for dlt, a, b, s in sel:
            print(f'  {dlt:+7.2f}  {a:6.2f}  {b:6.2f}   {s}')

    table(f'GROWS with writes  (share of {read_tag} -> {write_tag} hwsync samples, pp)',
          [x for x in rows if x[0] > 0.15][:20])
    table('SHRINKS with writes', [x for x in rows if x[0] < -0.15][-15:][::-1])

    gain = sum(x[0] for x in rows if x[0] > 0)
    print(f'\n  total share moving INTO growing symbols: {gain:+.1f} pp')

    # Grouped, because the per-symbol table invites hand-summing and hand-summing is where a
    # judgement call gets quietly baked into a number. The grouping itself IS a judgement call --
    # it is stated here so it can be argued with, instead of living in a report's prose.
    #
    # ⚠️ "spin" is separated for a reason. StripeConcurrentQueue.take is the single largest
    # consumer of barriers at EVERY mix, and it is an idle stripe thread polling an empty queue.
    # Counting it as write-path work would make the biggest number in the profile the answer, and
    # it is not an answer -- it barely moves with load.
    GROUPS = [
        ('WAL metrics (instrumentation only)', r'DataStorageMetricsImpl\.'),
        ('WAL write path',  r'SegmentedRingByteBuffer|FileWriteHandleImpl|FileWriteAheadLogManager|isWalDeltaRecordNeeded'),
        ('free-list / page locks', r'PagesList\.|AbstractFreeList\.|PageMemoryImpl\.|OffheapReadWriteLock\.'),
        ('cache update path', r'GridDhtAtomicCache\.|GridCacheMapEntry\.|CacheDataStoreImpl\.'),
        ('stripe spin (NOT work)', r'StripeConcurrentQueue\.take|Stripe\.body'),
    ]
    print('\nGrouped')
    print(f'  {"delta":>7}  {"read":>6}  {"write":>6}   group')
    claimed = set()
    for name, pat in GROUPS:
        rx = re.compile(pat)
        hit = [x for x in rows if rx.search(x[3])]
        claimed.update(x[3] for x in hit)
        print(f'  {sum(x[0] for x in hit):+7.2f}  {sum(x[1] for x in hit):6.2f}  '
              f'{sum(x[2] for x in hit):6.2f}   {name} ({len(hit)} symbols)')
    other = [x for x in rows if x[3] not in claimed]
    print(f'  {sum(x[0] for x in other):+7.2f}  {sum(x[1] for x in other):6.2f}  '
          f'{sum(x[2] for x in other):6.2f}   everything else ({len(other)} symbols)')


if __name__ == '__main__':
    main()
