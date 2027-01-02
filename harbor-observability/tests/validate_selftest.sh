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

# mutate <description> <expected: red|green> <setup> [expected-reason-regex]
#
# A non-zero exit is NOT enough, and assuming it was is the bug that made the
# first version of this harness worthless: declare_test REPLACED the unit-test
# file, so layer 5b failed on the 24 real alerts having no test — long before
# the guard under test ever ran. Ten cases went red for the same wrong reason
# and "proved" nothing about the 4xx, gauge, join, for or label-value guards.
# A red case must now also say WHY, and the reason must match.
mutate() {
  local desc=$1 want=$2 body=$3 reason=${4-}
  rm -rf "$WORK/chart"
  cp -R "$SRC" "$WORK/chart"
  ( cd "$WORK/chart" && eval "$body" ) || { printf '  SETUP FAILED %s\n' "$desc"; fails=$((fails+1)); return; }
  local out got
  out=$("$WORK/chart/tests/validate.sh" 2>&1)
  got=$?
  if [ "$want" = green ]; then
    if [ "$got" -ne 0 ]; then
      printf '  \033[31mFAIL\033[0m %s — validate.sh failed but should have passed\n' "$desc"
      printf '%s\n' "$out" | tail -15
      fails=$((fails+1))
    else
      printf '  \033[32mok\033[0m   %s\n' "$desc"
      pass_n=$((pass_n+1))
    fi
    return
  fi
  if [ "$got" -eq 0 ]; then
    printf '  \033[31mFAIL\033[0m %s — validate.sh PASSED but should have failed\n' "$desc"
    fails=$((fails+1))
    return
  fi
  if [ -n "$reason" ] && ! printf '%s' "$out" | grep -qE "$reason"; then
    printf '  \033[31mFAIL\033[0m %s — red for the WRONG REASON (nothing matched /%s/)\n' "$desc" "$reason"
    printf '%s\n' "$out" | grep -nE "FAILED|UNKNOWN|HYGIENE|OUT OF SYNC|DRIFT|NO UNIT TEST|MATCHES NOTHING" | head -5
    fails=$((fails+1))
    return
  fi
  printf '  \033[32mok\033[0m   %s\n' "$desc"
  pass_n=$((pass_n+1))
}

# Declare the synthetic alert in the unit tests by APPENDING to the real file.
# Replacing it strips the 24 shipped alerts of their coverage, so layer 5b
# fails first and every later guard goes unexercised — see mutate() above.
declare_test() {
  local alert=$1
  cat >> tests/unit/rules.test.yaml <<YAML

  - interval: 1m
    name: "selftest harness: $alert"
    input_series:
      - series: 'harbor_up{component="core"}'
        values: '1+0x20'
    alert_rule_test:
      - eval_time: 3m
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
  "python3 -c \"import pathlib,re; p=pathlib.Path('Chart.yaml'); p.write_text(re.sub(r'^appVersion:.*$', 'appVersion: \\\"2.17.0\\\"', p.read_text(), flags=re.M))\"" \
  "VERSION DRIFT"

mutate "captured allowlist hand-edited to smuggle in a metric" red \
  "echo 'harbor_invented_metric' >> tests/metrics-allowlist.captured.txt" \
  "OUT OF SYNC"

mutate "captured label-value triples hand-edited" red \
  "echo 'harbor_up component=invented' >> tests/label-values.captured.txt" \
  "OUT OF SYNC"

mutate "captured metric types hand-edited" red \
  "echo 'harbor_up counter' >> tests/metric-types.captured.txt" \
  "OUT OF SYNC"

mutate "a fixture deleted (allowlist no longer matches)" red \
  "rm tests/fixtures/jobservice-metrics.txt" \
  "OUT OF SYNC|no harbor_version found"

# ---- synthetic-rule mutations -------------------------------------------
# Each writes ONE rule into a copy of the chart and expects validate.sh to go
# red FOR THAT RULE'S REASON. The expression is passed through a variable
# rather than squeezed through nested quotes: the earlier inline form put
# literal backslashes into the PromQL, which nothing noticed because the cases
# were going red for an unrelated reason anyway.
rule_case() { # <description> <reason-regex> <alert> <expr> [for-clause]
  local desc=$1 reason=$2
  SELFTEST_ALERT=$3 SELFTEST_EXPR=$4 SELFTEST_FOR=${5-'for: 5m'} \
    mutate "$desc" red \
      'write_rule "$SELFTEST_ALERT" "$SELFTEST_EXPR" "$SELFTEST_FOR"; declare_test "$SELFTEST_ALERT"' \
      "$reason"
}

# The label-value traps the capture uncovered. Each of these renders, lints and
# parses, and matches no production series, forever.
rule_case 'rejects status="failed" (Harbor emits "fail")' 'UNKNOWN LABEL VALUE' \
  HarborSelftest 'harbor_jobservice_task_total{status="failed"} > 0'
rule_case 'rejects status="Error" (Harbor own enum, not what the metric emits)' 'UNKNOWN LABEL VALUE' \
  HarborSelftest 'harbor_jobservice_task_total{status="Error"} > 0'
rule_case 'rejects driver="s3" (real value is s3aws)' 'UNKNOWN LABEL VALUE' \
  HarborSelftest 'registry_storage_action_seconds_count{driver="s3"} > 0'
rule_case 'rejects action="getcontent" (real values are capitalised)' 'UNKNOWN LABEL VALUE' \
  HarborSelftest 'registry_storage_action_seconds_count{action="getcontent"} > 0'
rule_case 'rejects registry method="GET" (the registry emits lowercase)' 'UNKNOWN LABEL VALUE' \
  HarborSelftest 'registry_http_requests_total{method="GET"} > 0'
rule_case 'rejects a label that does not exist on its metric' 'UNKNOWN LABEL' \
  HarborSelftest 'harbor_core_http_inflight_requests{operation="x"} > 0'
rule_case 'rejects a metric that does not exist' 'UNKNOWN METRIC' \
  HarborSelftest 'harbor_totally_made_up_metric > 0'
rule_case 'rejects a component regex that matches nothing' 'LABEL REGEX MATCHES NOTHING' \
  HarborSelftest 'harbor_up{component=~"trivvy|portl"} == 0'

# Alert hygiene (layer 7).
rule_case 'rejects an alert with no `for`' 'no .for.' \
  HarborSelftest 'harbor_up{component="core"} == 0' ''
rule_case 'rejects a 4xx selector in an error-rate alert' 'selects 4xx' \
  HarborSelftest 'rate(registry_http_requests_total{code=~"4..|5.."}[5m]) > 0'
rule_case 'rejects rate() on harbor_task_scheduled_total, a GAUGE' 'declare a GAUGE' \
  HarborSelftest 'rate(harbor_task_scheduled_total[5m]) > 0'
rule_case 'rejects rate() on harbor_artifact_pulled, a GAUGE' 'declare a GAUGE' \
  HarborSelftest 'rate(harbor_artifact_pulled[5m]) > 0'
# The guard now derives gauge-ness from the fixtures' own `# TYPE` lines, so it
# covers all 56 of them rather than three hand-listed names. These two were
# previously invisible, with the evidence two directories away.
rule_case 'rejects rate() on harbor_task_queue_size, a GAUGE the old deny-list missed' 'declare a GAUGE' \
  HarborSelftest 'rate(harbor_task_queue_size[5m]) > 0'
rule_case 'rejects increase() on harbor_up, a GAUGE the old deny-list missed' 'declare a GAUGE' \
  HarborSelftest 'increase(harbor_up[5m]) > 0'
rule_case 'rejects a join that omits namespace' 'omits .namespace' \
  HarborSelftest 'harbor_project_quota_usage_byte >= harbor_project_quota_byte unless on(project_name) harbor_project_quota_byte == -1'
rule_case 'rejects a ratio of counter rates with no volume floor' 'minimum-volume guard' \
  HarborSelftest 'sum(rate(registry_http_requests_total{code=~"5.."}[5m])) / sum(rate(registry_http_requests_total[5m])) > 0.05'

# Test coverage (layer 5b): no declare_test, so the alert ships untested.
SELFTEST_ALERT=HarborUntested SELFTEST_EXPR='harbor_up{component="core"} == 0' \
  mutate "rejects an alert shipped with NO unit test" red \
    'write_rule "$SELFTEST_ALERT" "$SELFTEST_EXPR" "for: 5m"' \
    "ALERTS WITH NO UNIT TEST"

echo
if [ "$fails" -gt 0 ]; then
  printf '\033[31mSELF-TEST FAILED: %s case(s); %s passed\033[0m\n' "$fails" "$pass_n"
  exit 1
fi
printf '\033[32mvalidate.sh mutation test passed: %s cases\033[0m\n' "$pass_n"
