# Fixture provenance

**Captured 2026-11-26** from a **kind lab** (`kind` v1.36.1 node, cert-manager v1.19.2)
running the full MTO suite, source-built images (procedure: `../METRICS-CAPTURE.md`,
mechanics: `../capture.sh` — in-cluster curl pod, temporary SA bound to a
`GET /metrics` ClusterRole, both removed after).

| fixture | component | source build |
| --- | --- | --- |
| `tenant/namespace/quota-intconfig/pilot/webhook/db-controller/extensions-argocd-metrics.txt` | tenant-operator, all 7 deployments (kustomize `config/default`, `PLATFORM_TYPE=Kubernetes`) | main @ `9a36e81d` (v1.10.x line) |
| `finops-operator-metrics.txt` | finops-operator manager | branch build of the CostJob state gauges (pre-release) |
| `hibernation-operator-metrics.txt` | hibernation-operator manager | branch build of the supervisor state gauges (pre-release) |
| `template-operator-metrics.txt` | template-operator-v2 manager | branch build of the TemplateInstance state gauges (pre-release) |

**Labels renamed after the capture.** Before the three gauge changes merged, each
renamed the object's namespace label, because the scrape sets `namespace` to the
operator's namespace. The fixtures keep the labels as captured; the rules, the
dashboard and `tests/unit/` use the merged names, read from each operator's
`docs/metrics.md` and `localmetrics` package on main:

| family prefix | captured label | merged label |
| --- | --- | --- |
| `finops_costjob_*` | `namespace` | `costjob_namespace` |
| `hibernation_supervisor_*` | `namespace` | `supervisor_namespace` |
| `template_operator_instance_*` | `instance`, `namespace` | `templateinstance`, `templateinstance_namespace` |

finops-operator also added `finops_costjob_interval_seconds` (every CostJob's
schedule, in seconds) after this capture; it is in the documented allowlist.

Cluster state at capture: one Tenant + Quota (admitted through the live webhook), two
CostJobs at 1m interval — `daily-scraping-job` **Failed** (OpenCost absent: the
one-hot shows `status="Failed" 1`) and `subscription-scraping-job` **never executed**
(all-zero one-hot) — a ClusterResourceSupervisor + ResourceSupervisor (Ready,
schedules pending), and two TemplateInstances **Failed/NamespaceNotPermitted**. No
CostJob had ever succeeded, so `finops_costjob_last_successful_execution_timestamp_seconds`
is deliberately absent (lazy — documented allowlist).

Scrape-surface findings recorded in the roadmap (structural facts): plain-HTTP
metrics in the cert-less kustomize layout, no metrics on the hibernation webhook pod,
`PLATFORM_TYPE` crash on vanilla k8s, finops `OPERATOR_IMAGE` placeholder.

**Pending before release:** a read-only comparison capture on a real OpenShift
cluster (OperatorHub/Helm layout: TLS scheme, Service/port names, label parity).
