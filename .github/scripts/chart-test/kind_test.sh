#!/usr/bin/env bash
# Tests kind.sh's cluster lifecycle with a fake kind: a unique name
# per run, never deleting a cluster this run did not create.
#   .github/scripts/chart-test/kind_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
fails=0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A copy of kind.sh with a run.sh stub, and a fake kind that logs its calls and
# keeps its clusters in a file. FAKE_CREATE_FAIL=1 makes create fail.
mkdir -p "$work/bin" "$work/h"
cp "$HERE/kind.sh" "$HERE/tools.env" "$work/h/"
# shellcheck disable=SC2016 # expanded by the stub, not here
printf '#!/usr/bin/env bash\nexit "${FAKE_RUN_RC:-0}"\n' >"$work/h/run.sh"
cat >"$work/bin/kind" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LOG"
case "$1 $2" in
"get clusters") cat "$FAKE_CLUSTERS" ;;
"create cluster")
  [ -z "${FAKE_CREATE_FAIL:-}" ] || exit 1
  echo "$4" >>"$FAKE_CLUSTERS" ;;
"delete cluster") grep -vxF "$4" "$FAKE_CLUSTERS" >"$FAKE_CLUSTERS.new" || true; mv "$FAKE_CLUSTERS.new" "$FAKE_CLUSTERS" ;;
esac
FAKE
chmod +x "$work/bin/kind" "$work/h/run.sh"
export PATH="$work/bin:$PATH" FAKE_LOG="$work/log" FAKE_CLUSTERS="$work/clusters"

# run <expected status> <description> [env...]: runs kind.sh my-Chart.
run() {
  local want=$1 what=$2 got=0
  shift 2
  : >"$FAKE_LOG"
  env "$@" "$work/h/kind.sh" charts/my-Chart >/dev/null 2>"$work/err" || got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL: $what: exit $got, want $want"; cat "$work/err"; fails=$((fails + 1))
  fi
}
check() { # check <description> <command...>
  local what=$1
  shift
  if ! "$@"; then echo "FAIL: $what"; fails=$((fails + 1)); fi
}

echo other-run >"$FAKE_CLUSTERS"
run 0 "a passing run"
name=$(sed -n 's/^create cluster --name \([^ ]*\).*/\1/p' "$FAKE_LOG")
check "default name is ct-<chart>-<random>" grep -qE '^ct-my-chart-[0-9a-f]{6}$' <<<"$name"
check "deletes the cluster it created" grep -qxF "delete cluster --name $name" "$FAKE_LOG"
check "leaves another run's cluster" grep -qxF other-run "$FAKE_CLUSTERS"
run 0 "a second run"
check "two runs get different names" bash -c '! grep -q "create cluster --name $1 " "$2"' _ "$name" "$FAKE_LOG"

run 1 "a failing chart" FAKE_RUN_RC=1
check "a failing chart still deletes its cluster" grep -q '^delete cluster --name ct-my-chart-' "$FAKE_LOG"

run 1 "a name that exists" CHART_TEST_CLUSTER=other-run
check "never deletes an existing cluster" bash -c '! grep -q "^delete" "$1"' _ "$FAKE_LOG"
check "never creates over an existing cluster" bash -c '! grep -q "^create" "$1"' _ "$FAKE_LOG"
check "the existing cluster survives" grep -qxF other-run "$FAKE_CLUSTERS"

run 1 "a create that fails" CHART_TEST_CLUSTER=mine FAKE_CREATE_FAIL=1
check "a failed create deletes nothing" bash -c '! grep -q "^delete" "$1"' _ "$FAKE_LOG"

run 0 "the override" CHART_TEST_CLUSTER=mine
check "CHART_TEST_CLUSTER names the cluster" grep -qxF "delete cluster --name mine" "$FAKE_LOG"

if [ "$fails" -ne 0 ]; then
  echo "kind_test.sh: $fails failure(s)"
  exit 1
fi
echo "kind_test.sh: ok"
