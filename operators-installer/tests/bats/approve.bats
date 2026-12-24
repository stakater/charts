#!/usr/bin/env bats
# The approver Job (pinPolicy strict) approves the InstallPlan OLM designates
# for the pinned csv, and nothing else. On kind, OLM's APIs are stand-in CRDs
# (kind-fixtures/) and the test writes the Subscription status OLM would.

setup_file() {
  load "$CHART_TEST_LIB"
  load olm
  wait_install_jobs
}

setup() {
  load "$CHART_TEST_LIB"
  load olm
  kind_only "$OLM_OWNS_STATUS"
}

@test "approves the InstallPlan OLM designates for the pinned csv" {
  plan plan-pin "$CSV"
  plan plan-other operator-b.v2.0.0
  sub_status '{"currentCSV":"'"$CSV"'","installPlanRef":{"name":"plan-pin"}}'
  run_job_from "job/$CSV-approver" approver-run
  assert_equal "$(approved plan-pin)" true
  # control: an InstallPlan the Subscription does not point at stays unapproved.
  assert_equal "$(approved plan-other)" false
}

@test "control: a resolved csv that only contains the pin is not approved, and the Job fails" {
  # An exact match, not a substring one: v1.0.0-rc.1 is not the pin v1.0.0.
  plan plan-rc "$CSV-rc.1"
  sub_status '{"currentCSV":"'"$CSV"'-rc.1","installPlanRef":{"name":"plan-rc"}}'
  run run_job_from "job/$CSV-approver" approver-run
  assert_failure
  assert_output --partial "ERROR (pinPolicy=strict)"
  assert_equal "$(approved plan-rc)" false
}

@test "control: with the pin installed, a pending upgrade InstallPlan stays unapproved" {
  plan plan-upgrade demo-operator.v1.1.0
  sub_status '{"installedCSV":"'"$CSV"'","currentCSV":"demo-operator.v1.1.0","installPlanRef":{"name":"plan-upgrade"}}'
  run_job_from "job/$CSV-approver" approver-run
  assert_equal "$(approved plan-upgrade)" false
}

@test "OLM installs the operator once its InstallPlan is approved" {
  openshift_only "needs OLM and a CatalogSource that serves the operator; the stand-ins only hold objects"
  fail "not written yet: no OpenShift run of this harness exists"
}
