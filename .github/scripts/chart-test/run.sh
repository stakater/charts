#!/usr/bin/env bash
# Install one chart from this checkout and run its bats tests:
#   .github/scripts/chart-test/run.sh <chart>        # against the current kubeconfig
#   .github/scripts/chart-test/kind.sh <chart>...    # the same on a throwaway kind cluster
#
# <chart> is a top-level directory with Chart.yaml and tests/bats/*.bats.
# Steps, each one a pass/fail line:
#   1. note every cluster-scoped object, to find leftovers at the end;
#   2. on a cluster that is not OpenShift, create tests/bats/kind-fixtures/*.yaml
#      (stand-in CRDs for APIs only OpenShift has). `create`, not `apply`: a
#      stand-in must never overwrite a real API;
#   3. create a fresh namespace that enforces Pod Security "restricted"
#      (or the level tests/bats/harness.env declares, with its reason);
#   4. helm install the chart with tests/bats/values.yaml, and wait;
#   5. run tests/bats/*.bats, twice: a test that passes only on a clean
#      namespace cannot tell a broken chart from its own leftovers;
#   6. uninstall, delete the namespace and the fixtures;
#   7. fail if any cluster-scoped object is left that was not there before.
#
# tests/bats/harness.env (optional, sourced) may set:
#   POD_SECURITY  restricted (default), baseline or privileged. Anything below
#                 restricted needs a comment there saying why.
#   NAMESPACE     a fixed namespace name, for a chart whose scripts hard-code
#                 one. It must not exist yet: the namespace is always fresh.
#   RELEASE       the release name (default: the chart's directory name).
#   ONLY          space-separated templates (templates/x.yaml): render only
#                 these and apply them, for a chart whose full install needs a
#                 platform kind does not have. Say so in a comment.
#
# Copied from Stakater's internal chart catalog's install-test harness and
# adapted to this repository's layout (a chart is a top-level directory, not
# <chart>/helm/). That harness is adapted from stakater/hardened-images
# scripts/smoke-test.sh (fresh namespace,
# restricted pod security, run-twice rule) and scripts/bats.sh (bats from a
# pinned image). Runs on bash 3.2 (macOS) and bash 5 (CI).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
# tools.env: KEY=value lines; the environment wins over the file.
while IFS='=' read -r key value; do
  case "$key" in '' | \#*) continue ;; esac
  [ -n "${!key:-}" ] || export "$key=$value"
done <"$HERE/tools.env"
ENGINE=${ENGINE:-docker}

CHART=${1:?usage: run.sh <chart directory>}
CHART=${CHART%/}
CHART=${CHART#./}
CHART_DIR="$ROOT/$CHART"
TESTS="$CHART_DIR/tests/bats"
[ -f "$CHART_DIR/Chart.yaml" ] || {
  echo "run.sh: $CHART/Chart.yaml not found" >&2
  exit 1
}
compgen -G "$TESTS/*.bats" >/dev/null || {
  echo "run.sh: no $CHART/tests/bats/*.bats: nothing to test" >&2
  exit 1
}
for tool in kubectl helm jq "$ENGINE"; do
  command -v "$tool" >/dev/null || {
    echo "run.sh: $tool is required" >&2
    exit 1
  }
done

POD_SECURITY=restricted NAMESPACE="" RELEASE="" ONLY=""
if [ -f "$TESTS/harness.env" ]; then
  # shellcheck disable=SC1091 # per chart
  . "$TESTS/harness.env"
fi
case "$POD_SECURITY" in restricted | baseline | privileged) ;; *)
  echo "run.sh: $CHART/tests/bats/harness.env: POD_SECURITY must be restricted, baseline or privileged" >&2
  exit 1
  ;;
esac
RELEASE=${RELEASE:-$CHART}
NS=${NAMESPACE:-ct-$(printf '%s' "$CHART" | cut -c1-40)-$(date +%s)}
VALUES=()
[ -f "$TESTS/values.yaml" ] && VALUES=(-f "$TESTS/values.yaml")
IS_OPENSHIFT=false
[ -n "$(kubectl api-resources --api-group=config.openshift.io -o name 2>/dev/null || true)" ] && IS_OPENSHIFT=true
WORK=$(mktemp -d)

# Cluster-scoped objects, one "kind/name" per line. Left out: what the cluster
# itself makes and removes (nodes, CSRs, API services of CRDs, Service IPs).
cluster_objects() {
  local kinds
  kinds=$(kubectl api-resources --namespaced=false --verbs=list -o name 2>/dev/null |
    grep -vE '^(nodes|componentstatuses|certificatesigningrequests\..*|csinodes\..*|apiservices\..*|ipaddresses\..*|servicecidrs\..*|volumeattachments\..*)$' |
    paste -sd, -)
  kubectl get "$kinds" -o name 2>/dev/null | sort || true
}

diagnose() {
  {
    echo "--- objects in $NS"
    kubectl -n "$NS" get all 2>&1 || true
    echo "--- events in $NS"
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -n 25 || true
  } >&2
}

torn_down=false
teardown() {
  [ "$torn_down" = false ] || return 0
  torn_down=true
  if [ -n "$ONLY" ]; then
    if [ -s "$WORK/rendered.yaml" ]; then
      kubectl -n "$NS" delete -f "$WORK/rendered.yaml" --ignore-not-found --wait=true >/dev/null 2>&1 || true
    fi
  else
    helm uninstall "$RELEASE" -n "$NS" --wait --timeout 3m >/dev/null 2>&1 || true
  fi
  kubectl delete namespace "$NS" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
  if [ "$IS_OPENSHIFT" = false ] && [ -d "$TESTS/kind-fixtures" ]; then
    kubectl delete -f "$TESTS/kind-fixtures/" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  fi
  return 0
}
trap 'teardown || true; rm -rf "$WORK"' EXIT

fail() {
  echo "FAIL - $1" >&2
  diagnose
  exit 1
}

echo "--- $CHART: install test on $(kubectl config current-context 2>/dev/null || echo 'the current cluster') (OpenShift: $IS_OPENSHIFT)"
cluster_objects >"$WORK/before"

if [ "$IS_OPENSHIFT" = false ] && compgen -G "$TESTS/kind-fixtures/*.yaml" >/dev/null; then
  kubectl create -f "$TESTS/kind-fixtures/" >/dev/null ||
    fail "could not create $CHART/tests/bats/kind-fixtures (does one already exist on this cluster?)"
  kubectl wait --for=condition=Established crd --all --timeout=60s >/dev/null ||
    fail "the stand-in CRDs in $CHART/tests/bats/kind-fixtures did not become established"
  echo "ok   - kind fixtures created (stand-ins for APIs this cluster lacks)"
fi

if kubectl get namespace "$NS" >/dev/null 2>&1; then
  fail "namespace $NS already exists; the test needs a fresh one"
fi
kubectl create namespace "$NS" >/dev/null || fail "could not create namespace $NS"
kubectl label namespace "$NS" --overwrite >/dev/null \
  pod-security.kubernetes.io/enforce="$POD_SECURITY" pod-security.kubernetes.io/enforce-version=latest \
  pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/audit=restricted ||
  fail "could not label namespace $NS for pod security"
# A pod created before the namespace has its default service account is refused.
deadline=$(($(date +%s) + 60))
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "namespace $NS did not get its default service account within 60s"
  sleep 1
done
if [ "$POD_SECURITY" = restricted ]; then
  echo "ok   - namespace $NS enforces restricted pod security"
else
  echo "ok   - namespace $NS enforces $POD_SECURITY pod security, warns at restricted (harness.env says why)"
fi

if grep -q '^dependencies:' "$CHART_DIR/Chart.yaml"; then
  helm dependency build "$CHART_DIR" >"$WORK/deps.log" 2>&1 || {
    cat "$WORK/deps.log" >&2
    fail "helm dependency build failed"
  }
fi
if [ -n "$ONLY" ]; then
  only=()
  for t in $ONLY; do only+=(--show-only "$t"); done
  helm template "$RELEASE" "$CHART_DIR" -n "$NS" ${VALUES[@]+"${VALUES[@]}"} "${only[@]}" >"$WORK/rendered.yaml" ||
    fail "helm template failed"
  kubectl -n "$NS" apply -f "$WORK/rendered.yaml" >/dev/null || fail "the cluster rejected the rendered templates ($ONLY)"
  echo "ok   - rendered and applied only $ONLY (harness.env says why)"
else
  helm install "$RELEASE" "$CHART_DIR" -n "$NS" ${VALUES[@]+"${VALUES[@]}"} --wait --timeout 5m >"$WORK/install.log" 2>&1 || {
    cat "$WORK/install.log" >&2
    fail "helm install failed"
  }
  echo "ok   - helm install $RELEASE, and its workloads are ready"
fi

# bats and its libraries come out of BATS_IMAGE once, into a cache keyed by digest.
digest=${BATS_IMAGE##*@sha256:}
cache="${XDG_CACHE_HOME:-$HOME/.cache}/charts-chart-test/bats/$digest"
if [ ! -x "$cache/opt/bats/bin/bats" ]; then
  rm -rf "$cache" && mkdir -p "$cache/opt" "$cache/lib"
  cid=$("$ENGINE" create "$BATS_IMAGE") || fail "could not get $BATS_IMAGE"
  if ! { "$ENGINE" cp "$cid:/opt/bats" "$cache/opt/" >/dev/null && "$ENGINE" cp "$cid:/usr/lib/bats/." "$cache/lib/" >/dev/null; }; then
    "$ENGINE" rm "$cid" >/dev/null 2>&1 || true
    fail "could not copy bats out of $BATS_IMAGE"
  fi
  "$ENGINE" rm "$cid" >/dev/null
fi

for run in 1 2; do
  echo "--- bats, run $run of 2"
  if ! CHART="$CHART" CHART_DIR="$CHART_DIR" TEST_NAMESPACE="$NS" RELEASE="$RELEASE" IS_OPENSHIFT="$IS_OPENSHIFT" \
    CHART_TEST_LIB="$HERE/lib.bash" UBI_MINIMAL_IMAGE="$UBI_MINIMAL_IMAGE" CLI_STANDIN_IMAGE="$CLI_STANDIN_IMAGE" \
    BATS_LIB_PATH="$cache/lib" "$cache/opt/bats/bin/bats" --formatter tap "$TESTS"; then
    if [ "$run" = 1 ]; then
      fail "the chart's bats tests failed"
    fi
    fail "the chart's bats tests passed once but not a second time: they depend on a clean namespace"
  fi
done
echo "ok   - the bats tests pass twice"

teardown
deadline=$(($(date +%s) + 90))
while :; do
  cluster_objects >"$WORK/after"
  left=$(comm -13 "$WORK/before" "$WORK/after")
  [ -n "$left" ] || break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    printf '%s\n' "$left" | sed 's/^/       /' >&2
    echo "FAIL - cluster-scoped objects are left after uninstall (above): the chart or its test does not clean up" >&2
    exit 1
  fi
  sleep 3
done
echo "ok   - uninstalled; no cluster-scoped object left behind"
echo "chart-test: $CHART passes"
