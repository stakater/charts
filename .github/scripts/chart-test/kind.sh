#!/usr/bin/env bash
# Run .github/scripts/chart-test/run.sh for each chart on one throwaway kind cluster:
#   .github/scripts/chart-test/kind.sh <chart>...
#
# Creates the cluster (node image pinned in tools.env), runs every chart's
# install test on it in turn, and deletes the cluster, pass or fail. The
# cluster is named ct-<chart>-<random> so parallel runs never share one;
# CHART_TEST_CLUSTER overrides the name. It only ever deletes the cluster it
# created: if the name is already taken it fails rather than deleting it. Needs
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
# A kind name must be a DNS label once "-control-plane" is added: lower case,
# digits and dashes, short.
slug=$(basename "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' | cut -c1-30)
CLUSTER=${CHART_TEST_CLUSTER:-ct-$slug-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')}

KUBECONFIG=$(mktemp)
export KUBECONFIG
created=
# shellcheck disable=SC2329 # run by the trap
cleanup() {
  if [ -n "$created" ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; fi
  rm -f "$KUBECONFIG"
}
trap cleanup EXIT
if grep -qxF "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)"; then
  echo "kind.sh: a kind cluster named $CLUSTER already exists; not touching it (set CHART_TEST_CLUSTER to another name)" >&2
  exit 1
fi
# Marked created only once kind succeeds: a failed create (say, the name was
# taken in a race) must not delete a cluster another run owns. kind removes
# the nodes of a create that fails.
kind create cluster --name "$CLUSTER" --image "$node_image" --wait 120s >&2
created=1
echo "kind.sh: cluster $CLUSTER" >&2

rc=0
for chart in "$@"; do
  "$HERE/run.sh" "$chart" || rc=1
done
exit "$rc"
