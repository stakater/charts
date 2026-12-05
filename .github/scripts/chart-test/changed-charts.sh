#!/usr/bin/env bash
# The charts whose install test a change needs, as a JSON array:
#   .github/scripts/chart-test/changed-charts.sh <base commit> <head commit>
#
# A chart is a top-level directory with Chart.yaml and tests/bats/*.bats.
# It is listed when the change touches anything in its directory. A change to
# the harness itself (.github/scripts/chart-test/, the workflow) lists every chart that
# has tests. Charts without tests/bats are not install-tested yet: on kind most
# would fail for want of OpenShift APIs, not for anything in the change.
# shortcut: a simple diff of directories, enough while charts are one top-level directory each.
set -euo pipefail

BASE=${1:?usage: changed-charts.sh <base> <head>}
HEAD=${2:?usage: changed-charts.sh <base> <head>}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"

files=$(git diff --name-only "$BASE" "$HEAD")
if grep -qE '^(\.github/scripts/chart-test/|\.github/workflows/chart_install_test\.yaml$)' <<<"$files"; then
  dirs=$(find . -mindepth 1 -maxdepth 1 -type d ! -name '.*' | sed 's#^\./##')
else
  dirs=$(cut -d/ -f1 <<<"$files" | sort -u)
fi
for d in $dirs; do
  if [ -f "$d/Chart.yaml" ] && compgen -G "$d/tests/bats/*.bats" >/dev/null; then echo "$d"; fi
done | jq -R . | jq -cs .
