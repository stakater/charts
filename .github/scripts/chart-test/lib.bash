# Helpers for a chart's bats tests (<chart>/tests/bats/*.bats). Load it first:
#   load "$CHART_TEST_LIB"
# .github/scripts/chart-test/run.sh sets, for every test:
#   CHART, CHART_DIR, TEST_NAMESPACE (fresh, the chart is installed in it),
#   RELEASE, IS_OPENSHIFT (true|false), UBI_MINIMAL_IMAGE, CLI_STANDIN_IMAGE.
# Uses only kubectl and jq. Adapted from stakater/hardened-images
# scripts/functional-lib.sh (eventually, client_pod).
# shellcheck shell=bash

bats_load_library bats-support
bats_load_library bats-assert

NS=${TEST_NAMESPACE:?run the tests with .github/scripts/chart-test/run.sh}

# openshift_only <what>: skip this case off OpenShift, saying what it needs.
# A skip is reported as a skip ("ok ... # skip"), never as a pass.
openshift_only() {
  [ "$IS_OPENSHIFT" = true ] || skip "OpenShift only, not on kind: $1"
}

# kind_only <why>: skip this case on OpenShift, saying why (usually: it drives
# by hand a status that a real operator, such as OLM, owns there).
kind_only() {
  [ "$IS_OPENSHIFT" != true ] || skip "kind only, not on OpenShift: $1"
}

# eventually <seconds> <command...>: run the command every two seconds until it
# succeeds, for at most <seconds>. Returns the command's last status.
eventually() {
  local deadline=$(($(date +%s) + $1)) rc=0
  shift
  while :; do
    if "$@"; then return 0; else rc=$?; fi
    [ "$(date +%s)" -lt "$deadline" ] || return "$rc"
    sleep 2
  done
}

# fixture_pod <name> <container name> <shell command> [label=value]...
# A pod for the test to act on, in the test namespace, allowed under
# restricted pod security. UBI minimal, PATH starting with /tmp/bin (a test
# may put stand-in commands there). Replaces a pod of the same name.
fixture_pod() {
  local name=$1 container=$2 cmd=$3 labels='{"chart-test.stakater.com/fixture":"true"}' l
  shift 3
  for l in "$@"; do
    labels=$(jq -c --arg k "${l%%=*}" --arg v "${l#*=}" '. + {($k): $v}' <<<"$labels")
  done
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true >/dev/null
  jq -n --arg name "$name" --arg c "$container" --arg cmd "$cmd" --arg image "$UBI_MINIMAL_IMAGE" --argjson labels "$labels" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: $labels },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 1,
      securityContext: { runAsNonRoot: true, runAsUser: 1001, seccompProfile: { type: "RuntimeDefault" } },
      containers: [ {
        name: $c, image: $image, command: [ "sh", "-c", $cmd ],
        env: [ { name: "PATH", value: "/tmp/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" } ],
        securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } }
      } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null
}

# pod_phase <name>: the pod's phase, or Gone.
pod_phase() {
  kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null || echo Gone
}

# pod_phase_is <name> <phase>
pod_phase_is() {
  [ "$(pod_phase "$1")" = "$2" ]
}

# wait_pod_phase <name> <phase> [seconds]
wait_pod_phase() {
  eventually "${3:-120}" pod_phase_is "$1" "$2"
}

# runnable_image <image>: the image to run here. Off OpenShift, an OpenShift
# CLI image cannot be pulled (registry.redhat.io needs a Red Hat login; the
# in-cluster registry does not exist), so CLI_STANDIN_IMAGE, which has bash,
# oc and kubectl, runs the chart's script instead. Any other image is kept.
runnable_image() {
  if [ "$IS_OPENSHIFT" != true ] && [[ "$1" =~ ^(registry\.redhat\.io/|image-registry\.openshift-image-registry\.svc) ]]; then
    echo "$CLI_STANDIN_IMAGE"
  else
    echo "$1"
  fi
}

# run_job_from <cronjob|job>/<name> <new job name> [timeout seconds, default 180]
# Run the chart's own Job spec (from its CronJob, or its Job) as a new Job:
# the chart's script, service account and RBAC, with no retry (a failure is a
# failure). Images are passed through runnable_image. Returns 0 if the Job
# succeeded; otherwise prints its log and returns 1.
run_job_from() {
  local src=$1 name=$2 timeout=${3:-180} json images img deadline s f
  json=$(kubectl -n "$NS" get "$src" -o json) || return 1
  images=$(jq -r '(if .kind == "CronJob" then .spec.jobTemplate.spec else .spec end).template.spec
    | [(.containers // [])[], (.initContainers // [])[]] | .[].image' <<<"$json" | sort -u)
  local swap='{}'
  for img in $images; do
    if [ "$(runnable_image "$img")" != "$img" ]; then
      swap=$(jq -c --arg from "$img" --arg to "$(runnable_image "$img")" '. + {($from): $to}' <<<"$swap")
      echo "# $img cannot be pulled off OpenShift; the chart's script runs in $(runnable_image "$img")" >&3
    fi
  done
  kubectl -n "$NS" delete job "$name" --ignore-not-found --wait=true --cascade=foreground >/dev/null
  jq --arg name "$name" --argjson swap "$swap" '
    (if .kind == "CronJob" then .spec.jobTemplate.spec else .spec end) as $spec
    | { apiVersion: "batch/v1", kind: "Job",
        metadata: { name: $name, labels: { "chart-test.stakater.com/copy-of": .metadata.name } },
        spec: ($spec | del(.selector, .manualSelector, .ttlSecondsAfterFinished)
          | .backoffLimit = 0
          | .template.metadata.labels |= ((. // {}) | with_entries(select(.key | test("controller-uid|job-name") | not)))
          | .template.spec.restartPolicy = "Never"
          | .template.spec |= (
              (.containers |= map(.image = ($swap[.image] // .image)))
              | if .initContainers then .initContainers |= map(.image = ($swap[.image] // .image)) else . end)) }' \
    <<<"$json" | kubectl -n "$NS" create -f - >/dev/null || return 1
  deadline=$(($(date +%s) + timeout))
  while :; do
    s=$(kubectl -n "$NS" get job "$name" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)
    f=$(kubectl -n "$NS" get job "$name" -o jsonpath='{.status.failed}' 2>/dev/null || true)
    [ "${s:-0}" -ge 1 ] && return 0
    if [ "${f:-0}" -ge 1 ] || [ "$(date +%s)" -ge "$deadline" ]; then
      echo "job $name (from $src) did not succeed (failed=${f:-0}, timeout ${timeout}s); its log:" >&2
      job_log "$name" >&2
      kubectl -n "$NS" get pods -l "job-name=$name" -o wide >&2 || true
      return 1
    fi
    sleep 2
  done
}

# job_log <job name>: the log of the Job's pod, every container.
job_log() {
  kubectl -n "$NS" logs "job/$1" --all-containers --tail=200 2>&1 || true
}
