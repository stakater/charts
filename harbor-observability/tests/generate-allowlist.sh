#!/usr/bin/env bash
# Regenerate the ground truth from tests/fixtures/*-metrics.txt:
#   metrics-allowlist.captured.txt — metric NAMES
#   label-values.captured.txt      — (metric, label, value) TRIPLES
# The fixtures are the ground truth (see fixtures/README.md); both files are derived,
# never hand-edited. validate.sh fails if they drift apart from the fixtures.
set -euo pipefail
T="$(cd "$(dirname "$0")" && pwd)"
cd "$T"
python3 - <<'PY'
import re, glob

FIX = sorted(glob.glob('fixtures/*-metrics.txt'))
SAMPLE = re.compile(r'([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s')
ONE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')
TYPE = re.compile(r'^# TYPE ([a-zA-Z_:][a-zA-Z0-9_:]*) (\w+)')

names, triples, types = set(), set(), {}
for f in FIX:
    for line in open(f):
        m = TYPE.match(line)
        if m:
            types[m.group(1)] = m.group(2)
        if line.startswith('#') or not line.strip():
            continue
        m = SAMPLE.match(line)
        if not m:
            continue
        name, body = m.group(1), m.group(2) or ''
        names.add(name)
        for lm in ONE.finditer(body):
            triples.add((name, lm.group(1), lm.group(2)))

# A histogram/summary exposes <name>_bucket/_sum/_count; a rule names the family by its
# base name, so record both, and carry the base name's labels too.
extra_names, extra_triples = set(), set()
for n in names:
    for suf in ('_bucket', '_sum', '_count'):
        if n.endswith(suf):
            extra_names.add(n[:-len(suf)])
for (n, l, v) in triples:
    for suf in ('_bucket', '_sum', '_count'):
        if n.endswith(suf):
            extra_triples.add((n[:-len(suf)], l, v))
names |= extra_names
triples |= extra_triples

hdr = ("# Captured from a live Harbor v2.16.0 — see fixtures/README.md.\n"
       "# Regenerate with ./tests/generate-allowlist.sh; do not edit by hand.\n")
with open('metrics-allowlist.captured.txt', 'w') as fh:
    fh.write(hdr + "\n".join(sorted(names)) + "\n")
with open('metric-types.captured.txt', 'w') as fh:
    fh.write(hdr + "# Format: <metric> <gauge|counter|histogram|summary|untyped>\n")
    fh.write("\n".join(f"{n} {t}" for n, t in sorted(types.items())) + "\n")
with open('label-values.captured.txt', 'w') as fh:
    fh.write(hdr + "# Format: <metric> <label>=<value>\n")
    fh.write("\n".join(f"{n} {l}={v}" for n, l, v in sorted(triples)) + "\n")
print(f"{len(names)} metric names, {len(triples)} (metric,label,value) triples, "
      f"{len(types)} metric types from {len(FIX)} fixtures")
PY
