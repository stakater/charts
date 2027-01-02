#!/usr/bin/env bash
# Capture the dashboard and Prometheus as a human would see them. Headless
# Chrome in Docker, so no local browser is needed; Grafana is given anonymous
# viewer access by tests/e2e/kps-values.yaml for the duration of the run.
set -euo pipefail
CHART="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${CHART}/tests/e2e/.out/shots"
GRAF_PORT=${GRAF_PORT:-3000}
PROM_PORT=${PROM_PORT:-9090}
NS=${HARBOR_NS:-harbor}
mkdir -p "$OUT"

# kube-prometheus-stack's Grafana has no grafana-operator, so the chart's
# GrafanaDashboard CR has nothing reconciling it here. Load the same JSON
# through the sidecar instead, with the datasource uid rewritten to Grafana's.
python3 - "$CHART" <<'PY'
import json, pathlib, sys
src = pathlib.Path(sys.argv[1]) / 'files/harbor_grafana_dashboard.json'
d = json.loads(src.read_text().replace('${DS_PROMETHEUS}', 'prometheus'))
d.pop('__inputs', None)
(pathlib.Path(sys.argv[1]) / 'tests/e2e/.out/dash.json').write_text(json.dumps(d))
PY
kubectl -n "${MON_NS:-monitoring}" create configmap harbor-dash \
  --from-file=harbor.json="${CHART}/tests/e2e/.out/dash.json" \
  --dry-run=client -o yaml |
  python3 -c 'import sys; s=sys.stdin.read(); print(s.replace("metadata:", "metadata:\n  labels:\n    grafana_dashboard: \"1\"", 1))' |
  kubectl apply -f - >/dev/null
sleep 45   # the Grafana sidecar polls

shot() { # shot <url> <file> <size>
  docker run --rm --add-host=host.docker.internal:host-gateway -v "${OUT}:/out" \
    --entrypoint chromium-browser zenika/alpine-chrome:latest \
    --headless --disable-gpu --no-sandbox --hide-scrollbars \
    --virtual-time-budget=30000 --window-size="$3" --screenshot="/out/$2" "$1" >/dev/null 2>&1
}
D='http://host.docker.internal:'"${GRAF_PORT}"'/d/harbor-observability/harbor-observability?kiosk&from=now-1h&to=now&var-namespace='"${NS}"'&var-job=$__all'
shot "$D" 'dashboard.png' '1600,1200'
shot "http://host.docker.internal:${PROM_PORT}/alerts?search=Harbor" 'alerts.png' '1600,1100'
shot "http://host.docker.internal:${PROM_PORT}/targets?search=harbor" 'targets.png' '1600,1000'
ls -la "$OUT"/*.png | awk '{print "  " $9, $5 " bytes"}'
