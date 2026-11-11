#!/usr/bin/env python3
"""Enable or disable named top-level elements in the demo config, in place.

The toolkit SKIPS disabled elements, including for teardown — so a cluster that was disabled while
still deployed becomes invisible to `teardownCluster` and sits there running. (pilot-c4 ran for
2.5 days on vm01 that way.) Re-enable it, tear it down, then disable it again.

⚠️ Edits the config IN PLACE. It is gitignored and may hold secrets, so take your own backup.

Usage:  set-element.py <config.yaml> on:<name> [on:<name> ...] off:<name> [...]
"""
import io, re, sys


def set_flag(text, name, disabled):
    pat = re.compile(r'(^  ' + re.escape(name) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|\Z)', re.S | re.M)
    m = pat.search(text)
    if not m:
        raise SystemExit(f"no entry named '{name}' in the config")
    body = m.group(2)
    want = "true" if disabled else "false"
    if re.search(r'^(\s+)disabled:\s*\S+', body, re.M):
        body = re.sub(r'^(\s+)disabled:\s*\S+',
                      lambda s: f"{s.group(1)}disabled: {want}", body, count=1, flags=re.M)
    else:
        indent = re.match(r'^(\s+)', body).group(1)
        body = f"{indent}disabled: {want}\n" + body
    return text[:m.start(2)] + body + text[m.end(2):]


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    path, specs = sys.argv[1], sys.argv[2:]
    s = io.open(path, encoding="utf-8").read()
    done = []
    for spec in specs:
        if ":" not in spec or spec.split(":", 1)[0] not in ("on", "off"):
            sys.exit(f"bad spec '{spec}' — use on:<name> or off:<name>")
        state, name = spec.split(":", 1)
        s = set_flag(s, name, disabled=(state == "off"))
        done.append(f"{name}={'enabled' if state == 'on' else 'disabled'}")
    # Build the whole string first, then write: a failed write after truncation loses the file,
    # which is how this config was destroyed once mid-edit.
    io.open(path, "w", encoding="utf-8").write(s)
    print("  " + ", ".join(done))


main()
