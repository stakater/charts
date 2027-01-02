# harbor-observability tests

**The problem these tests exist to solve:** a Prometheus alert that selects a label value
Harbor no longer emits **renders, lints, parses, passes `promtool check rules`, and passes a
unit test written beside it** — while matching no production series, forever, with nothing
anywhere reporting a fault. Every selector in this chart is pinned to one Harbor release, so
the tests have to fail loudly when that pinning goes stale.

Tracked in the internal backlog.

## Run them

```bash
./tests/validate.sh            # the gate: ~10 layers, fully offline, seconds
./tests/check_metrics_selftest.sh   # proves the metric gate rejects wrong label values
./tests/validate_selftest.sh  # proves the WHOLE gate rejects 16 plausible mistakes (~2 min)
./tests/generate-allowlist.sh # regenerate the derived allowlists from the fixtures

# and the one that needs a cluster — see e2e/README.md
SKIP_STACK=1 HARBOR_NS=harbor HARBOR_RELEASE=ct-harbor ./tests/e2e/run.sh
```

`promtool` and `kubeconform` run from a local binary if present, else via Docker. No cluster
and no network are needed.

## The layers, and what each one would otherwise let through

| # | Layer | Catches |
|---|-------|---------|
| 1 | `helm lint` + `template` (defaults **and** everything enabled) | Broken templating; a toggle that only works in one combination |
| 2 | **Staleness:** allowlists match `fixtures/` | Someone hand-editing an allowlist to make a rule pass |
| 3 | **Staleness:** captured `harbor_version` matches `Chart.yaml` `appVersion` | A Harbor bump that silently invalidates every selector |
| 4 | `promtool check rules` | PromQL that does not parse |
| 5 | `promtool test rules` | An alert whose arithmetic is wrong. Every alert is asserted to fire on its failure and to stay quiet before its `for`; a subset is also asserted to **resolve** (see below) |
| 5b | Every shipped alert has a unit test | A rule added without a test; the suite would still pass |
| 6 | **Metric reality:** every metric name *and label value* is captured or cited | `status="failed"`, `driver="s3"`, `method="GET"` on the registry — the silent no-ops |
| 6b | The metric gate's own self-check | A gate that has regressed into passing everything |
| 7 | Alert hygiene | No `for`; a 4xx error-rate selector; a ratio with no volume floor; `rate()` on a gauge; a join missing `namespace` |
| 8 | Dashboard JSON, panel ids, panel PromQL, datasource binding | A panel bound to no datasource — Grafana picks one, and on a cluster with two Prometheus datasources that is a coin flip |
| 9 | `instanceSelector` override **replaces** the default | `matchLabels` is an AND and a MAP: a merged override matches no Grafana, the dashboard is never imported, and nothing errors |
| 10 | `kubeconform -strict`, **no** `-ignore-missing-schemas` | A new kind shipped with no vendored schema, so nothing validates it |

Layers 4, 5, 7 and 8 report "nothing to check" while `docs/roadmap.md`'s stories are still
Draft and no rules exist. That is expected — and it is why `validate_selftest.sh` exists.

## Resolution is only partly tested — read this before trusting "green"

Every alert has a firing assertion and a quiet-before-`for` assertion. Only
`HarborComponentDown`, `HarborPullErrorRate` and `HarborUnreachable` are additionally
asserted to **resolve** once the condition clears.

That matters: a rule mutated to latch — `… or on() vector(1)`, `max_over_time(...)` — would
still pass for the other 21. Earlier versions of this file and of `validate.sh` claimed
"every alert fires AND resolves", which was simply untrue; the claim has been corrected
rather than the gap papered over. Extending resolution coverage to all 24 is tracked in the
internal backlog.

## Why there are two self-tests

`validate.sh` currently passes on a chart with **no rules**, i.e. *vacuously*. A gate nobody
has watched fail proves nothing, which is the same criticism the roadmap makes of the
upstream mixin. So:

- **`check_metrics_selftest.sh`** (15 cases) drives `check_metrics.py` directly and asserts it
  **rejects** `status="failed"`, `status="Error"`, `driver="s3"`, `action="getcontent"`,
  registry `method="GET"`, a typo'd `component=~"trivvy|portl"`, and a label that does not
  exist on its metric — while **accepting** the correct forms and Prometheus's own
  scrape-time labels (`job`, `namespace`).
- **`validate_selftest.sh`** (16 cases) copies the whole chart, breaks one thing at a time in
  a way a careless human would plausibly ship, and asserts `validate.sh` goes **red** for
  each. It starts with a **control** — the chart as committed must pass — because without
  that every red below it is meaningless.

**If you add a guard to `validate.sh`, add its mutation to `validate_selftest.sh`, or the
guard is untested.**

## Ground truth

| File | Role |
|---|---|
| `fixtures/*-metrics.txt` | Real `/metrics` from a live Harbor 2.16.0, 4 endpoints. **The** ground truth. |
| `fixtures/README.md` | Provenance: what was running, how it deviated, how Harbor was exercised, every observed label value, and three corrections to Harbor's published docs. Read it before trusting a number. |
| `metrics-allowlist.captured.txt` | 92 metric names. **Derived** — regenerate, never edit. |
| `label-values.captured.txt` | 468 `(metric, label, value)` triples. **Derived** — regenerate, never edit. |
| `metrics-allowlist.documented.txt` | Metrics from another exporter (`up`, kube-state-metrics), each with a citation. Hand-maintained. |
| `label-values.documented.txt` | Label values absent from the capture because the code path did not run, each with a **source citation**. Hand-maintained. |

## The two values that are cited, not witnessed

Allowed only because the citation is to Harbor's source at the exact tag:

- `harbor_jobservice_task_total{status="fail"}` and `{status="stop"}` — from
  `src/jobservice/runner/redis.go` lines 128/147/154 at `v2.16.0`. Nothing failed during the
  capture, and a failure could not be forced on kind.
- `registry_http_requests_total{code="5.."}` — nothing 5xx'd on the registry during the
  capture; the `code` label itself is captured.

**A citation makes the selector correct. Only a real failure proves the rule.** Witnessing
these is still NOT done even by the e2e, which does not produce a real 5xx or a real failed
job: that needs a second Harbor to replicate to, or a fault injector in front of the
registry. What the e2e does cover is
core and registry scaled to zero and Trivy down, asserting the right alerts fire at the
right severity and resolve. Synthetic `promtool` series turn green regardless — which is the
whole reason the e2e is not optional.

## The e2e — and why the offline layers are not enough

`tests/e2e/run.sh` installs this chart against a **real Harbor** with a **real Prometheus**,
asserts every target is up and every selector matches live series, then breaks things and
watches alerts fire and resolve. See [`e2e/README.md`](e2e/README.md).

**It earned its place immediately.** Four defects passed every layer above and were found
only by running it:

- **A total core outage raised no critical alert.** Harbor's exporter polls component health
  *through the core*, so scaling the core to zero removed all eight `harbor_up` series —
  `HarborComponentDown` had nothing to match. `HarborPartUnreachable` exists because of this.
- **Two alerts were silent on their own worst case**: `sum(increase(...)) == 0` over an
  absent series is an empty vector, not 0 — and the unit test beside each rule injected the
  very series whose absence was the bug.
- **The headline SLI panel read "No data"** on a healthy registry with live traffic.
- **A green "No data"** on the probe stat, inviting a reader to take silence for health.

The offline gate proves a selector refers to something that **exists in a file**. Only the
e2e proves it **matches a series when the alert needs it**. Neither replaces the other.

## Still to build (tracked separately)

- `tests/unit/rules.test.yaml` entries, one per approved story, **written before the rule**.
- `tests/DEPLOY-VALIDATION.md` and a dated report in `tests/reports/`, read-only against a
  real cluster, before any release.
