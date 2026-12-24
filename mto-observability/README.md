# mto-observability

Observability for the **Multi Tenant Operator (MTO)**: Prometheus monitors +
`PrometheusRule` alerts + a Grafana dashboard, integrated with OpenShift
user-workload monitoring (UWM) and the grafana-operator.

> **Status: 🔨 built.** The chart ships headless scrape Services +
> ServiceMonitors + scraper RBAC for all four MTO operators, both alert tiers and
> the suite dashboard below,
> all behind a green [`tests/validate.sh`](tests/validate.sh). Like every chart in
> this repo, it is published when it merges. Still open: (1) a live metrics capture
> on OpenShift re-verifying the scrape surface
> ([`tests/METRICS-CAPTURE.md`](tests/METRICS-CAPTURE.md)) and (2) the remaining
> roadmap decisions. Tier 1 (finops cost-pipeline alerts,
> [`docs/finops-alerts.md`](docs/finops-alerts.md)) also needs operator
> releases carrying the state gauges. Scope is the **MTO suite of four operators** —
> tenant-operator, finops-operator (priority: silent cost-collection failure),
> hibernation-operator, template-operator-v2. MTO Console/Gateway are out of scope.

## Alerts (Tier 2 — rendered per enabled operator)

For each enabled operator (`<Op>` = TenantOperator / FinopsOperator /
HibernationOperator / TemplateOperator):

| Alert | Severity | Fires when |
| --- | --- | --- |
| `MTO<Op>Down` | critical | `up == 0`, the job is absent, or a pod restarted more than twice in 30m, for 5m (needs `prometheus.monitors.serviceMonitors.enabled`) |
| `MTO<Op>ReconcileErrors` | warning | a controller's reconcile error ratio > 10% over 15m |
| `MTO<Op>WorkqueueBacklog` | warning | a workqueue holds > 50 items for 15m |
| `MTO<Op>WebhookErrors` | warning | an admission webhook returns 5xx for 10m |
| `MTO<Op>WebhookLatencyHigh` | warning | webhook p99 latency > 1s for 10m |

## Alerts (Tier 1 — the finops cost pipeline)

Built on the `finops_costjob_*` gauges (needs a finops-operator release carrying
them, and `mto.operators.finops-operator.enabled`); the full spec and failure-shape
matrix live in
[`docs/finops-alerts.md`](docs/finops-alerts.md):

| Alert | Severity | Fires when |
| --- | --- | --- |
| `MTOCostDataStale` | critical | no successful collection for `intervals` (default 2) of the CostJob's own interval, for 10m — the headline alert |
| `MTOCostJobNeverSucceeded` | critical | a CostJob has never succeeded, `graceSeconds` (default 30m) after the first scheduled run it existed for |
| `MTOCostJobFailing` | warning | last execution ended `Failed`/`Error` for 10m |
| `MTOFinopsMetricsAbsent` | warning | no `finops_costjob` series scraped at all — the watchdog |

Thresholds are placeholders until a live baseline; every one is a value under
`prometheus.rules.mto.*` / `prometheus.rules.finops.*`. The finops rules group by the
CostJob (`costjob`, `costjob_namespace`, `type`) and bridge a gap of up to 10m after an
operator restart, so a restart neither resolves nor restarts them. Monitors default **off**;
enabling them creates one headless Service per controller deployment, one
ServiceMonitor per operator, and the scraper ServiceAccount/token bound to a
`GET /metrics` ClusterRole (the pods share no common label, and released operator
images do not declare the metrics port, so chart-shipped Services are the only
deterministic scrape).

## Live on the kind lab

The whole chart — monitors, 24 rules, dashboard — ran end-to-end on the capture
lab: 10/10 intended targets discovered, 8 up (two tenant components crash-loop on
missing optional CRDs there), and three alerts genuinely firing on real failures.

![MTO / Suite Overview](docs/img/dashboard-overview.png)

## Dashboard

One `GrafanaDashboard` CR, **MTO / Suite Overview** (folder from `grafana.folder`),
six sections: finops cost-pipeline freshness front and center (success age, failing /
never-succeeded counts, one-hot status, platform CronJob view), suite health
(up/leaders/certwatcher), reconciliation (rates, error ratio, workqueue, slowest
reconciles), admission webhooks (p99, codes), tenancy state (supervisor states and
next transitions, TemplateInstance phases/out-of-sync), and process/API saturation. Job labels are substituted from
`mto.operators.*.job`; gate on `grafana.dashboard.enabled`.

## Running only part of the suite

Each operator has its own switch: `mto.operators.<name>.enabled`. The defaults match
a default MTO install, which runs tenant-operator and hibernation-operator. MTO
deploys finops-operator only when the IntegrationConfig sets
`spec.components.showback: true`, and template-operator-v2 only when it sets
`spec.components.templateOperatorV2.mode: Managed`. Enable the matching entry when you
turn either on. Do not enable an operator the cluster does not run: its `Down` alert
pages, because the alert cannot tell an operator that is not installed from one that
is gone. A cluster running only finops-operator enables it and sets the other two to
`false`
([docs/examples/values-finops-only.yaml](docs/examples/values-finops-only.yaml)) and
gets exactly the finops scrape surface and its nine alerts — no dead targets, no
absent()-alerts for operators that are not installed. The shared dashboard's panels
for absent operators read "No data"; disable it via `grafana.dashboard.enabled` if
unwanted.

## Prerequisites (planned surface)

- OpenShift with **user-workload monitoring** enabled
- **grafana-operator** (dashboards as `GrafanaDashboard` CRs)
- MTO ≥ 1.10 with its metrics endpoint enabled (`--metrics-bind-address`, on by
  default in OperatorHub installs). The scraper authenticates with a token bound to a
  `GET /metrics` ClusterRole (the chart creates it).
- Operator builds that serve metrics as the defaults expect: every operator on https,
  template-operator-v2 with `--metrics-bind-address` in its shipped deployment, and
  hibernation-operator with metrics on its webhook deployment. For MTO releases from
  before these changes, see
  [MTO releases that serve plain http](#mto-releases-that-serve-plain-http).
- finops-operator with the CostJob state gauges, `finops_costjob_interval_seconds`
  included, for Tier 1.
- kube-controller-manager in UTC, the OpenShift default: `MTOCostJobNeverSucceeded`
  reads the CostJob CronJob schedules as UTC.

## MTO releases that serve plain http

The defaults expect tenant-operator and hibernation-operator builds that honor
`--metrics-secure`, and a hibernation-operator webhook deployment that serves metrics.
Releases up to tenant-operator 1.11.2 and hibernation-operator 0.1.104 do neither: both
operators serve plain http, and the hibernation webhook deployment serves no metrics.
With the defaults, their targets fail the TLS handshake (`server gave HTTP response to
HTTPS client`), the webhook target is refused, and `MTOTenantOperatorDown` and
`MTOHibernationOperatorDown` fire. On such a release, override both operators:

```yaml
mto:
  operators:
    tenant-operator:
      scheme: http
    hibernation-operator:
      scheme: http
      webhook: false     # no webhook target, so no webhook alerts
      components:        # a list: restate it without the webhook entry
        - name: manager
          selector:
            control-plane: hibernation-controller-manager
```

Remove the override when you upgrade to a release that serves https.

## Known limits

- `MTOCostJobNeverSucceeded` cannot tell a recreated CostJob from the old CostJob
  of the same name. The finops metrics carry no creation time. If the old CostJob
  had no success at some point in the past 25h, the new one keeps its age. Then
  the alert can fire, or stay firing, up to one interval before the new CostJob's
  first scheduled run (up to a day for a daily CostJob). The alert resolves at the
  first success.

## Development

```bash
helm template . -f values-local.yaml   # render check
./tests/validate.sh                    # full offline gate (meaningful once stories are built)
tilt up                                # live dev against the cluster in ../tilt-settings.json
tilt down -f Tiltfile-delete
```

Configuration tables, the alert table and the dashboard panel list are added here as
stories move to ✅ Done.
