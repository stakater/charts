#!/usr/bin/env bash
# Run .github/scripts/chart-test/run.sh for each chart on one throwaway kind cluster:
#   .github/scripts/chart-test/kind.sh <chart>...
#
# Creates the cluster (node image pinned in tools.env), runs every chart's
# install test on it in turn, and deletes the cluster, pass or fail. Needs
# kind, kubectl, helm, jq and docker. Kind approximates Kubernetes with Pod
# Security; it is not OpenShift. Adapted from stakater/hardened-images
# scripts/smoke-kind.sh.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
[ "$#" -gt 0 ] || {
  echo "usage: kind.sh <chart>..." >&2
  exit 1
}
command -v kind >/dev/null || {
  echo "kind.sh: kind is required" >&2
  exit 1
}
node_image=${KIND_NODE_IMAGE:-$(sed -n 's/^KIND_NODE_IMAGE=//p' "$HERE/tools.env")}
CLUSTER=${CHART_TEST_CLUSTER:-charts-chart-test}

KUBECONFIG=$(mktemp)
export KUBECONFIG
# shellcheck disable=SC2329 # run by the trap
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  rm -f "$KUBECONFIG"
}
trap cleanup EXIT
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
kind create cluster --name "$CLUSTER" --image "$node_image" --wait 120s >&2

rc=0
for chart in "$@"; do
  "$HERE/run.sh" "$chart" || rc=1
done
exit "$rc"
