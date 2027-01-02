#!/usr/bin/env bash
#
# validate.sh — full offline validation for harbor-observability.
# Run from anywhere:  ./tests/validate.sh
#
# Layers (each fails the script):
#   1.  helm lint + template (defaults AND everything enabled)
#   2.  STALENESS: captured allowlist + label-value triples match tests/fixtures/
#   3.  STALENESS: the fixtures' harbor_version matches Chart.yaml appVersion
#   4.  promtool check rules   — the PromQL parses
#   5.  promtool test rules    — every alert fires when it should, stays quiet
#                               before its `for`, and (for the pull/health/probe
#                               alerts) resolves when the condition clears
#   6.  metric reality         — every metric name AND LABEL VALUE is captured or cited
#   7.  alert hygiene          — for/min-volume/no-4xx/namespace-joins/no-rate-on-gauges
#   8.  dashboard JSON         — valid, unique panel ids, every panel/annotation/
#                               variable query parses, datasource bound
#   9.  grafana instanceSelector override REPLACES the default
#   10. kubeconform -strict    — every rendered object validates against a vendored schema
#
# Why layers 2, 3, 6 and 7 exist, in one sentence: a Prometheus alert that
# selects a label value Harbor no longer emits renders, lints, parses, passes
# promtool, and passes a unit test written beside it — while matching no
# production series, forever, with nothing reporting a fault.
#
# promtool/kubeconform run from a local binary if present, else via Docker.
set -euo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"
T="${CHART}/tests"
RENDER_DIR="${T}/.rendered"
PROM_IMAGE="prom/prometheus:latest"
KCONF_IMAGE="ghcr.io/yannh/kubeconform:latest"
red()   { printf "\033[31m%s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
step()  { printf "\n\033[1m== %s ==\033[0m\n" "$*"; }

# Everything this chart can ship, on. As stories are approved and built, their
# toggles go here — the "everything enabled" render is what layers 4-10 check.
ALL_FLAGS=(
  --set prometheus.monitors.serviceMonitor.enabled=true
  --set grafana.dashboard.enabled=true
  # The outside-in probe (story 6.1) and its two alerts need a target.
  --set prometheus.monitors.probe.enabled=true
  --set prometheus.monitors.probe.target=https://registry.example.com/v2/
  # The two kube-state-metrics alerts (story 2.3), off in the defaults because
  # KSM is not on every cluster. They still must render, validate and be tested.
  --set prometheus.rules.harbor.registryMemoryHigh.enabled=true
  --set prometheus.rules.harbor.degradedRedundancy.enabled=true
  # jobNoSuccess is inert until the operator names the job types it expects to
  # run (see values.yaml); declare one so the rule is still rendered, checked
  # and unit-tested rather than going unvalidated.
  --set prometheus.rules.harbor.jobNoSuccess.enabled=true
  --set prometheus.rules.harbor.jobNoSuccess.types=REPLICATION
)

run_promtool() {
  if command -v promtool >/dev/null 2>&1; then promtool "$@"
  else docker run --rm -v "${CHART}:/work" -w /work --entrypoint promtool "$PROM_IMAGE" "$@"; fi
}
run_kubeconform() {
  if command -v kubeconform >/dev/null 2>&1; then kubeconform "$@"
  else docker run --rm -v "${CHART}:/work" -w /work "$KCONF_IMAGE" "$@"; fi
}

mkdir -p "$RENDER_DIR"
trap 'rm -rf "$RENDER_DIR"' EXIT

DASH="${CHART}/files/harbor_grafana_dashboard.json"

step "1. helm lint"
helm lint "$CHART"

step "1. helm template (defaults)"
helm template harbor-obs "$CHART" >/dev/null && green "renders"

step "1. helm template (everything enabled)"
helm template harbor-obs "$CHART" "${ALL_FLAGS[@]}" > "${RENDER_DIR}/all.yaml" && green "renders"

# ---------------------------------------------------------------------------
# STALENESS GUARDS. These are the layers that stop the chart rotting silently.
# ---------------------------------------------------------------------------

step "2. STALENESS: captured allowlist + label-value triples are in sync with tests/fixtures/"
# The fixtures are ground truth; both allowlists are DERIVED. If someone edits
# an allowlist by hand to make a rule pass, this catches it.
cp "${T}/metrics-allowlist.captured.txt" "${RENDER_DIR}/names.before"
cp "${T}/label-values.captured.txt"      "${RENDER_DIR}/triples.before"
cp "${T}/metric-types.captured.txt"      "${RENDER_DIR}/types.before"
"${T}/generate-allowlist.sh" >/dev/null
ok=1
diff -q "${RENDER_DIR}/names.before"   "${T}/metrics-allowlist.captured.txt" >/dev/null || ok=0
diff -q "${RENDER_DIR}/triples.before" "${T}/label-values.captured.txt"      >/dev/null || ok=0
diff -q "${RENDER_DIR}/types.before"   "${T}/metric-types.captured.txt"      >/dev/null || ok=0
if [ "$ok" = 0 ]; then
  red "metrics-allowlist.captured.txt / label-values.captured.txt are OUT OF SYNC with tests/fixtures/."
  red "They are generated, not hand-written. Run ./tests/generate-allowlist.sh and commit the result."
  diff "${RENDER_DIR}/names.before"   "${T}/metrics-allowlist.captured.txt" || true
  diff "${RENDER_DIR}/triples.before" "${T}/label-values.captured.txt"      || true
  exit 1
fi
green "allowlist and $(grep -cvE '^#|^$' "${T}/label-values.captured.txt") label-value triples match the fixtures"

step "3. STALENESS: the captured Harbor version matches Chart.yaml appVersion"
# Every selector in this chart is pinned to one Harbor release. A bump to
# appVersion without a recapture silently invalidates all of them, so make the
# bump fail here until someone re-runs the capture.
python3 - "$CHART" <<'PY'
import re, sys, glob, pathlib
chart = pathlib.Path(sys.argv[1])
app = re.search(r'^appVersion:\s*"?([^"\s]+)"?', (chart / "Chart.yaml").read_text(), re.M)
if not app:
    print("  Chart.yaml has no appVersion"); sys.exit(1)
app = app.group(1)

captured = set()
for f in glob.glob(str(chart / "tests/fixtures/*-metrics.txt")):
    for line in open(f):
        m = re.match(r'harbor_system_info\{[^}]*harbor_version="([^"]+)"', line)
        if m:
            captured.add(m.group(1))
if not captured:
    print("  no harbor_version found in tests/fixtures/ — the capture cannot be version-checked")
    sys.exit(1)
# The capture reports e.g. v2.16.0-e69b1bfa for appVersion 2.16.0.
bad = [v for v in captured if not v.lstrip("v").startswith(app)]
if bad:
    print(f"  VERSION DRIFT: Chart.yaml appVersion is {app}, but the fixtures were captured "
          f"from {', '.join(sorted(captured))}.")
    print("  Every metric name, label and LABEL VALUE in this chart was verified against the")
    print("  captured version only. Re-capture (tests/fixtures/README.md) before bumping appVersion.")
    sys.exit(1)
print(f"  appVersion {app} matches the captured {', '.join(sorted(captured))}")
PY
green "the fixtures describe the Harbor this chart claims to support"

# ---------------------------------------------------------------------------
# RULES
# ---------------------------------------------------------------------------

step "4/5. merge rendered PrometheusRules for promtool"
python3 - "${RENDER_DIR}/all.yaml" "${RENDER_DIR}/rules.yaml" <<'PY'
import sys, yaml
groups = {}
for d in yaml.safe_load_all(open(sys.argv[1])):
    if not d or d.get("kind") != "PrometheusRule":
        continue
    for g in d["spec"]["groups"]:
        groups.setdefault(g["name"], []).extend(g["rules"])
out = {"groups": [{"name": n, "rules": r} for n, r in groups.items()]}
yaml.safe_dump(out, open(sys.argv[2], "w"), sort_keys=False)
print(f"  merged {len(out['groups'])} group(s), {sum(len(r) for r in groups.values())} rule(s)")
PY

if command -v promtool >/dev/null 2>&1; then P="${CHART}"; else P="/work"; fi
N_RULES=$(python3 -c "import yaml,sys; d=yaml.safe_load(open('${RENDER_DIR}/rules.yaml')); print(sum(len(g['rules']) for g in (d or {}).get('groups') or []))")

if [ "$N_RULES" -gt 0 ]; then
  step "4. promtool check rules"
  run_promtool check rules "${P}/tests/.rendered/rules.yaml"

  step "5. promtool test rules (fires when it should, quiet before `for`)"
  run_promtool test rules "${P}/tests/unit/rules.test.yaml"

  # Every shipped alert must appear in the unit tests. Without this, adding a
  # rule without a test is invisible — the suite still passes.
  step "5b. every alert has a unit test"
  python3 - "${RENDER_DIR}/rules.yaml" "${T}/unit/rules.test.yaml" <<'PY'
import sys, yaml
rules = yaml.safe_load(open(sys.argv[1])) or {}
alerts = {r["alert"] for g in rules.get("groups") or [] for r in g["rules"] if "alert" in r}
tests = yaml.safe_load(open(sys.argv[2])) or {}
tested = set()
for t in tests.get("tests") or []:
    for a in t.get("alert_rule_test") or []:
        for exp in a.get("exp_alerts") or []:
            n = (exp.get("exp_labels") or {}).get("alertname")
            if n:
                tested.add(n)
    for a in t.get("alert_rule_test") or []:
        if a.get("alertname"):
            tested.add(a["alertname"])
missing = sorted(alerts - tested)
if missing:
    print("  ALERTS WITH NO UNIT TEST:")
    for m in missing:
        print(f"    - {m}")
    print("  Write the test first (red -> green), then the rule.")
    sys.exit(1)
print(f"  {len(alerts)} alert(s), all covered by tests/unit/rules.test.yaml")
PY
  green "rule logic verified"
else
  printf "\033[33m  no PrometheusRules rendered yet — layers 4, 5 and 7 have nothing to check.\033[0m\n"
  printf "\033[33m  This is expected while docs/roadmap.md stories are still Draft.\033[0m\n"
fi

step "6. metric reality — every metric name AND label value is captured or cited"
# No dashboard yet: hand the gate an empty model rather than a missing file, so
# the rules are still checked.
DASH_ARG="$DASH"
if [ ! -f "$DASH" ]; then
  DASH_ARG="${RENDER_DIR}/empty-dashboard.json"
  echo '{"panels":[]}' > "$DASH_ARG"
fi
python3 "${T}/check_metrics.py" \
  --rules "${RENDER_DIR}/all.yaml" \
  --dashboard "$DASH_ARG" \
  --allowlist "${T}/metrics-allowlist.captured.txt" \
  --documented "${T}/metrics-allowlist.documented.txt" \
  --label-values "${T}/label-values.captured.txt" \
  --label-values-documented "${T}/label-values.documented.txt"

step "6b. the metric gate itself still catches a wrong label value"
"${T}/check_metrics_selftest.sh" >/dev/null && green "gate self-check passed (15 cases)"

if [ "$N_RULES" -gt 0 ]; then
step "7. alert hygiene — the cross-cutting rules from docs/roadmap.md"
python3 - "${RENDER_DIR}/rules.yaml" "${T}/metric-types.captured.txt" <<'PY'
import re, sys, yaml
rules = yaml.safe_load(open(sys.argv[1])) or {}
fail = []
# Which metrics are gauges comes from the FIXTURES' own `# TYPE` lines, not from
# a hand-written list. The previous version named three gauges, so rate() on any
# of the other 53 the fixtures declare — harbor_up, harbor_task_queue_size,
# harbor_project_quota_usage_byte — sailed straight through, with the evidence
# sitting two directories away.
GAUGES = {line.split()[0] for line in open(sys.argv[2])
          if not line.startswith("#") and line.strip()
          and line.split()[1] == "gauge"}
if not GAUGES:
    print("  no gauge types loaded — this guard would pass vacuously")
    sys.exit(1)
n = 0
for g in rules.get("groups") or []:
    for r in g["rules"]:
        name = r.get("alert") or r.get("record")
        expr = str(r.get("expr", ""))
        if "alert" in r:
            n += 1
            if not r.get("for"):
                fail.append(f"{name}: no `for` — every alert must state one")
            sev = (r.get("labels") or {}).get("severity")
            if sev not in ("critical", "warning", "info"):
                fail.append(f"{name}: severity is {sev!r}, want critical/warning/info")
            if not (r.get("annotations") or {}).get("summary"):
                fail.append(f"{name}: no summary annotation")
        # 4xx must never sit in an error-rate selector: a 401 is the first leg
        # of every authenticated pull, and normal push HEAD checks return 404.
        if re.search(r'code=~"[^"]*4\.\.', expr):
            fail.append(f"{name}: selects 4xx in `{expr[:70]}` — 4xx is normal registry "
                        f"traffic (401 token challenge, 404 push existence checks)")
        # A ratio OF COUNTER RATES needs a floor, or a registry serving two
        # requests at 03:00 with one 500 reads 50% and pages. A ratio of
        # GAUGES (quota used over quota, memory over limit) needs no floor —
        # demanding one there would be noise, so the check is scoped to rates.
        if "alert" in r and "/" in expr and re.search(r'\b(rate|increase)\s*\(', expr) \
           and not re.search(r'\band\s+.*\b(rate|increase)\s*\(', expr, re.S):
            fail.append(f"{name}: ratio of counter rates with no minimum-volume guard — "
                        f"add `and sum(rate(...)) > <min>`, or a quiet registry reads "
                        f"100% off a single error")
        for gauge in GAUGES:
            if re.search(rf'\b(?:rate|irate|increase)\s*\(\s*{re.escape(gauge)}\b', expr):
                fail.append(f"{name}: rate()/increase() on {gauge}, which the fixtures "
                            f"declare a GAUGE — use delta(), changes() or the raw value")
        # A join without namespace breaks when two Harbors are visible.
        for m in re.finditer(r'\bon\s*\(([^)]*)\)', expr):
            if "namespace" not in m.group(1):
                fail.append(f"{name}: on({m.group(1)}) omits `namespace` — the join breaks "
                            f"with two Harbor releases in one Prometheus")
if fail:
    print("  ALERT HYGIENE FAILURES:")
    for f in fail:
        print(f"    - {f}")
    sys.exit(1)
print(f"  {n} alert(s) pass: for, severity, summary, no 4xx, volume-gated ratios, "
      f"no rate() on gauges, namespace in joins")
PY
green "alert hygiene"
fi

# ---------------------------------------------------------------------------
# DASHBOARD
# ---------------------------------------------------------------------------

if [ -f "$DASH" ]; then
  step "8. dashboard JSON"
  jq -e . "$DASH" >/dev/null
  DUP=$(jq '[.. | objects | select(has("gridPos")) | .id] | (length) as $n | (unique|length) as $u | $n-$u' "$DASH")
  [ "$DUP" = "0" ] && green "valid JSON, panel ids unique" || { red "duplicate panel ids"; exit 1; }

  step "8b. every panel, annotation and variable query parses as PromQL"
  python3 - "$DASH" "${RENDER_DIR}/dash-exprs.yaml" <<'PY'
import json, sys
exprs = []
def walk(panels):
    for p in panels or []:
        for t in p.get("targets", []) or []:
            if t.get("expr"):
                exprs.append(t["expr"])
        walk(p.get("panels"))
model = json.load(open(sys.argv[1]))
walk(model.get("panels", []))
# Annotations and template-variable queries are PromQL too, and nothing used to
# check them — which is exactly where the one broken query lived: a
# `changes(harbor_system_info[1h])` version annotation that can never fire,
# because an info metric's value is always 1 and the version is in a label.
for a in (model.get("annotations", {}) or {}).get("list", []) or []:
    if a.get("expr"):
        exprs.append(a["expr"])
for v in (model.get("templating", {}) or {}).get("list", []) or []:
    q = v.get("query")
    if isinstance(q, str) and q.startswith("label_values("):
        # label_values(<promql>, <label>) — check the inner selector.
        inner = q[len("label_values("):q.rfind(",")]
        if inner.strip():
            exprs.append(inner)
rules = "\n".join(f"    - record: dash_{i}\n      expr: |\n        {e}" for i, e in enumerate(exprs))
open(sys.argv[2], "w").write("groups:\n  - name: dashboard.exprs\n    rules:\n" + rules + "\n")
print(f"  extracted {len(exprs)} panel queries")
PY
  run_promtool check rules "${P}/tests/.rendered/dash-exprs.yaml" >/dev/null && green "all panel queries parse"

  step "8c. every querying panel binds to a declared datasource"
  # grafana-operator resolves a binding by a blind string replace of
  # "${inputName}" -> spec.datasources[].datasourceName. An UNBOUND panel
  # silently falls back to whatever Grafana picks first, which on a cluster
  # with two Prometheus datasources is a coin flip.
  python3 - "${RENDER_DIR}/all.yaml" <<'PY'
import sys, yaml, json, re
dash = None
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "GrafanaDashboard":
        dash = d
if dash is None:
    print("  no GrafanaDashboard in the render"); sys.exit(1)
declared = {i["inputName"]: i.get("datasourceName", "") for i in dash["spec"].get("datasources", [])}
model = json.loads(dash["spec"]["json"])
dsvars = {v["name"] for v in model.get("templating", {}).get("list", []) if v.get("type") == "datasource"}
refs, unbound = set(), []
def walk(panels, path="panels"):
    for i, p in enumerate(panels or []):
        where = f"{path}[{i}] id={p.get('id')} title={p.get('title')!r}"
        ds, queries = p.get("datasource"), bool(p.get("targets"))
        if isinstance(ds, (str, dict)):
            refs.update(re.findall(r"\$\{([^}]+)\}", json.dumps(ds)))
        elif queries:
            unbound.append(where)
        walk(p.get("panels"), where)
walk(model.get("panels", []))
fail = []
for name in sorted(refs):
    if name not in declared and name not in dsvars:
        fail.append(f'panels reference ${{{name}}}, which is neither a spec.datasources inputName '
                    f'nor a datasource template variable')
for name, value in declared.items():
    if not value:
        fail.append(f'spec.datasources input "{name}" has an empty datasourceName')
    if name not in refs:
        fail.append(f'spec.datasources declares "{name}" but no panel uses ${{{name}}} — '
                    f'the mapping is dead code and panels bind elsewhere')
for where in unbound:
    fail.append(f"panel with targets has no datasource, so Grafana picks one: {where}")
if fail:
    for f in fail:
        print("  " + f)
    sys.exit(1)
print(f"  {len(refs)} datasource input(s) bound")
PY
  green "dashboard datasource binding"

  step "9. grafana instanceSelector override REPLACES the default"
  # instanceSelector.matchLabels is an AND: one extra key and the CR matches
  # nothing, the dashboard is never imported, and Grafana reports no error
  # because no Grafana ever saw the CR. It is a MAP, so a non-empty default
  # deep-merges with a per-cluster override rather than being replaced.
  python3 - <<'PY_SEL' "$(helm template harbor-obs "$CHART" "${ALL_FLAGS[@]}" --set grafana.instanceSelector.matchLabels.dashboards=harbor)" "$(helm template harbor-obs "$CHART" "${ALL_FLAGS[@]}")"
import sys, yaml
def selectors(rendered):
    return {(d["kind"], d["metadata"]["name"]): d["spec"].get("instanceSelector")
            for d in yaml.safe_load_all(rendered)
            if d and str(d.get("kind", "")).startswith("Grafana")}
overridden, default = selectors(sys.argv[1]), selectors(sys.argv[2])
fail = []
if not overridden:
    fail.append("no Grafana CRs in the render — this guard would pass vacuously")
for key, sel in sorted(overridden.items()):
    want = {"matchLabels": {"dashboards": "harbor"}}
    if sel != want:
        fail.append(f"{key[0]}/{key[1]}: override did not replace the default — got {sel}, want {want}")
for key, sel in sorted(default.items()):
    want = {"matchLabels": {"app": "grafana"}}
    if sel != want:
        fail.append(f"{key[0]}/{key[1]}: unset selector must resolve to {want}, got {sel}")
if fail:
    for f in fail:
        print("  " + f)
    sys.exit(1)
print(f"  {len(overridden)} Grafana CR(s): override replaces cleanly, unset resolves to the default")
PY_SEL
  green "instanceSelector is replaceable"
else
  printf "\033[33m  no dashboard at files/harbor_grafana_dashboard.json yet — layers 8 and 9 skipped.\033[0m\n"
fi

# ---------------------------------------------------------------------------
# SCHEMAS
# ---------------------------------------------------------------------------

step "10. kubeconform -strict — every rendered object validates against a vendored schema"
# Strict, and NO -ignore-missing-schemas: a new kind without a vendored schema
# must FAIL here, so that it gets vendored rather than silently unvalidated.
if [ -s "${RENDER_DIR}/all.yaml" ]; then
  run_kubeconform -strict -summary \
    -schema-location default \
    -schema-location "${P}/tests/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "${P}/tests/.rendered/all.yaml"
  green "all rendered objects valid against their CRD schemas"
else
  printf "\033[33m  nothing rendered yet — layer 10 skipped.\033[0m\n"
fi

echo
green "ALL VALIDATION PASSED"
