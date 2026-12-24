#!/usr/bin/env bats
# The two verifier Jobs report a good install as ok and a failed one as
# failed. On kind, OLM's APIs are stand-in CRDs (kind-fixtures/) and the test
# writes the statuses OLM would.

setup_file() {
  load "$CHART_TEST_LIB"
  load olm
  wait_install_jobs
}

setup() {
  load "$CHART_TEST_LIB"
  load olm
  kind_only "$OLM_OWNS_STATUS"
  sub_status '{"currentCSV":"'"$CSV"'","installPlanRef":{"name":"plan-pin"}}'
}

@test "csv-verifier: a csv in phase Succeeded is ok" {
  csv "$CSV" Succeeded
  run_job_from "job/$CSV-csv-verifier" csv-verifier-run
}

@test "control: csv-verifier fails a csv in phase Failed" {
  csv "$CSV" Failed
  run run_job_from "job/$CSV-csv-verifier" csv-verifier-run
  assert_failure
  assert_output --partial "did not reach Succeeded (last phase: 'Failed')"
}

@test "verifier: an InstallPlan in phase Complete is ok" {
  plan plan-pin "$CSV" Complete
  run_job_from "job/$CSV-verifier" verifier-run
}

@test "control: verifier fails an InstallPlan in phase Failed" {
  plan plan-pin "$CSV" Failed
  run run_job_from "job/$CSV-verifier" verifier-run
  assert_failure
  assert_output --partial "did not reach Complete (last phase: 'Failed'"
}
