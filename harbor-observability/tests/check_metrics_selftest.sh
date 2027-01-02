#!/usr/bin/env bash
# Self-check for check_metrics.py's label-value layer (roadmap: "What the capture
# changed", note 3). A gate nobody has seen fail is not a gate — this asserts it rejects
# the exact selector that silently matches nothing, and accepts the correct one.
set -euo pipefail
T="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fails=0

echo '{"panels":[]}' > "$TMP/dash.json"

# $1 = expected exit (0 ok / 1 fail), $2 = description, $3 = PromQL expr
probe() {
  local want=$1 desc=$2 expr=$3
  cat > "$TMP/rules.yaml" <<YAML
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: { name: selftest }
spec:
  groups:
    - name: selftest
      rules:
        - alert: SelfTest
          expr: ${expr}
YAML
  set +e
  out=$(python3 "$T/check_metrics.py" --rules "$TMP/rules.yaml" --dashboard "$TMP/dash.json" \
      --allowlist "$T/metrics-allowlist.captured.txt" \
      --documented "$T/metrics-allowlist.documented.txt" \
      --label-values "$T/label-values.captured.txt" \
      --label-values-documented "$T/label-values.documented.txt" 2>&1)
  got=$?
  set -e
  if [ "$got" = "$want" ]; then
    printf '  ok   %s\n' "$desc"
  else
    printf '  FAIL %s (wanted exit %s, got %s)\n%s\n' "$desc" "$want" "$got" "$out"
    fails=$((fails + 1))
  fi
}

echo "== check_metrics.py label-value self-check =="

# The trap this whole layer exists for: Harbor's enum says "Error", the metric says "fail".
probe 1 'rejects status="failed" (the plausible guess)' \
  'harbor_jobservice_task_total{status="failed"} > 0'
probe 1 'rejects status="Error" (Harbor own enum, wrong for the metric)' \
  'harbor_jobservice_task_total{status="Error"} > 0'
probe 0 'accepts status="fail" (cited in label-values.documented.txt)' \
  'harbor_jobservice_task_total{status="fail"} > 0'
probe 0 'accepts status="success" (captured)' \
  'harbor_jobservice_task_total{status="success"} > 0'

# Case traps found in the capture.
probe 1 'rejects driver="s3" (real value is s3aws)' \
  'registry_storage_action_seconds_count{driver="s3"} > 0'
probe 0 'accepts driver="s3aws"' \
  'registry_storage_action_seconds_count{driver="s3aws"} > 0'
probe 1 'rejects action="getcontent" (real value is capitalised)' \
  'registry_storage_action_seconds_count{action="getcontent"} > 0'
probe 1 'rejects registry method="GET" (registry emits lowercase)' \
  'registry_http_requests_total{method="GET"} > 0'
probe 0 'accepts registry method="get"' \
  'registry_http_requests_total{method="get"} > 0'
probe 0 'accepts core method="GET" (core emits uppercase)' \
  'harbor_core_http_request_total{method="GET"} > 0'

# A label that does not exist on the metric at all (Harbor's docs claim it does).
probe 1 'rejects an operation label on harbor_core_http_inflight_requests' \
  'harbor_core_http_inflight_requests{operation="x"} > 0'

# Regex matchers are anchored, as PromQL anchors them.
probe 0 'accepts code=~"5.." (documented for the registry)' \
  'registry_http_requests_total{code=~"5.."} > 0'
probe 1 'rejects component=~"trivvy|portl" (typos match nothing)' \
  'harbor_up{component=~"trivvy|portl"} == 0'
probe 0 'accepts component=~"core|registry"' \
  'harbor_up{component=~"core|registry"} == 0'

# Scrape-time labels are Prometheus's, never in a /metrics read — must not be rejected.
probe 0 'allows job/namespace selectors (added by Prometheus)' \
  'harbor_up{job="harbor-exporter",namespace="harbor",component="core"} == 0'

if [ "$fails" -gt 0 ]; then
  echo "SELF-CHECK FAILED: $fails case(s)"
  exit 1
fi
echo "self-check passed"
