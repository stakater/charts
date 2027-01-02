#!/usr/bin/env bash
#
# run.sh — the e2e that actually RUNS this chart.
#
# Everything under tests/ other than this directory is offline: it proves the
# chart renders, parses, and references metric names and label values that exist
# in a file on disk. None of it can prove a selector will MATCH a live series at
# the moment an alert needs it, and that is where the worst bugs have been:
#
#   - HarborJobNoSuccess and HarborScansNotRunning were both silent on a Harbor
#     that had never succeeded at the thing they watch, because `sum(...) == 0`
#     over an ABSENT series is an empty vector, not 0;
#   - scaling the core to zero produced NO critical alert, because Harbor's
#     exporter reports component health by polling the core, so harbor_up lost
#     all eight series and HarborComponentDown had nothing to match;
#   - the headline "Pull success rate" panel read "No data" on a healthy
#     registry with live traffic, for the same empty-vector reason.
#
# Every one of those passed the offline gate. Only this finds them.
#
# Usage:
#   ./tests/e2e/run.sh                 # full run against an existing Harbor
#   HARBOR_NS=harbor HARBOR_RELEASE=ct-harbor ./tests/e2e/run.sh
#   SKIP_STACK=1 ./tests/e2e/run.sh    # reuse an installed kube-prometheus-stack
#   SHOTS=1 ./tests/e2e/run.sh         # also capture dashboard screenshots
#
# Requires: a cluster with Harbor already running (the chart does not install
# Harbor), kubectl, helm, docker, python3, curl.
set -euo pipefail

CHART="$(cd "$(dirname "$0")/../.." && pwd)"
HARBOR_NS=${HARBOR_NS:-harbor}
HARBOR_RELEASE=${HARBOR_RELEASE:-ct-harbor}
MON_NS=${MON_NS:-monitoring}
PROM_PORT=${PROM_PORT:-9090}
GRAF_PORT=${GRAF_PORT:-3000}
OUT="${CHART}/tests/e2e/.out"
mkdir -p "$OUT"

red()   { printf "\033[31m%s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
step()  { printf "\n\033[1m== %s ==\033[0m\n" "$*"; }
fails=0
fail()  { red "  FAIL: $*"; fails=$((fails + 1)); }
ok()    { green "  ok: $*"; }

# Every part this run scales down is recorded here and restored on ANY exit,
# including an interrupt. Without it an interrupted run leaves Harbor broken:
# the first time this script was killed mid-scenario it left the core at zero,
# and the next run spent five minutes failing a target check because of it.
SCALED_DOWN=""
scale_down() { # scale_down <deployment> <replicas-to-restore>
  SCALED_DOWN="${SCALED_DOWN} $1:$2"
  kubectl -n "$HARBOR_NS" scale deploy "$1" --replicas=0 >/dev/null
}
restore_scaled() {
  local entry name want
  for entry in $SCALED_DOWN; do
    name=${entry%%:*}; want=${entry##*:}
    kubectl -n "$HARBOR_NS" scale deploy "$name" --replicas="$want" >/dev/null 2>&1 || true
  done
}
cleanup() {
  restore_scaled
  kubectl -n "$HARBOR_NS" delete pod e2e-traffic e2e-discover --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kill %1 %2 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Repositories come from HARBOR'S OWN API, not /v2/_catalog: `crane catalog`
# answers UNAUTHORIZED against Harbor even as admin, because Harbor gates the
# registry catalog separately. Discovery runs HERE rather than inside the
# traffic pod — done in the pod it needed three levels of shell quoting, and the
# `crane manifest` call was silently mangled, producing only v2_tags series.
discover_repos() { # discover_repos <admin-password> <core-host>
  local pw=$1 host=$2 waited=0
  kubectl -n "$HARBOR_NS" delete pod e2e-discover --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl -n "$HARBOR_NS" run e2e-discover --restart=Never \
    --image=gcr.io/go-containerregistry/crane:debug --command -- \
    /busybox/wget -qO- "--header=Authorization: Basic $(printf '%s' "admin:${pw}" | base64 | tr -d '\n')" \
    "http://${host}/api/v2.0/repositories?page_size=20" >/dev/null 2>&1 || true
  while [ $waited -lt 120 ]; do
    [ "$(kubectl -n "$HARBOR_NS" get pod e2e-discover -o jsonpath='{.status.phase}' 2>/dev/null)" = "Succeeded" ] && break
    sleep 5; waited=$((waited + 5))
  done
  kubectl -n "$HARBOR_NS" logs e2e-discover 2>/dev/null |
    sed 's/},{/\n/g' | sed -n 's/.*"name":"\([^"]*\)".*/\1/p' | head -4
  kubectl -n "$HARBOR_NS" delete pod e2e-discover --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# Real pulls through Harbor, so the rate-based rules and panels have something
# to evaluate. Pushes nothing; pulls what is already there.
generate_traffic() {
  local pw host repos waited=0 rate=0
  pw=$(kubectl -n "$HARBOR_NS" get secret "${HARBOR_RELEASE}-internal" \
         -o jsonpath='{.data.HARBOR_ADMIN_PASSWORD}' 2>/dev/null | base64 -d) || true
  if [ -z "$pw" ]; then
    fail "no admin secret ${HARBOR_RELEASE}-internal; cannot drive traffic"
    return 0
  fi
  host="${HARBOR_RELEASE}-core.${HARBOR_NS}.svc.cluster.local"
  repos=$(discover_repos "$pw" "$host" | tr '\n' ' ')
  if [ -z "$(printf '%s' "$repos" | tr -d ' ')" ]; then
    fail "no repositories found in Harbor — push an image before running the e2e"
    return 0
  fi
  printf "  repositories: %s\n" "$repos"

  kubectl -n "$HARBOR_NS" delete pod e2e-traffic --ignore-not-found --wait=true >/dev/null 2>&1 || true
  # ONE level of quoting: the host, repo list and password arrive as env values.
  kubectl -n "$HARBOR_NS" run e2e-traffic --restart=Never \
    --image=gcr.io/go-containerregistry/crane:debug \
    --env="HARBOR_HOST=${host}" --env="HARBOR_REPOS=${repos}" --env="HARBOR_PW=${pw}" \
    --command -- /busybox/sh -c '
      crane auth login "$HARBOR_HOST" -u admin -p "$HARBOR_PW" --insecure 2>/dev/null
      n=0
      while [ $n -lt 150 ]; do
        for r in $HARBOR_REPOS; do
          for t in $(crane ls "$HARBOR_HOST/$r" --insecure 2>/dev/null | head -2); do
            crane manifest "$HARBOR_HOST/$r:$t" --insecure >/dev/null 2>&1 && echo "m ok" || echo "m FAIL"
          done
        done
        n=$((n+1))
      done
      echo TRAFFIC-DONE' >/dev/null 2>&1

  # Wait for a 5m rate window to contain traffic, and FAIL LOUDLY if it never
  # does: a generator that quietly produces nothing makes checks 5 and 9
  # meaningless while they appear to pass. Both earlier versions did exactly
  # that, which is why this assertion exists.
  while [ $waited -lt 420 ]; do
    sleep 30; waited=$((waited + 30))
    rate=$(pq 'sum(rate(harbor_core_http_request_total{operation=~"v2_(blob|manifest)",method=~"GET|HEAD"}[5m]))')
    [ "${rate:-0}" -gt 0 ] && break
  done
  kubectl -n "$HARBOR_NS" logs e2e-traffic 2>/dev/null | sort | uniq -c | head -3 | sed 's/^/  /' || true
  kubectl -n "$HARBOR_NS" delete pod e2e-traffic --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ "${rate:-0}" -gt 0 ]; then
    ok "v2_manifest/v2_blob traffic is flowing (${waited}s)"
  else
    fail "generated NO v2_manifest/v2_blob traffic in ${waited}s — checks 5 and 9 cannot mean anything"
  fi
}

pq() { # pq <promql> -> number of result series
  curl -sG --max-time 20 --data-urlencode "query=$1" \
    "http://127.0.0.1:${PROM_PORT}/api/v1/query" |
    python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["result"]))'
}
pv() { # pv <promql> -> first value, or the empty string
  curl -sG --max-time 20 --data-urlencode "query=$1" \
    "http://127.0.0.1:${PROM_PORT}/api/v1/query" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")'
}
alert_state() { # alert_state <AlertName> -> firing|pending|inactive
  curl -s --max-time 20 "http://127.0.0.1:${PROM_PORT}/api/v1/rules" |
    python3 -c "
import json,sys
want=sys.argv[1]; st='inactive'
for g in json.load(sys.stdin)['data']['groups']:
    for r in g['rules']:
        if r.get('name')==want:
            for a in r.get('alerts',[]) or []:
                if a['state']=='firing': st='firing'
                elif a['state']=='pending' and st!='firing': st='pending'
print(st)" "$1"
}
# wait_alert <name> <state> <seconds>
wait_alert() {
  local name=$1 want=$2 budget=${3:-420} waited=0 seen=""
  while [ "$waited" -lt "$budget" ]; do
    seen=$(alert_state "$name")
    [ "$seen" = "$want" ] && return 0
    sleep 15; waited=$((waited + 15))
  done
  # Say what was actually observed, and what the rule's own expression returns
  # right now. Without this a failure is a guess, and every dead end in building
  # this e2e came from a check that gave a verdict without its evidence.
  printf "    after %ss: %s is '%s', wanted '%s'\n" "$waited" "$name" "$seen" "$want"
  curl -s --max-time 20 "http://127.0.0.1:${PROM_PORT}/api/v1/rules" |
    python3 -c "
import json,sys
want=sys.argv[1]
for g in json.load(sys.stdin)['data']['groups']:
    for r in g['rules']:
        if r.get('name')==want:
            print(f\"    rule state={r.get('state')} health={r.get('health')} for={r.get('duration')}s\")
            print('    expr:', ' '.join(str(r['query']).split())[:160])
" "$name" || true
  return 1
}

# ---------------------------------------------------------------------------
step "0. preconditions"
kubectl get ns "$HARBOR_NS" >/dev/null 2>&1 || { red "namespace $HARBOR_NS not found — this e2e needs a running Harbor"; exit 1; }
for part in core registry jobservice exporter; do
  kubectl -n "$HARBOR_NS" get svc "${HARBOR_RELEASE}-${part}" >/dev/null 2>&1 ||
    { red "service ${HARBOR_RELEASE}-${part} not found — check HARBOR_RELEASE"; exit 1; }
done
ok "Harbor is present in $HARBOR_NS as release $HARBOR_RELEASE"

if [ -z "${SKIP_STACK:-}" ]; then
  step "1. kube-prometheus-stack"
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1
  helm upgrade --install kps prometheus-community/kube-prometheus-stack \
    -n "$MON_NS" --create-namespace -f "${CHART}/tests/e2e/kps-values.yaml" --timeout 15m >/dev/null
  # The chart ships a GrafanaDashboard CR, so its CRD has to exist for the
  # install to succeed at all — which is itself worth asserting.
  kubectl apply --server-side -f "${CHART}/tests/e2e/grafana-crds.yaml" >/dev/null 2>&1 ||
    kubectl apply --server-side -f https://raw.githubusercontent.com/grafana/grafana-operator/v5.19.4/deploy/kustomize/base/crds.yaml >/dev/null
  ok "monitoring stack and grafana-operator CRDs installed"
fi

step "2. install harbor-observability against the live Harbor"
helm upgrade --install harbor-obs "$CHART" -n "$HARBOR_NS" \
  -f "${CHART}/tests/e2e/values.yaml" \
  --set "harbor.release=${HARBOR_RELEASE}" >/dev/null
ok "installed"

kubectl -n "$MON_NS" port-forward svc/kps-kube-prometheus-stack-prometheus "${PROM_PORT}:9090" >/dev/null 2>&1 &
kubectl -n "$MON_NS" port-forward svc/kps-grafana "${GRAF_PORT}:80" >/dev/null 2>&1 &
sleep 12

step "3. every Harbor scrape target is UP"
# The offline gate cannot tell a correct ServiceMonitor from one whose selector
# or port name matches nothing. Both are silent failures.
for i in $(seq 1 30); do
  n=$(curl -s --max-time 20 "http://127.0.0.1:${PROM_PORT}/api/v1/targets?state=active" |
    python3 -c "
import json,sys
ts=[t for t in json.load(sys.stdin)['data']['activeTargets'] if '${HARBOR_RELEASE}' in t['labels'].get('job','')]
print(sum(1 for t in ts if t['health']=='up'))")
  [ "${n:-0}" -ge 4 ] && break
  sleep 10
done
if [ "${n:-0}" -ge 4 ]; then ok "$n Harbor targets up"; else fail "only ${n:-0} Harbor targets up, want >= 4"; fi

step "4. every shipped rule LOADED and healthy in Prometheus"
curl -s --max-time 20 "http://127.0.0.1:${PROM_PORT}/api/v1/rules" > "${OUT}/rules.json"
python3 - "${OUT}/rules.json" <<'PY' || fails=$((fails + 1))
import json, sys
rs = [r for g in json.load(open(sys.argv[1]))['data']['groups']
      for r in g['rules'] if r.get('name','').startswith('Harbor')]
bad = [r for r in rs if r.get('health') != 'ok']
print(f"  {len(rs)} Harbor rules loaded")
for r in bad:
    print(f"  FAIL: {r['name']} health={r.get('health')} {r.get('lastError','')}")
sys.exit(1 if bad or len(rs) < 20 else 0)
PY
[ "$fails" -eq 0 ] && ok "all rules healthy"

step "4b. drive real pull traffic"
# Counters that have never been incremented do not exist, and the core's reset
# on every restart. Without this, check 5 reports the core's v2_* selectors as
# matching nothing — which is true, and tells you only that nobody has pulled.
generate_traffic

step "5. every selector in every rule matches live series (or is a healthy absence)"
# THE point of this e2e. A selector that matches nothing on a healthy Harbor is
# almost always a silent no-op — the status=\"failed\" / driver=\"s3\" /
# method=\"GET\" class. The exceptions are the states that are SUPPOSED to be
# absent when nothing is wrong, and they are listed explicitly so that a new
# empty selector fails rather than being waved through.
python3 - "${OUT}/rules.json" "http://127.0.0.1:${PROM_PORT}" <<'PY' || fails=$((fails + 1))
import json, re, sys, urllib.parse, urllib.request

rules = [r for g in json.load(open(sys.argv[1]))['data']['groups']
         for r in g['rules'] if r.get('name','').startswith('Harbor')]
base = sys.argv[2]

# Selectors that are legitimately empty on a HEALTHY Harbor. Anything else that
# comes back empty is treated as a defect.
HEALTHY_ABSENCES = (
    'code=~"5.."',            # no server errors
    'status="fail"',          # no failed jobs
    'self_registration="true"',  # signup is off, as it should be
    'probe_',                 # the probe is off unless a target is set
)
SEL = re.compile(r'\b((?:harbor|registry|probe|up|container_|kube_|process_|promhttp_)[a-z0-9_]*)\s*(\{[^}]*\})?')

def count(expr):
    u = base + '/api/v1/query?' + urllib.parse.urlencode({'query': expr})
    with urllib.request.urlopen(u, timeout=20) as r:
        d = json.load(r)
    return len(d['data']['result']) if d['status'] == 'success' else -1

seen, bad, good, expected = set(), [], 0, 0
for r in rules:
    for m in SEL.finditer(str(r['query'])):
        name, labels = m.group(1), (m.group(2) or '')
        if '$' in labels or name in ('kube_', 'container_', 'process_', 'promhttp_'):
            continue
        sel = name + labels
        if sel in seen:
            continue
        seen.add(sel)
        n = count(sel)
        if n > 0:
            good += 1
        elif any(h in sel for h in HEALTHY_ABSENCES):
            expected += 1
        else:
            bad.append((r['name'], sel))

print(f"  {good} selectors return live series, {expected} are expected healthy absences")
for alert, sel in bad:
    print(f"  FAIL: {alert}: selector matches NOTHING on a healthy Harbor -> {sel}")
sys.exit(1 if bad else 0)
PY
[ "$fails" -eq 0 ] && ok "no silent no-ops"

step "6. scenario: a pull-path part is scaled to zero"
# The scenario that found the chart's worst gap. Assert BOTH that the critical
# alert fires AND that the two the reader would expect to fire cannot — because
# documenting that silence is the only way it stays understood.
scale_down "${HARBOR_RELEASE}-core" 1
if wait_alert HarborPartUnreachable firing 600; then
  ok "HarborPartUnreachable fired (critical)"
else
  fail "HarborPartUnreachable did not fire with the core at zero"
fi
[ "$(pq 'harbor_up')" = "0" ] &&
  ok "harbor_up has no series at all — the exporter polls health through the core" ||
  printf "  note: harbor_up still has series; the exporter's behaviour may have changed\n"
[ "$(alert_state HarborComponentDown)" = "inactive" ] &&
  ok "HarborComponentDown is silent, as expected (nothing to match)" ||
  fail "HarborComponentDown fired — the exporter's behaviour changed, revisit HarborPartUnreachable"

step "7. scenario: recovery"
kubectl -n "$HARBOR_NS" scale deploy "${HARBOR_RELEASE}-core" --replicas=1 >/dev/null
kubectl -n "$HARBOR_NS" rollout status "deploy/${HARBOR_RELEASE}-core" --timeout=300s >/dev/null
if wait_alert HarborPartUnreachable inactive 480; then
  ok "HarborPartUnreachable resolved"
else
  fail "HarborPartUnreachable did not resolve after the core came back"
fi
[ "$(pq 'harbor_up')" -ge 8 ] && ok "harbor_up is back to $(pq 'harbor_up') components" || fail "harbor_up did not recover"

step "8. scenario: a non-pull-path part is down"
scale_down "${HARBOR_RELEASE}-trivy" 1
# tests/e2e/values.yaml shortens this alert's `for` so the scenario is
# drivable; with the shipped 15m the earlier 600s budget could never pass, and
# the check printed a note instead of failing, which is worse than not having it.
if wait_alert HarborComponentDegraded firing 420; then
  ok "HarborComponentDegraded fired at WARNING for trivy"
else
  fail "HarborComponentDegraded did not fire with trivy at zero"
fi
[ "$(alert_state HarborComponentDown)" = "inactive" ] &&
  ok "HarborComponentDown stayed silent — trivy is not a pull-path part" ||
  fail "trivy being down raised a CRITICAL; the severity split is broken"
kubectl -n "$HARBOR_NS" scale deploy "${HARBOR_RELEASE}-trivy" --replicas=1 >/dev/null 2>&1 || true

step "9. the headline SLI reads a number on a healthy registry, not 'No data'"
# It read "No data" WITH live traffic until the empty-vector fallback was added:
# sum(rate(...5xx...)) over a registry with no errors is an EMPTY VECTOR.
#
# The first version of this check asserted the SLI without generating any
# traffic, and failed — correctly, but for the wrong reason: with no requests in
# the window the DENOMINATOR is empty too, and no numerator fallback can fix
# that. ("No data" is in fact the right reading for a registry nobody is using.)
# Step 4b's traffic is ~15 minutes stale by now — the scenarios above take that
# long — and a 5m rate window needs recent requests. Drive it again.
generate_traffic
sli=$(pv '1 - ((sum(rate(harbor_core_http_request_total{operation=~"v2_(blob|manifest)",method=~"GET|HEAD",code=~"5.."}[5m])) or vector(0)) / sum(rate(harbor_core_http_request_total{operation=~"v2_(blob|manifest)",method=~"GET|HEAD"}[5m])))')
if [ -n "$sli" ]; then ok "pull SLI evaluates to $sli"; else fail "pull SLI is EMPTY — the empty-vector fallback has regressed"; fi

if [ -n "${SHOTS:-}" ]; then
  step "10. dashboard screenshots"
  "${CHART}/tests/e2e/screenshot.sh" || fail "screenshots failed"
fi

echo
if [ "$fails" -gt 0 ]; then
  red "E2E FAILED: $fails check(s)"
  exit 1
fi
green "E2E PASSED"
