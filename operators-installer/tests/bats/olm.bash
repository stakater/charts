# Shared by approve.bats and verify.bats: write what OLM would, on the
# stand-in APIs, for the operator in values.yaml.
# shellcheck shell=bash

CSV=demo-operator.v1.0.0
SUB=demo-operator

# wait_install_jobs: the Jobs the install started run against a Subscription
# nothing fills, so they fail at their deadline (values.yaml). Wait for that,
# so a test's result is the copy's doing, not theirs.
wait_install_jobs() {
  local job
  for job in "$CSV-approver" "$CSV-verifier" "$CSV-csv-verifier"; do
    kubectl -n "$NS" wait --for=condition=Failed "job/$job" --timeout=180s >/dev/null
  done
}

# sub_status <json>: replace the Subscription's status.
sub_status() {
  kubectl -n "$NS" patch "subscriptions.operators.coreos.com/$SUB" --type json \
    -p "[{\"op\":\"add\",\"path\":\"/status\",\"value\":$1}]" >/dev/null
}

# plan <name> <csv> [phase]: a fresh, unapproved InstallPlan for <csv>.
plan() {
  kubectl -n "$NS" delete "installplans.operators.coreos.com/$1" --ignore-not-found --wait=true >/dev/null
  kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: operators.coreos.com/v1alpha1
kind: InstallPlan
metadata: {name: $1}
spec: {approval: Manual, approved: false, clusterServiceVersionNames: [$2]}
status: {phase: ${3:-RequiresApproval}}
YAML
}

approved() {
  kubectl -n "$NS" get "installplans.operators.coreos.com/$1" -o jsonpath='{.spec.approved}'
}

# csv <name> <phase>: a fresh ClusterServiceVersion in <phase>.
csv() {
  kubectl -n "$NS" delete "clusterserviceversions.operators.coreos.com/$1" --ignore-not-found --wait=true >/dev/null
  kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: operators.coreos.com/v1alpha1
kind: ClusterServiceVersion
metadata: {name: $1}
spec: {displayName: $1}
status: {phase: $2}
YAML
}

# shellcheck disable=SC2034 # used by the .bats files
OLM_OWNS_STATUS="writes the Subscription status by hand; on OpenShift OLM owns it"
