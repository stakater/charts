#!/usr/bin/env bash
#
# validate_selftest.sh — mutation test for tests/validate.sh.
#
# A gate that has only ever been seen to PASS proves nothing: on a chart with no
# rules yet, validate.sh passes vacuously. This script copies the chart to a
# temporary directory, breaks one thing at a time in a way that a careless human
# would plausibly ship, and asserts that validate.sh goes RED for each.
#
# Every mutation below corresponds to a real finding recorded in
# docs/roadmap.md ("What the capture and the review changed") or in
# tests/fixtures/README.md. If you add a guard to validate.sh, add its mutation
# here, or the guard is untested.
#
# Run:  ./tests/validate_selftest.sh        (takes a couple of minutes)
set -uo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0
pass_n=0

# write_rule <alert> <expr> [for-clause]
# Emits templates/prometheus/rules/harbor/selftest.yaml directly. Deliberately
# NOT via sed: a PromQL expr contains `|` and `.`, which collide with sed's
# delimiter and metacharacters — the first version of this harness silently
# failed to write the 4xx case because of exactly that.
# The for-clause defaults to `for: 5m`, and an explicit EMPTY string omits it.
# Note `${3-...}` not `${3:-...}`: the colon form treats an empty argument as
# unset, which made the "alert with no for" case write a valid rule and pass.
write_rule() {
  local alert=$1 expr=$2
  local forclause=${3-'for: 5m'}
  mkdir -p templates/prometheus/rules/harbor
  {
    printf '%s\n' \
      'apiVersion: monitoring.coreos.com/v1' \
      'kind: PrometheusRule' \
      'metadata:' \
      '  name: selftest' \
      '  namespace: {{ include "harbor-observability.namespace" . }}' \
      '  labels:' \
      '    role: alert-rules' \
      '    {{- include "harbor-observability.labels" . | nindent 4 }}' \
      'spec:' \
      '  groups:' \
      '    - name: harbor.selftest' \
      '      rules:'
    printf '        - alert: %s\n' "$alert"
    printf '          expr: %s\n' "$expr"
    [ -n "$forclause" ] && printf '          %s\n' "$forclause"
    printf '%s\n' \
      '          labels:' \
      '            severity: warning' \
      '          annotations:' \
      '            summary: "selftest"'
  } > templates/prometheus/rules/harbor/selftest.yaml
}

# mutate <description> <expected: red|green> <shell to run inside the chart copy>
mutate() {
  local desc=$1 want=$2 body=$3
  rm -rf "$WORK/chart"
  cp -R "$SRC" "$WORK/chart"
  ( cd "$WORK/chart" && eval "$body" ) || { printf '  SETUP FAILED %s\n' "$desc"; fails=$((fails+1)); return; }
  local out got
  out=$("$WORK/chart/tests/validate.sh" 2>&1)
  got=$?
  if [ "$want" = red ] && [ "$got" -eq 0 ]; then
    printf '  \033[31mFAIL\033[0m %s — validate.sh PASSED but should have failed\n' "$desc"
    fails=$((fails+1))
  elif [ "$want" = green ] && [ "$got" -ne 0 ]; then
    printf '  \033[31mFAIL\033[0m %s — validate.sh failed but should have passed\n' "$desc"
    printf '%s\n' "$out" | tail -15
    fails=$((fails+1))
  else
    printf '  \033[32mok\033[0m   %s\n' "$desc"
    pass_n=$((pass_n+1))
  fi
}

# Declare the alert in the unit tests so layer 5b is not what fails.
declare_test() {
  local alert=$1
  cat > tests/unit/rules.test.yaml <<YAML
rule_files:
  - ../.rendered/rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: 'up'
        values: '0+0x20'
    alert_rule_test:
      - eval_time: 10m
        alertname: $alert
        exp_alerts: []
YAML
}

echo "== validate.sh mutation test =="
echo "   (each case copies the chart, breaks one thing, and expects RED)"
echo

# --- control: the chart as committed must PASS, or every RED below is meaningless
mutate "control: the chart as committed passes" green "true"

# --- the staleness guards (layers 2 and 3) -------------------------------------

mutate "appVersion bumped without recapturing the fixtures" red \
  "sed -i '' 's/^appVersion: \"2.16.0\"/appVersion: \"2.17.0\"/' Chart.yaml"

mutate "captured allowlist hand-edited to smuggle in a metric" red \
  "echo 'harbor_invented_metric' >> tests/metrics-allowlist.captured.txt"

mutate "captured label-value triples hand-edited" red \
  "echo 'harbor_up component=invented' >> tests/label-values.captured.txt"

mutate "a fixture deleted (allowlist no longer matches)" red \
  "rm tests/fixtures/jobservice-metrics.txt"

# --- the metric-reality gate (layer 6) ----------------------------------------
# These are the exact traps the capture uncovered.

mutate 'rule selects status="failed" (Harbor emits "fail")' red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'harbor_jobservice_task_total{status=\\\"failed\\\"} > 0'; \
   declare_test HarborSelftest"

mutate 'rule selects status="Error" (Harbor own enum, wrong for the metric)' red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'harbor_jobservice_task_total{status=\\\"Error\\\"} > 0'; \
   declare_test HarborSelftest"

mutate 'rule selects driver="s3" (real value is s3aws)' red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'registry_storage_action_seconds_count{driver=\\\"s3\\\"} > 0'; \
   declare_test HarborSelftest"

mutate 'rule selects registry method="GET" (registry emits lowercase)' red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'registry_http_requests_total{method=\\\"GET\\\"} > 0'; \
   declare_test HarborSelftest"

mutate 'rule references a metric that does not exist' red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'harbor_totally_made_up_metric > 0'; \
   declare_test HarborSelftest"

# --- alert hygiene (layer 7) --------------------------------------------------

mutate "alert with no \`for\`" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'harbor_up{component=\\\"core\\\"} == 0' ''; \
   declare_test HarborSelftest"

mutate "error-rate alert that selects 4xx as well as 5xx" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'rate(registry_http_requests_total{code=~\\\"4..|5..\\\"}[5m]) > 0'; \
   declare_test HarborSelftest"

mutate "rate() on harbor_task_scheduled_total, which is a GAUGE" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'rate(harbor_task_scheduled_total[5m]) > 0'; \
   declare_test HarborSelftest"

mutate "rate() on harbor_artifact_pulled, which is a GAUGE" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'rate(harbor_artifact_pulled[5m]) > 0'; \
   declare_test HarborSelftest"

mutate "join on(project_name) without namespace" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborSelftest 'harbor_project_quota_usage_byte >= harbor_project_quota_byte unless on(project_name) harbor_project_quota_byte == -1'; \
   declare_test HarborSelftest"

# --- test coverage (layer 5b) -------------------------------------------------

mutate "an alert shipped with NO unit test" red \
  "$(declare -f write_rule declare_test); \
   write_rule HarborUntested 'harbor_up{component=\\\"core\\\"} == 0'"

echo
if [ "$fails" -gt 0 ]; then
  printf '\033[31mSELF-TEST FAILED: %s case(s); %s passed\033[0m\n' "$fails" "$pass_n"
  exit 1
fi
printf '\033[32mvalidate.sh mutation test passed: %s cases\033[0m\n' "$pass_n"
