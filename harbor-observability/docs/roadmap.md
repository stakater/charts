# Harbor Observability Roadmap

**Status:** 👍 **All stories approved** (owner, 2027-01-02) — built, see the status table
**Harbor version targeted:** 2.16.0 (`harbor_version="v2.16.0-e69b1bfa"`)
**Metric reality:** ✅ captured 2027-01-02 — `tests/fixtures/`, provenance in
`tests/fixtures/README.md`
**Chart monitored:** the Stakater hardened Harbor chart; also upstream `goharbor/harbor-helm`
**Owner:** Platform / SRE

---

## How to read this document

This roadmap is organized **by user story**. Each capability starts with what someone
operating Harbor actually needs, and *why*. The metric that answers it, how we judge
good-from-bad (SLI/SLO/SLA), the alert, and the dashboard panel all hang off that need.

Read each story as: **need → measurement → target → alert → dashboard.**

### Story lifecycle

📝 Draft → 👍 Approved → 🔨 In progress → ✅ Done

Approval is a **human gate.** No story is built before it is approved, and killing a weak
Draft is this method working, not a failure.

**All seventeen stories were approved by the owner on 2027-01-02**, together with the
decision to ship the outside-in probe in this chart (open question O9, below). Story 5.2
remains deferred because no metric for it exists — approval cannot conjure one.

### Metric tagging

- **[captured]** — present in `tests/fixtures/*.txt`, labels *and label values* verified.
- **[cited]** — the metric or label value is absent from the fixtures because the code path
  did not run. Listed in `tests/metrics-allowlist.documented.txt` or
  `tests/label-values.documented.txt` **with a source citation**, and enforced by the gate.
- **[absent]** — looked for and not found on 2.16.0. The story is deferred, rebuilt on a
  signal that exists, or recorded in the absent register below. **Never faked.**

> **Calibration note:** every numeric target here is a **placeholder** taken from a kind
> cluster running one replica of each part with three images in it. None may become a
> commitment before 2–4 weeks of live baseline from the instance it describes.

---

## The why, before any of it

Harbor is not just another workload we happen to run. Two things depend on it:

1. **Stakater's own registry** is the registry **customers pull Stakater's products from.**
   When it degrades, it is not Stakater's deployment that breaks — it is every customer's. A
   customer's node reboots, the kubelet cannot pull, and a pod that was healthy a minute ago
   is `ImagePullBackOff`. The blast radius of this one workload is *every cluster running
   anything of ours*.

2. **A customer who buys hardened images may run Harbor itself** as the product. Then the
   same registry is in *their* critical path, and this chart is what they get to watch it
   with.

So the on-call question this chart must answer, before any other, is:

> **Can people pull images right now, and if not, which part is at fault?**

Everything else is in service of that, or of the second promise a hardened registry makes:

> **The images in it are actually being scanned, by a scanner whose database is not stale.**

A registry that serves bytes quickly while silently failing every vulnerability scan is
selling a claim it cannot back. That is why Capability Area 5 exists and is not optional.

And a third promise, added after review, because the first two are worthless without it:

> **The monitoring is actually connected.** At stock defaults it is not — see Story 0.1.

### What makes this instance unusual, and why it changes the alerts

Four choices in the hardened chart shape what we must watch:

- **`storage.disableRedirect: true`** — blobs get no redirect to the object store; every byte
  of every pull flows **through the registry pods**. Two consequences, and the first draft
  drew only one: registry→S3 latency is directly in the pull path (story 4.1), **and** every
  pulled byte costs registry CPU, memory and network (story 2.4).
- **External database and cache** (an external PostgreSQL and cache) — so
  `harbor_up{component="database"}` and `{component="redis"}` watch *somebody else's*
  workload. They belong here anyway: a Harbor that cannot reach its database serves no pulls
  whoever's fault it is.
- **Trivy with `skipUpdate` available and an `emptyDir` database per replica** — for an
  air-gapped customer the vulnerability database is mirrored, not fetched, and every adapter
  restart throws its cache away. Staleness is a real operational state here.
- **`exporter.replicas: 1`** — every signal in Areas 2, 3, 4 and half of 5 comes from a
  **single pod** that the chart does not duplicate, while it runs two of everything else.
  Story 2.2 exists because of this.

---

## What running it changed

The sections below were written from a metric capture and then revised by two model reviews.
Then the chart was **installed against a live Harbor with a real Prometheus** — and four more
defects surfaced that every offline layer had passed:

1. **A total core outage raised no critical alert.** Story 2.1a above exists because of it.
2. **`HarborJobNoSuccess` and `HarborScansNotRunning` were silent on their own worst case.**
   `sum(increase(...)) == 0` over an **absent** series is an empty vector, not 0 — so a
   replication that had never succeeded, and scanning that had never been switched on, were
   both invisible. Fixed with `or vector(0)`; the unit test beside each rule had been
   injecting the very series whose absence was the bug.
3. **The headline "Pull success rate" panel read "No data"** on a healthy registry with live
   traffic, for the same empty-vector reason in the numerator.
4. **The probe stat rendered a green "No data"** when the probe was merely off, inviting a
   reader to take silence for health — the exact confusion story 2.2 exists to prevent.

The offline gate proves a selector refers to something that **exists in a file**. Only the
e2e proves it **matches a series when the alert needs it**. See `tests/e2e/README.md`.

## What the capture and the review changed

The first draft was written from Harbor's published metrics reference. A live capture, then
a review by two models, contradicted it repeatedly. Every correction below is a trap the next
person will otherwise walk into. Where a belief of mine was wrong, it says so.

### 1. The job-status label does not use Harbor's own status enum

`harbor_jobservice_task_total{status}` shows only `success` in the capture. Harbor's enum
(`src/jobservice/job/status.go`) defines `SuccessStatus = "Success"`, `ErrorStatus = "Error"`,
`StoppedStatus = "Stopped"` — capitalised, with `Error` not `fail`. **None of those is what
the metric emits.** From `src/jobservice/runner/redis.go` at `v2.16.0`:

```go
metric.JobserviceTotalTask.WithLabelValues(j.Name, "fail").Inc()     // line 128
metric.JobserviceTotalTask.WithLabelValues(j.Name, "stop").Inc()     // line 147
metric.JobserviceTotalTask.WithLabelValues(j.Name, "success").Inc()  // line 154
```

**`success`, `fail`, `stop` — lowercase.** `status="error"` would match nothing forever.

### 2. The gate that was supposed to catch that could not — now fixed

The review's sharpest finding, and it was right: `tests/check_metrics.py` stripped every
`{label="..."}` matcher before checking anything. It compared **metric names only**. So this
document's central claim — *no rule selects a label value that is neither captured nor
cited* — was enforced by nothing, and a `promtool` unit test written beside a rule passes
happily with a selector that matches no production series.

**Fixed before any template was written.** `check_metrics.py` now extracts every
`metric{label="value"}` and `label=~"re"` matcher and checks it against
`tests/label-values.captured.txt` (468 triples generated from the fixtures) or
`tests/label-values.documented.txt` (cited). `tests/check_metrics_selftest.sh` asserts the
gate **fails** on `status="failed"`, `status="Error"`, `driver="s3"`, `action="getcontent"`,
registry `method="GET"`, and a typo'd `component=~"trivvy|portl"` — and **passes** the
correct forms. A gate nobody has watched fail is not a gate.

### 3. The mixin's error-rate alert — right conclusion, wrong evidence

`grafana/jsonnet-libs/harbor-mixin` defines `HarborHighErrorRate`:

```promql
sum(rate(harbor_core_http_request_total{code=~"4..|5.."}[5m]))
  / sum(rate(harbor_core_http_request_total[5m])) > 0.15
```

Draft 1 said the rule *cannot fire*, because Harbor's docs list no `code` label. **Wrong —
the capture shows `code` is there.** Draft 2 then said it fires because "every pull begins
with a 401". **Also wrong, and the review caught the arithmetic:** the core's 401s are 48 of
1342 requests (3.6%), and the registry's single 401 is 1 of 751 (0.13%) on a handler story
1.1 excludes anyway.

The rule *does* misfire, for a different reason: the core's 4xx is dominated by
`code="404",method="HEAD",operation="v2_blob"` (168) and `v2_manifest` (52) — **16.6% on
their own.** Those are the existence checks every `docker push` makes before uploading a
blob. A healthy push-heavy registry sits above the 15% threshold on normal traffic.

**So: our error-rate alerts select `5..` only.** 4xx goes on the dashboard as its own series,
where a human can read a 404 spike for what it is.

### 4. The mixin's quota alert is a no-op — and our fix was over-stated

`and on(harbor_project_quota_usage_byte) …` passes a **metric name** to `on()`, which takes
label names. Dead rule; the only label on either series is `project_name`.

But the review was right that draft 1 over-claimed the fix. The `-1` exclusion is **only
load-bearing on the `usage >= quota` form** (`268000000 >= -1` is true). On the ratio form
(`usage/quota > 0.85`) a `-1` quota yields a *negative* ratio, which is already false. Stated
plainly so nobody drops it from the rule where it matters.

### 5. The core is in the pull path, not just the token path

Draft 1 said "the core answers the token request, the registry answers the pull". **That is
wrong.** The core proxies the whole `/v2/` API: the capture has
`harbor_core_http_request_total{operation="v2_blob"|"v2_manifest"|"v2_blob_upload"}`. It also
answers requests the registry never sees — 168 `HEAD v2_blob` 404s on the core, and **zero
404s anywhere on the registry**.

Any pull SLI measured only on `registry_*` is measuring one hop in, and misses every core-side
failure (database, cache, auth, quota, proxy-to-dead-registry). **Story 1.1's SLI moves to the
core's `v2_*` operations**, with registry metrics kept for localisation.

### 6. `method` case differs between the core and the registry

The core emits `method="GET"`, `"PUT"`, `"HEAD"`. The registry emits `method="get"`, `"put"`.
Same concept, opposite case, one chart. Reusing a selector between them matches nothing. The
gate's self-check pins both.

### 7. Label sets are not what traffic happened to show

`registry_http_requests_total{handler}` shows five values in the capture, but
`registry_http_in_flight_requests{handler}` shows **seven** — `catalog` and `tags` as well.
Draft 1 called the five "the full set". They are the handlers that got traffic. A rule must
not assume they are exhaustive.

Likewise `harbor_core_http_request_total{code}` includes **`400` and `422`**, which draft 1
omitted from its own "ground truth" list.

### 8. Two metrics are gauges with counter-shaped names

- `harbor_task_scheduled_total` — `# TYPE … gauge`, despite `_total`. `rate()`/`increase()`
  on it is meaningless.
- `harbor_artifact_pulled` — a **gauge** holding a cumulative per-project pull count that
  *decreases* when artifacts are deleted. Story 4.3 needs `delta()`, not `rate()`.

### 9. `harbor_health` is a composite, and our capture proves it

The fixtures contain `harbor_health 0` and `harbor_up{component="trivy"} 0`, because the
capture was taken with the Trivy adapter scaled to zero. Draft 1's provenance note claimed
"all eight components healthy" — **false, corrected.**

It turned out to be the most useful accident in the capture. It is the only witnessed
`harbor_up == 0`, and it shows `harbor_health` reads 0 when **any single component** is
unwell — including `trivy`, which a customer may have turned off deliberately. So:
`harbor_health` is **dashboard-only, never an alert**, and story 2.1's flat
critical-for-every-component is wrong (see story 2.1).

### 10. The Trivy adapter does serve `/metrics` — it is just empty

Draft 1 said the adapter "exposes no Prometheus endpoint at all". **Wrong.** It serves
`/metrics` on port 8080, HTTP 200 — containing only `go_*`, `process_*` and `promhttp_*`.
No scan counters, no database timestamp. Its `/api/v1/metadata` reports the scanner version
over HTTP, not Prometheus. Story 5.2's conclusion survives; its reasoning did not.

### 11. This chart's metrics endpoints are not the documented ones

Harbor's docs describe one endpoint with `?comp=`. The hardened chart gives each part its own
`metrics` port 8001 serving plain `/metrics`. A `ServiceMonitor` written against `?comp=core`
scrapes nothing here.

### 12. Other captured values that are not what you would type

`registry_storage_action_seconds{action}` → `Delete`, `GetContent`, `List`, `Move`,
`PutContent`, `Stat` — **capitalised**. `registry_storage_cache_total{type}` → `Hit`, `Miss`,
`Request` — **capitalised**, and `Request` is the denominator, not `Hit+Miss`. `driver` →
**`s3aws`**, not `s3`, and it reads `s3aws` against ODF, SeaweedFS and AWS alike.

### 13. A claim of draft 1 that the capture does not support

Draft 1 said `harbor_statistics_total_storage_consumption` is "a **better** total than summing
`harbor_project_quota_usage_byte`". In the capture the two are **byte-identical**
(`2.68044494e+08`). The metric is captured; the *reasoning about it* was a guess. Story 4.3
now says so, and the claim is tagged rather than asserted.

---

# Capability Area 0 — Is the monitoring even connected?

## Story 0.1 — Will this chart see anything at all?

> **As the operator installing this chart, I want the scrape path to be a checked
> prerequisite rather than an assumption, because at the stock defaults of both charts
> nothing is scraped, every rule evaluates on an empty series set, and the result is a
> dashboard of quiet graphs that is indistinguishable from a healthy registry.**

This is not a metric story. It is the precondition for all twelve others, and it was missing
from draft 1 entirely. **Three** things must all be true before a single alert can fire:

| # | Requirement | Hardened chart default | Consequence if missed |
|---|---|---|---|
| 1 | The metrics ports are served | `metrics.enabled: true` ✅ | — |
| 2 | **Exactly one** `ServiceMonitor` per part exists | `metrics.serviceMonitor.enabled: **false**` ❌ | No scrape at all |
| 3 | NetworkPolicy admits Prometheus to port 8001 | `networkPolicy.enabled: true` with `networkPolicy.metricsFrom: **[]**` ❌ | Scrape configured, connection refused |

Requirement 2 is the trap draft 1 created for itself. It said "the hardened chart already
ships its own, so leave ours off" — but **the hardened chart's ServiceMonitors also default
to off.** Both off means nothing is scraped. (The hardened chart *does* cover the exporter —
`chart/templates/exporter.yaml` ships a fourth `ServiceMonitor` alongside the three in
`servicemonitor.yaml`. One review claimed otherwise; it had read only the latter file.)

Requirement 3 is worse, because it fails *after* everything looks configured. The hardened
chart's own comment on the exporter's policy reads *"Only what networkPolicy.metricsFrom names
(none: nobody)"*. The capture sidestepped it with `networkPolicy.enabled: false`, which is
honest about the metrics payload and hides a hard prerequisite.

- **Deliverable:** a README prerequisites section that states all three with the exact values;
  the chart's own `ServiceMonitor`s defaulted **off** with a comment saying *turn on exactly
  one of the two charts'*; and a `NOTES.txt` that prints which of the three it can see.
- **Alert:** `HarborMetricsAbsent` from story 2.2 is the runtime backstop, and it is the only
  alert that can fire in this state.
- **Test:** the e2e must assert a scrape actually lands, not that a `ServiceMonitor` renders.
- **Status:** 📝 Draft — **build this first.**

---

# Capability Area 1 — Can customers pull and push?

The customer-facing area. Both SLA candidates live here.

## Story 1.1 — Is the registry serving pulls at all?

> **As an SRE on call for the registry, I want to know within a minute that pulls are
> failing, because every cluster that runs our products is pulling from here and a failed
> pull surfaces to the customer as `ImagePullBackOff` on a workload that was healthy.**

- **Metric(s):** `harbor_core_http_request_total{code,method,operation}` [captured],
  `registry_http_requests_total{code,handler,method}` [captured; `code="5xx"` **cited**],
  `up` [cited]
- **Source:** core (the client-facing hop) and registry (for localisation)
- **SLI:** share of **core** `operation=~"v2_.*"` responses not in `5xx`. The registry's own
  5xx share is the *localising* signal, not the SLI — see capture note 5.
- **SLO:** ≥ 99.9% non-5xx on core `v2_*` over rolling 30 days *(placeholder)*
- **SLA:** ✅ **candidate** — "you can pull Stakater images" is the promise this registry
  exists to keep
- **Alert:** `HarborPullErrorRate` — core `v2_*` 5xx share > 5% for 5m → critical, **gated on
  a minimum request rate**; `HarborRegistryErrorRate` — registry 5xx share > 5% for 5m →
  warning (localisation, not the page)
- **Dashboard:** "Can people pull?" row at the top — rate by code, 5xx share, per-operation
  and per-handler breakdown, **4xx as its own series**
- **Selector, exactly:** `code=~"5.."`. Not `4..|5..` — capture note 3.
- **The zero-denominator guard, and why it is not optional:** at 03:00 a registry serving two
  requests, one of which 500s, is at 50%. Every ratio alert in this chart carries
  `and sum(rate(...)) > <min>`, and the values file exposes the minimum. Without it the chart
  pages on arithmetic.
- **Honest limits:** no 5xx occurred on the **registry** during the capture, so that selector
  is cited from Distribution's instrumentation rather than witnessed; the core's `500` *is*
  captured. And `harbor_jobservice_task_total`-style **newborn series** apply here too — the
  first 5xx creates the series, and `rate()` needs two samples before it reports anything.

## Story 1.2 — Are pulls fast enough to not break deploys?

> **As an SRE, I want to know when pull latency degrades, because a rollout that times out
> waiting for an image is an outage for the customer even though every request returned 200
> and no error-rate alert fired.**

- **Metric(s):** `registry_http_request_duration_seconds_bucket{handler,le,method}`
  [captured], `registry_http_response_size_bytes_bucket{handler,le}` [captured]
- **Source:** registry
- **SLI:** p99 of `registry_http_request_duration_seconds` on `handler="manifest"`, reported
  alongside response size
- **SLO:** p99 `manifest` < **2.5s** over rolling 7 days *(placeholder)*. **No blob SLO** —
  blob latency is a function of blob size and client bandwidth.
- **SLA:** ✅ **candidate**, paired with 1.1
- **Alert:** `HarborRegistrySlowManifests` — p99 `manifest` above threshold for 15m → warning.
  Blob latency deliberately **not** alerted: it would page on a customer pulling 4 GB over a
  slow link.
- **Dashboard:** latency heatmap by handler; p50/p90/p99; response-size percentiles
- **Thresholds must sit on bucket boundaries.** The buckets are
  `0.005 … 1, 2.5, 5, 10, 25, 60, +Inf`. Draft 1's "p99 < 2s" lands **mid-bucket between 1
  and 2.5**, so its value is pure linear interpolation that moves with traffic mix rather
  than with latency. Hence 2.5s above. Any threshold off a boundary is a direction, not a
  number, and must say so.
- **Known gap:** this measures the registry hop only, excluding core proxy and auth time.
  Story 6.1 is the end-to-end answer.

## Story 1.3 — Is the token path healthy?

> **As an SRE, I want to know when the core's auth and token path degrades, because every
> `docker pull` asks the core for a token first, and a healthy registry behind a broken token
> service serves nothing.**

- **Metric(s):** `harbor_core_http_request_duration_seconds{method,operation,quantile}`
  [captured], `harbor_core_http_request_total{code,method,operation}` [captured]
- **Source:** core
- **SLI:** p90 core duration on `operation=~"v2_.*"`, **per pod**; 5xx share on the same
- **SLO:** p90 core `v2_*` duration < 1s over rolling 7 days *(placeholder)*
- **SLA:** ❌ no — covered customer-side by 1.1/1.2
- **Alert:** `HarborCoreSlow` — p90 `v2_*` duration above threshold for 15m → warning (the 5xx on
  the same series is story 1.1's page, so it is not duplicated here; management-API calls are
  excluded: the capture's own `500` is a `CreateRegistry` call, which is not a pull)
- **Dashboard:** core row — rate by operation and code, p90 duration per pod, in-flight
- **`HarborCoreSaturated` is dropped.** Draft 1 proposed it on
  `harbor_core_http_inflight_requests`. The review was right to kill it: the metric has **no
  labels** (Harbor's docs claim `operation`; they are wrong), its only observed value is `0`,
  there is no baseline to set a threshold from, and with `disableRedirect: true` blob
  transfers stream through the core so high in-flight is *normal* during a large pull. It
  stays as a **panel**. An alert on a guessed threshold over an unlabelled gauge with no
  baseline is the weakest thing we could ship.
- **Known limit that governs every panel and rule here:**
  `harbor_core_http_request_duration_seconds` is a **summary** with precomputed quantiles and
  no buckets. `histogram_quantile` does not apply; quantiles cannot be averaged or summed
  across pods. The only honest aggregation is `max by (quantile)` — and because the metric is
  keyed by `operation`, that max is dominated by whatever the slowest admin call is unless
  the query restricts to `v2_*` first. `GetPing` (277 samples) and `GetHealth` are internal
  probes that dominate the volume. The capture ran one replica, so it did not exercise the
  cross-pod problem; the rule must be written for two anyway.
- **Not covered, and it is in the title's spirit:** authentication *failures*. See the absent
  register — the core's 401s are the token-challenge protocol under
  `operation="unknown"`, not failed logins.

## Story 1.4 — Can the factory still push?

> **As the owner of the hardened-images factory, I want to know when pushes fail, because
> this registry is where our build pipeline publishes. A registry that serves pulls perfectly
> while rejecting pushes breaks the supply line that fills it, and every story in Area 1
> excludes the push handlers by design.**

- **Metric(s):** `registry_http_requests_total{code,handler="blob_upload"}` and
  `{handler="blob_upload_chunk"}` [captured],
  `harbor_core_http_request_total{operation="v2_blob_upload"}` [captured],
  `registry_http_request_size_bytes_bucket{handler,le}` [captured]
- **Source:** registry and core
- **SLI:** non-5xx share of the upload handlers
- **SLO:** ≥ 99.9% non-5xx on upload handlers over rolling 7 days *(placeholder)*
- **SLA:** ❌ no — internal, but it gates every release
- **Alert:** `HarborPushErrorRate` — upload-handler 5xx > 5% for 10m → warning, minimum-rate
  gated
- **Dashboard:** push row — upload rate, 5xx, request sizes
- **Why it is separate from 1.1:** the SLI in 1.1 deliberately covers `blob` and `manifest`
  reads. Nothing picked up `blob_upload`/`blob_upload_chunk`, and the capture shows 168
  upload requests against 93 blob reads — pushes are the *majority* of this registry's write
  traffic and had no story at all.
- **Also not covered, and recorded:** the object store being full or read-only. A project
  quota is not bucket capacity. See the absent register.

---

# Capability Area 2 — Is Harbor itself up?

## Story 2.1 — Which part of Harbor is broken?

> **As an SRE woken by story 1.1, I want one signal that names the failing part, because
> Harbor is six cooperating workloads plus an external database and cache, and "pulls are
> failing" alone starts a twenty-minute hunt.**

- **Metric(s):** `harbor_up{component}` [captured — `core`, `database`, `jobservice`,
  `portal`, `redis`, `registry`, `registryctl`, `trivy`], `harbor_health` [captured]
- **Source:** exporter — Harbor's own health API, polled and cached
- **SLI:** per-component up/down as Harbor itself judges it
- **SLO:** `core`, `registry`, `registryctl`, `database`, `redis` up ≥ 99.9% over 30 days
  *(placeholder)*
- **SLA:** ❌ no — the diagnostic behind the promise, not the promise
- **Alert — severity split by component, which draft 1 got wrong:**
  - `HarborComponentDown` **critical** for `core`, `registry`, `registryctl`, `database`,
    `redis` for 5m — these *are* "pulls are failing"
  - `HarborComponentDown` **warning** for `portal`, `jobservice`, `trivy` for 15m — the web
    UI being down, or scans pausing, is not a customer-visible pull failure
- **Dashboard:** component state-timeline, pinned beside the pull row
- **Draft 1 said this mixin rule was "sound, and we keep it as-is". It is not.** Our own
  capture is the counter-example: the only `harbor_up == 0` we have ever witnessed is
  `component="trivy"`, on an instance that was serving pulls fine and had just completed 17
  successful scans. A flat `critical` across all eight components pages at 3am for a scanner
  restart.
- **`harbor_health` is dashboard-only, never an alert.** It is a composite that reads `0`
  when *any* component is unwell — our capture shows exactly that — including a component a
  customer has deliberately disabled (`trivy.enabled: false`). As an alert it is a guaranteed
  false positive on a supported configuration.
- **Caveat for the rule's comment:** `harbor_up` is the **exporter's** view, cached for
  `exporter.cacheDuration` seconds (23 by default). It lags by up to that long and
  **disappears — rather than going to 0 — when the exporter dies.** Hence 2.2.

## Story 2.1a — Is a pull-path part simply *gone*?

> **As an SRE, I want a critical alert when every instance of the core or the registry has
> disappeared, because the signal I would reach for first — `harbor_up` — is served by an
> exporter that polls Harbor's health API *through the core*, so a total core outage takes
> every `harbor_up` series with it and story 2.1 has nothing to match.**

- **Metric(s):** `up` per Harbor scrape target [cited]
- **Source:** Prometheus itself — deliberately not the exporter, and not kube-state-metrics
- **SLI:** presence and health of the scrape target for each pull-path part
- **SLO:** n/a — an outage detector
- **SLA:** ❌ no
- **Alert:** `HarborPartUnreachable` — `absent(up{job="<release>-<part>"}) or up == 0` for 5m
  → **critical**, for `core` and `registry`
- **Dashboard:** covered by the component row
- **This story did not exist until the e2e was run, and that is the point of the e2e.**
  Scaling the core to zero on a real cluster with a real Prometheus produced **no critical
  alert at all**:
  - `harbor_up` lost **all eight** component series, not just core's — so
    `HarborComponentDown` could not fire;
  - `HarborPullErrorRate` reads `harbor_core_http_request_total`, which went with the core;
  - what remained was `HarborMetricsAbsent`, at **warning**.

  The single worst thing that can happen to this registry raised a warning. Every selector
  involved was correct; the metrics simply stop existing in that state, which no fixture and
  no synthetic series can show you. `tests/e2e/run.sh` now asserts both that this alert fires
  **and** that `HarborComponentDown` stays silent, so if the exporter's behaviour ever changes
  the test says so rather than quietly overlapping.

## Story 2.2 — Is the thing that tells us about Harbor still alive?

> **As an SRE, I want to be told when Harbor's metrics stop arriving, because every alert in
> Areas 1–5 is built on series that simply vanish when the exporter or a scrape breaks — and
> a dashboard of empty graphs looks exactly like a quiet night. The chart runs two of every
> other part and exactly one exporter.**

- **Metric(s):** `absent(harbor_up)` [captured base], `up` [cited],
  `promhttp_metric_handler_requests_total{code}` [captured, all four endpoints]
- **Source:** Prometheus, and each endpoint's own handler counter
- **SLI:** presence of each Harbor scrape target and of `harbor_up`
- **SLO:** n/a — a deadman, not a service level
- **SLA:** ❌ no
- **Alert:**
  - `HarborMetricsAbsent` — `absent(harbor_up)` for 10m → warning
  - `HarborScrapeTargetDown` — `up == 0` for a Harbor target for 10m → warning
  - `HarborExporterErroring` — `promhttp_metric_handler_requests_total{code!="200"}` rising
    for 15m → warning. The exporter queries Harbor's API *and* its database, so it can serve
    5xx while its target still reports "up" — a strictly better signal than `absent()` alone,
    and it was sitting unused in the capture.
- **Dashboard:** "are we receiving data" stat row
- **`up == 0` and `absent()` catch different failures, and we need both.** When every pod of
  a part is gone, the target leaves service discovery and `up` goes **absent**, not 0. A rule
  written only on `up == 0` misses the total outage — the very case it was written for.
- **Multi-tenancy caveat:** `absent(harbor_up)` and any `on(project_name)` join break when
  two Harbor releases are visible to one Prometheus (many-to-many errors). Every join in this
  chart carries `namespace`.
- **Why this is a story and not a footnote:** it is the failure mode that makes every other
  alert a lie.

## Story 2.3 — Is a Harbor pod crash-looping?

> **As an SRE, I want to know when a Harbor pod is restarting repeatedly, because the
> commonest real failure of a workload like this is an OOMKill under load, and it shows up as
> intermittent pull errors that no single ratio alert will hold above threshold long enough
> to fire.**

- **Metric(s):** `process_start_time_seconds` [captured, **all four endpoints**],
  `container_memory_working_set_bytes` / `container_cpu_cfs_throttled_seconds_total`
  [cited — cAdvisor], optionally `kube_deployment_status_replicas_available` [cited — KSM]
- **Source:** the Harbor pods themselves, plus cAdvisor
- **SLI:** restarts per pod per hour; memory against limit; CPU throttled share
- **SLO:** zero unplanned restarts over 24h *(placeholder)*
- **SLA:** ❌ no
- **Alert:** `HarborPodRestarting` — `changes(process_start_time_seconds[1h]) > 2` → warning;
  `HarborRegistryMemoryHigh` — working set > 85% of limit for 15m → warning
- **Dashboard:** restart count, memory against limit, CPU throttling, per part
- **This replaces draft 1's KSM-only redundancy story, and the review was right that it
  had to.** Draft 1 proposed `kube_deployment_status_replicas_available`, then shipped it
  disabled by default because KSM is not on every cluster — i.e. it solved nothing anywhere.
  `process_start_time_seconds` is **captured on all four Harbor endpoints**, needs no extra
  exporter, and `changes()` over it gives restart detection directly. cAdvisor is on every
  OpenShift cluster, unlike KSM.
- **Why memory specifically:** `registry.resources.limits.memory: 2Gi` with no CPU limit, and
  `disableRedirect: true` means every pulled byte passes through that pod. An OOMKill of the
  registry *is* a pull outage, and it is the most likely one.
- **Replica-count alerting stays available but optional:** KSM-based
  `HarborDegradedRedundancy` ships `enabled: false`, for clusters that have KSM and want it.
  Note the chart runs **two** of core, jobservice, portal, registry **and trivy**, and
  **one** exporter — draft 1's list omitted trivy and the exporter asymmetry.

---

# Capability Area 3 — Is the work behind the registry getting done?

## Story 3.1 — Is the job queue draining?

> **As an SRE, I want to know when reactive jobs stop being worked, because scans, webhooks
> and replication all queue in the same place — and a stuck queue means a customer's mirror
> is silently stale and new images are silently unscanned, while every pull succeeds.**

- **Metric(s):** `harbor_task_queue_latency{type}` [captured],
  `harbor_task_queue_size{type}` [captured],
  `harbor_jobservice_info{node,pool,workers}` [captured]
- **Source:** exporter and jobservice
- **SLI:** `harbor_task_queue_latency` — how long ago the oldest unstarted job of a type was
  enqueued — for the **reactive** types only
- **SLO:** queue latency < 1h for reactive types *(placeholder)*
- **SLA:** ❌ no
- **Alert:** `HarborJobQueueStalled` — latency above threshold for 30m → warning, for a
  **short allow-list of types**: `IMAGE_SCAN`, `WEBHOOK`, `REPLICATION`, `EVENT_REPLICATION`,
  `IMAGE_REPLICATE`
- **Dashboard:** latency and size per type; workers per pool
- **O8 answered — the 18-type threshold map is dropped.** All 18 `type` values are captured,
  but **17 of 18 sit at latency 0 and size 0** in the fixtures: there is no evidence from
  which to set 18 thresholds, and a values map of 18 guessed numbers is 18 numbers nobody
  will ever tune. `SCHEDULER` is a permanent periodic type; `GARBAGE_COLLECTION` and
  `RETENTION` are scheduled work that legitimately sits queued for hours; `DEMO` is a test
  fixture. The allow-list above is the reactive subset, and it is the whole story.
- **`HarborJobQueueGrowing` is dropped — it was the same `on()` no-op this document mocks.**
  Draft 1 proposed "size rising with zero concurrency". But `harbor_task_concurrency` exists
  **only for types that have run** — 2 of 18 in the capture. For `WEBHOOK`, `REPLICATION` and
  `RETENTION` the series is *absent*, not 0, so `queue_size > 0 and on(type)
  concurrency == 0` matches nothing for exactly the types the story cares about. It also
  carries a `pool` label `queue_size` does not, so any join needs `ignoring(pool)`. The
  capacity question is better answered by `harbor_jobservice_info{workers="10"}` × replicas,
  which says the pool is *saturated* rather than *absent*. **Never join on
  `harbor_jobservice_info`'s `node` label** — it is pod-name-plus-IP
  (`ct-harbor-jobservice-8499856f6d-g96gc:10.244.0.37`) and churns on every rollout.

## Story 3.2 — Are jobs failing?

> **As an SRE, I want to know when a job type starts failing, because a replication that
> fails every run leaves an air-gapped customer pulling last month's images and believing
> they are current.**

- **Metric(s):** `harbor_jobservice_task_total{status,type}` [captured for `success`;
  `fail`/`stop` **cited from source**],
  `harbor_jobservice_task_process_time_seconds{quantile,status,type}` [captured]
- **Source:** jobservice
- **SLI:** `fail` share of completed tasks, per `type`
- **SLO:** < 1% failures per type over rolling 24h *(placeholder)*
- **SLA:** ❌ no
- **Alert:** `HarborJobFailureRate` — `status="fail"` share > 10% of a type for 30m →
  warning, minimum-volume gated; plus `HarborJobNoSuccess` — no successful run of a type in
  N hours (see below)
- **Dashboard:** outcome by type; failure ratio; `stop` as its own series (an operator
  cancelling a GC is not a fault)
- **Aggregation, stated because it is easy to get wrong:** the counter is **per jobservice
  pod** across two replicas and resets on restart. The ratio must `sum by (type, status)`
  *before* dividing. `rate()` handles the reset; a naive `increase()` over 24h across a
  rolling deploy does not.
- **The newborn-series problem, which breaks this story's own example.** `{status="fail"}`
  does not exist until the first failure creates it, and `rate()`/`increase()` report nothing
  from a single sample. A **daily** replication that fails **every run** produces one
  increment per day — the ratio window expires between increments and the alert never fires.
  This contradicts the story's own motivating case, so `HarborJobNoSuccess`
  (`increase(...{status="success"}[N])` == 0, handling an absent series) is the rule that
  actually catches it, and the failure-ratio rule is the secondary.
- **Honest limit:** `status="fail"` is **not witnessed** in the fixtures — no failure could be
  forced on kind. It is cited from `src/jobservice/runner/redis.go:128` and enforced by the
  label-value gate. **O7 answered: deploy validation gates it.** The source citation buys
  correctness of the *selector*; only a real failure proves the *rule*.

---

# Capability Area 4 — Will it keep working?

## Story 4.1 — Is the object store holding up?

> **As an SRE, I want to know when the registry's calls to object storage slow, because this
> Harbor sends every pulled byte through the registry (`disableRedirect: true`) — so ODF
> being unwell is not a background storage concern, it is directly the pull latency in story
> 1.2 and the most likely root cause behind it.**

- **Metric(s):** `registry_storage_action_seconds_bucket{action,driver,le}` [captured],
  `registry_storage_cache_total{type}` [captured]
- **Source:** registry
- **SLI:** p99 seconds per storage `action`, per `driver`
- **SLO:** p99 `GetContent` < 5s *(placeholder, on a bucket boundary)*
- **SLA:** ❌ no — but the first thing to look at when 1.2's SLA is in trouble
- **Alert:** `HarborStorageSlow` — p99 `GetContent` above threshold for 15m → warning
- **Dashboard:** action latency by action; descriptor-cache hit ratio as `Hit / Request`
- **The story is latency only — storage *failures* are not measurable here.**
  `registry_storage_action_seconds` carries only `action` and `driver`; there is **no error
  or status label**. Draft 1's "slow or fail" promised something the metric cannot deliver.
  A failing storage call surfaces as a registry 5xx in story 1.1, and that is the only place
  it surfaces.
- **The bucket ceiling matters:** the histogram tops out at `le="10"` then `+Inf`, so p99 can
  never report worse than 10s however bad the object store gets. A threshold above that is
  unreachable; the alert saturates rather than escalating.
- **Cache caveat:** `registry_storage_cache_total` is the **blob-descriptor** cache, not a
  blob data cache. A low hit ratio is not a bandwidth problem.
- **Scope note:** on a redirect-enabled Harbor this would be a panel and no alert. A customer
  who turns redirect back on should turn this alert off.

## Story 4.2 — Is a project about to stop accepting pushes?

> **As a platform engineer, I want warning before a project hits its quota, because the
> failure mode is a push rejected at the end of a CI pipeline, and the person who sees it is
> a developer with no Harbor admin access and no idea a quota is what broke their build.**

- **Metric(s):** `harbor_project_quota_usage_byte{project_name}` [captured],
  `harbor_project_quota_byte{project_name}` [captured]
- **Source:** exporter
- **SLI:** usage over quota, per project, excluding projects with no quota
- **SLO:** no project above 85% of quota *(placeholder)*
- **SLA:** ❌ no
- **Alert:** `HarborProjectQuotaNearlyFull` — > 85% for 1h → warning;
  `HarborProjectQuotaExceeded` — usage ≥ quota for 15m → warning
- **Dashboard:** per-project usage against quota, sorted by headroom
- **The `-1` sentinel, captured on purpose, and where it actually bites:**
  `harbor_project_quota_byte` is `-1` for "no quota". The capture holds both shapes —
  `library` at `-1` with **268 MB** used (draft 1 said 45 MB; wrong), `quotatest` at 1 GiB
  with 0. The exclusion `unless on(project_name, namespace) harbor_project_quota_byte == -1`
  is **load-bearing only on the `usage >= quota` rule** (`268000000 >= -1` is true). On the
  ratio rule a `-1` quota already yields a negative ratio that cannot exceed 0.85. Both rules
  carry it anyway, and this note exists so the next reader does not "simplify" it away from
  the one that needs it.
- **Absent-series caveat:** `harbor_project_artifact_total` has **no series** for a project
  with zero artifacts (`quotatest` is missing entirely), while `harbor_project_repo_total`
  *does* emit a 0 for it. Inconsistent, and any per-project panel gets a gap rather than a
  zero.

## Story 4.3 — How fast is the registry growing? *(panels, not alerts)*

> **As a platform owner, I want to see growth per project and in total, because object
> storage is bought ahead of time and "we are out of space" is a decision made six weeks too
> late.**

- **Metric(s):** `harbor_statistics_total_storage_consumption` [captured, undocumented
  upstream], `harbor_project_quota_usage_byte{project_name}` [captured],
  `harbor_project_repo_total{project_name,public}` [captured],
  `harbor_project_artifact_total{artifact_type,project_name,public}` [captured],
  `harbor_artifact_pulled{project_name}` [captured]
- **Source:** exporter
- **SLI:** total bytes, bytes per project, 7-day trend
- **SLO / SLA:** none — capacity planning
- **Alert:** **none**, deliberately. Growth is a conversation, and `predict_linear` on a
  registry that grows in steps when a release lands is a 3am false-page generator.
- **Called a panel set, not a story, because that is what it is.** No alert, no threshold.
- **Draft 1's claim about the headline metric is withdrawn.** It said
  `harbor_statistics_total_storage_consumption` is "better than summing
  `harbor_project_quota_usage_byte`, which counts only storage attributable to a project". In
  the capture the two are **byte-identical** (`2.68044494e+08`). Plausible, unevidenced; it is
  presented as a hypothesis now, not a finding.
- **Gauge trap:** `harbor_artifact_pulled` is a **gauge** holding a cumulative count that
  *decreases* when artifacts are deleted. "Pulls per project" needs `delta()`, never
  `rate()`. Same shape on `harbor_task_scheduled_total`, a gauge named `_total`.
- **It cannot answer "out of space".** There is no bucket-capacity metric anywhere — see the
  absent register.

---

# Capability Area 5 — Is the "hardened" claim still true?

Customers buy these images because they are scanned. If scanning is broken, the product is
broken, and nothing in Areas 1–4 would notice.

## Story 5.1 — Are images actually being scanned?

> **As the owner of the hardened-images product, I want to know when vulnerability scanning
> stops happening, because a registry that serves images quickly while failing — or simply
> never starting — its scans is still selling "hardened", and no availability or latency
> alert will ever tell us we have stopped checking.**

- **Metric(s):** `harbor_jobservice_task_total{status,type="IMAGE_SCAN"}` [captured],
  `harbor_project_artifact_total{artifact_type,project_name,public}` [captured],
  `harbor_task_queue_latency{type="IMAGE_SCAN"}` [captured],
  `harbor_up{component="trivy"}` [captured, **value 0 witnessed**]
- **Source:** jobservice and exporter
- **SLI:** scan jobs completed per new artifact; `fail` share of `IMAGE_SCAN`
- **SLO:** ≥ 99% of scan jobs succeed over rolling 7 days *(placeholder)*
- **SLA:** ❌ no — but closer to the product promise than anything in Area 1
- **Alert:**
  - `HarborScansNotRunning` — **artifacts grew and scan jobs did not**, over 6h → warning.
    This is the primary rule.
  - `HarborScanFailureRate` — `IMAGE_SCAN` `fail` share > 10% for 1h → warning,
    minimum-volume gated
- **Dashboard:** scan outcomes over time; artifacts against scans
- **The primary alert changed, because draft 1's could not see the dangerous case.** Draft 1
  proposed "scan queue latency high while the queue is non-empty". But the failure that
  matters for a hardened-image product is *scans are no longer being enqueued* — scan-on-push
  switched off, a webhook broken, a policy changed. That produces
  `harbor_task_queue_latency{type="IMAGE_SCAN"} == 0`, `queue_size == 0`, and a flat
  `harbor_jobservice_task_total` — **identical to a quiet registry.** Nothing fires. Our own
  capture demonstrates the adjacent version: with Trivy at zero replicas, Harbor **refused
  the scan at the API** and enqueued no job at all, so there was neither a failure nor a
  queue to see.
  The signal that does work is already captured:
  `harbor_project_artifact_total{project_name="library"} 52` against
  `harbor_jobservice_task_total{status="success",type="IMAGE_SCAN"} 17`. "Artifacts grew,
  scans did not" is buildable from two captured metrics and is the alert this story needs.
  Area 5 is precisely where a silent pass is worst.
- **O5 resolved:** `IMAGE_SCAN` is a real type in both families. `IMAGE_SCAN_ALL` and
  `SCAN_DATA_EXPORT` also exist. Draft 1 had deferred this story as `[absent]`.
- **Inherits 3.2's limits:** `fail` is cited, not witnessed; the ratio needs a volume gate or
  a single overnight failure reads 100%.

## Story 5.2 — Is the vulnerability database stale?

> **As the owner of the hardened-images product, I want to know when Trivy's vulnerability
> database has gone stale, because in an air-gapped install the database is mirrored on a
> schedule that can quietly stop, and a scan against a three-month-old database reports
> "clean" for three months of CVEs. That is worse than no scan: it is a false assurance, and
> it is the failure mode most damaging to what this product sells.**

- **Metric(s):** **none.** [absent — confirmed by probing the adapter directly]
- **SLI:** age of the Trivy vulnerability database
- **Alert:** cannot be built on Prometheus metrics today
- **Status:** ❌ **Deferred, recorded, and needs a ticket.**
- **What was actually checked, since draft 1 got the reason wrong:** the Trivy adapter **does**
  serve `/metrics`, on its `http` port 8080, HTTP 200. It contains only `go_*`, `process_*`
  and `promhttp_*` — no scan counters, no database timestamp. Draft 1 claimed it had no
  metrics endpoint at all; it has one, and it holds nothing useful. Its
  `/api/v1/metadata` *does* return the scanner version
  (`{"scanner":{"name":"Trivy","vendor":"Aqua Security","version":"v0.76.1"}}`) over HTTP, and
  that is the hook any future work would use.
- **Why it is not simply "write it down":** the hardened chart gives each adapter replica its
  own `emptyDir` cache, so the database age is not even consistent between the two replicas
  it runs by default, and every restart resets it. The options are (a) a small exporter over
  `/api/v1/metadata`; (b) a dashboard panel via a non-Prometheus datasource; (c) an
  absence-of-success check on whatever mirrors the database, where one exists. **(c) is the
  cheapest real answer and should be costed** rather than dismissed — the review was right
  that "accept the gap" is too passive for the one thing this product is selling.
- **Partial mitigation today:** story 5.1 catches a scanner that has stopped working. It does
  **not** catch a scanner working against stale data, which is the dangerous case.

## Story 5.3 — Has the registry's security posture drifted?

> **As the owner of a product registry, I want to know if self-registration gets switched on,
> because a registry customers pull signed product images from should not accept anonymous
> sign-ups, and the change is a single admin toggle that leaves no trace anyone watches.**

- **Metric(s):** `harbor_system_info{auth_mode,harbor_version,self_registration}` [captured —
  `self_registration="false"`, `auth_mode="db_auth"`]
- **Source:** exporter
- **SLI:** `self_registration` stays `false`; `auth_mode` stays as configured
- **SLO / SLA:** n/a — a configuration invariant, not a rate
- **Alert:** `HarborSelfRegistrationEnabled` — `harbor_system_info{self_registration="true"}`
  present for 15m → warning
- **Dashboard:** a posture stat row, plus `changes()` on `harbor_version` as an **upgrade
  annotation** — worth having precisely because every label-value finding in this document is
  true *on v2.16.0* and an upgrade is when they may stop being true
- **Cheap and real:** one rule on a captured metric with a captured value. It was sitting
  unused in the fixtures.

---

# Capability Area 6 — Does it work from where the customer stands?

## Story 6.1 — Can a client outside the cluster actually pull?

> **As an SRE, I want a synthetic pull from outside the cluster, because every other signal
> in this chart is measured inside it and behind the Route. A broken Route, an expired TLS
> certificate, a DNS failure, or an `externalURL` that does not match reality produces
> `ImagePullBackOff` at every customer while `harbor_up` reads all 1s, the request rate goes
> flat — which looks exactly like a quiet night — and not one alert in Areas 0–5 fires.**

- **Metric(s):** `probe_success`, `probe_ssl_earliest_cert_expiry`,
  `probe_http_status_code`, `probe_duration_seconds` [all **[absent] from this chart** —
  they come from a blackbox exporter]
- **Source:** Prometheus blackbox exporter, which this repo already ships an observability
  chart for (`prometheus-blackbox-exporter-observability`)
- **SLI:** success of an authenticated `GET /v2/` plus a manifest read against the public
  `externalURL`; days until certificate expiry
- **SLO:** ≥ 99.9% probe success over rolling 30 days *(placeholder)*
- **SLA:** ✅ **this is the honest SLA candidate**, more so than 1.1 — it measures what the
  customer does
- **Alert:** `HarborUnreachable` — `probe_success == 0` for 5m → critical;
  `HarborCertExpiringSoon` — `probe_ssl_earliest_cert_expiry` < 21d → warning
- **Why it is Draft and not built here:** the probe target, the Route and the TLS certificate
  all belong to the install that fronts Harbor, not to this chart, and the exporter is a separate component.
  **The decision this story forces is whether that is a reason to leave it out or a reason to
  ship a `Probe` CR here.** Both reviews independently called this the biggest gap in the
  chart, and draft 1 did not mention it at all — not even as `[absent]`.
- **Recommendation:** ship a `Probe` CR and the two rules, **defaulted off**, with the target
  as a required value. A blind spot this large should not be somebody else's problem by
  default.

---

## The absent register — real needs with no metric

Story 5.2 is the model for recording a gap honestly. These deserve the same and got nothing
in draft 1. None of them is buildable on 2.16.0; each is written down so nobody re-derives
the absence, and so the owner is named.

| Need | Status | Owner / next step |
|---|---|---|
| **Authentication failures, brute force** | [absent] — the core's 401s are the token-challenge protocol under `operation="unknown"`, not failed logins. No `user`/`robot` label anywhere. | Harbor audit log, not Prometheus. Needs a ticket. |
| **Per-client / per-repository behaviour** | [absent] — no `client`, `user`, `robot` or `repository` label on any core or registry metric. On-call cannot answer "is it all customers or one image", or "who is hammering us". `harbor_artifact_pulled{project_name}` (exporter, lagging by `cacheDuration`) is the only per-project cut, and stories 1.1/1.2 have none. | A real limitation of the headline story. Record it in the README. |
| **Rate limiting** | [absent] — Harbor has no built-in limiter and emits no metric. | Route / ingress owner. |
| **Read-only mode** | [absent] — `harbor_system_info` carries `auth_mode`, `harbor_version`, `self_registration` but **not** read-only state. Read-only silently rejects every push, and is a state an operator can leave on after a GC. | Worth a Harbor upstream issue. |
| **Database connection pool** | [absent] from all four endpoints. `database.maxOpenConns: 900` **per pod**, across 2 core + 2 jobservice + 1 exporter, against PostgreSQL's common default of 100 — exhaustion is a classic Harbor failure. | `cloudnative-pg-observability`, explicitly. Name the dependency in the README. |
| **Object store capacity / read-only bucket** | [absent] — a project quota is not bucket capacity. Story 4.3 cannot answer "out of space". | ODF / storage observability. |
| **Certificate expiry** | [absent] from Harbor | Story 6.1, via blackbox. |
| **Critical CVEs in our own images; unscanned-artifact count** | [absent] — the actual "hardened" question, and Harbor exposes no metric for it (the Security Hub data is API-only). | The product promise. Needs a ticket; a non-Prometheus datasource panel is the likely answer. |
| **Audit-log volume / purge keeping up** | [absent] — `PURGE_AUDIT_LOG` is a job type, but nothing measures audit volume. | Low priority; recorded. |
| **Schema migration / upgrade state** | [absent] — no migration metric. `harbor_system_info{harbor_version}` gives the version only. | Story 5.3's upgrade annotation is the partial answer. |

Deliberately **not** worth a story, named so the next reviewer stops looking:
`process_open_fds`/`process_max_fds` (max is 1073741816 — exhaustion is not a realistic mode),
`go_memstats_*` (heap internals; a panel at best), `harbor_project_member_total`,
`harbor_project_total`, `harbor_statistics_*_amount` (inventory counts with no need behind
them).

---

## Alert hygiene — the cross-cutting rules

Both reviews flagged that a list of 20 good alerts is a bad pager. These apply to **every**
rule in this chart and are part of the definition of done.

1. **Pager storm / inhibition.** A Postgres, Valkey or ODF outage fires, at once:
   `HarborComponentDown` on several components, `HarborPullErrorRate`,
   `HarborRegistryErrorRate`, `HarborCoreSlow`, `HarborJobQueueStalled`,
   `HarborJobFailureRate`, `HarborScansNotRunning`, plausibly `HarborStorageSlow` and
   `HarborPodRestarting`. For a chart whose stated job is *"which part is at fault"*, that is
   the gap that makes on-call mute it. Every rule carries a
   `rulesgroup: harbor` label plus a `harbor_component` label, and the chart ships a
   **documented Alertmanager inhibition example** (component-down inhibits the ratio alerts
   it causes). Without it the chart is a siren, not a diagnosis.
2. **Minimum-volume gate on every ratio.** `and sum(rate(...)) > <min>`, with the minimum in
   values. Applies to 1.1, 1.3, 1.4, 3.2, 5.1.
3. **Absent is not zero.** Any rule whose signal can *vanish* (a part scaled to zero, a job
   type that never ran, a project with no artifacts) pairs `== 0` with `absent()` or `unless`.
4. **Every alert has a `for`.** Draft 1's `HarborScansNotRunning` had none.
5. **Thresholds land on histogram bucket boundaries**, or the story says the number is a
   direction rather than a value.
6. **Severity means something.** Critical = customers cannot pull. Warning = everything else.
   Story 2.1's flat critical across eight components was the clearest violation.
7. **Summaries are never re-aggregated.** `max by (quantile)`, scoped to the operations that
   matter, and never `histogram_quantile`.
8. **Counters are summed across pods before dividing**, and `rate()` not `increase()` where a
   restart or rollout can intervene.

### SLO computability — an open risk, not a solved problem

Several SLOs here are stated over **rolling 30 days**. Default OpenShift user-workload
Prometheus retention is well under that, and this chart ships **no recording rules and no
burn-rate alerts**. Either the windows come down to what retention supports, or the chart
grows recording rules and the targets move to Thanos. **Unresolved — O10 below.** It is
recorded rather than quietly shipped, because an SLO nobody can compute is not an SLO.

---

## Open questions

Closed by the capture:

| ID | Question | Answer |
|----|----------|--------|
| O1 | `handler` values | `base`, `blob`, `blob_upload`, `blob_upload_chunk`, `manifest` with traffic; `catalog` and `tags` also registered. Not exhaustive from traffic alone. |
| O2 | KSM dependency? | **Avoided.** Story 2.3 rebuilt on `process_start_time_seconds` + cAdvisor; KSM rule optional, off. |
| O3 | `type` values | 18 captured; threshold map dropped for a 5-type reactive allow-list (O8). |
| O4 | `status` values | `success`, `fail`, `stop` — lowercase, from source. Not the `Status` enum. |
| O5 | Scan job type? | **Yes** — `IMAGE_SCAN`, 17 successes captured. |
| O6 | `code` on the core? | **Yes** — docs stale. The mixin's defect is 4xx-lumping, dominated by normal `HEAD` 404s. |
| O7 | Is a citation enough to ship? | **No — deploy validation gates `status="fail"` and registry `5xx`.** The citation makes the selector correct; only a real failure proves the rule. |
| O8 | 18-type threshold map? | **Dropped** — 17 of 18 types are idle in the capture, so there is nothing to set them from. |

Still open, for the approval gate:

| ID | Question |
|----|----------|
| ~~O9~~ | **RESOLVED 2027-01-02 (owner): ship the `Probe` CR here**, defaulted off with the target as a required value. Built — `templates/prometheus/probes/harbor-probe.yaml` plus `HarborUnreachable` and `HarborCertExpiringSoon`. |
| O10 | 30-day SLO windows exceed default UWM retention. Shorten the windows, add recording rules, or target Thanos? |
| O11 | `harbor_statistics_*` is undocumented upstream. Safe to build panels on across Harbor upgrades, or a liability? |
| O12 | Story 5.2 — cost option (c), an absence-of-success check on the Trivy DB mirror. Is there a mirror job to watch, or is this blocked on the install that supplies it? |

---

## Proposed build order

| Order | Stories | Rationale |
|-------|---------|-----------|
| 0 | **0.1** | Nothing else works until the scrape path is a checked prerequisite |
| 1 | 1.1, 2.1, 2.2 | Can people pull, which part is broken, are we receiving data |
| 2 | 1.2, 1.3, 1.4 | Latency, the token path, and pushes |
| 3 | 5.1, 5.3 | The product promise, and a one-rule posture check |
| 4 | 2.3, 3.2, 4.1, 4.2 | Restarts and saturation, job failures, storage, quota |
| 5 | 3.1 | Queue staleness, reactive types only |
| 6 | 4.3 | Growth panels |
| 7 | 6.1 | Outside-in, pending O9 |

## Scope decisions

- **The chart ships `ServiceMonitor`s defaulted off, and says loudly that exactly one of the
  two charts' must be on.** Two charts scraping one workload doubles every rate with no error
  anywhere. They must target this chart's endpoints — per-part port 8001 `/metrics`, not the
  documented `?comp=` form.
- **No rule selects a label value that is neither captured nor cited — and the gate now
  enforces it.** `check_metrics.py` checks label values; `check_metrics_selftest.sh` proves
  it fails on the wrong ones.
- **Error-rate alerts select `5..` only.**
- **The chart takes no dependency on the install that supplies Harbor's database, cache and Route.** The database and cache are watched
  through `harbor_up` — Harbor's own view. Watching CloudNativePG and Valkey properly belongs
  to their charts. One chart, one mechanism.
- **Two alerts dropped during review** (`HarborCoreSaturated`, `HarborJobQueueGrowing`) and
  one metric demoted to dashboard-only (`harbor_health`). Recorded rather than deleted, so
  the reasoning survives.

---

## Status summary

All approved 2027-01-02. "Built" means the template, its unit test and its dashboard
panels are in the chart and `./tests/validate.sh` is green.

| Story | Title | Alerts shipped | Status |
|-------|-------|----------------|--------|
| 0.1 | Will this chart see anything at all? | — (README + NOTES.txt + defaults) | ✅ Built |
| 1.1 | Is the registry serving pulls at all? | `HarborPullErrorRate`, `HarborRegistryErrorRate` | ✅ Built |
| 1.2 | Are pulls fast enough to not break deploys? | `HarborRegistrySlowManifests` | ✅ Built |
| 1.3 | Is the token path healthy? | `HarborCoreSlow` | ✅ Built |
| 1.4 | Can the factory still push? | `HarborPushErrorRate` | ✅ Built |
| 2.1 | Which part of Harbor is broken? | `HarborComponentDown`, `HarborComponentDegraded` | ✅ Built |
| 2.1a | Is a pull-path part simply *gone*? | `HarborPartUnreachable` | ✅ Built — **found by the e2e** |
| 2.2 | Is the thing that tells us about Harbor still alive? | `HarborMetricsAbsent`, `HarborScrapeTargetDown`, `HarborExporterErroring` | ✅ Built |
| 2.3 | Is a Harbor pod crash-looping? | `HarborPodRestarting`; `HarborRegistryMemoryHigh` + `HarborDegradedRedundancy` (KSM, off) | ✅ Built |
| 3.1 | Is the job queue draining? | `HarborJobQueueStalled` | ✅ Built |
| 3.2 | Are jobs failing? | `HarborJobFailureRate`, `HarborJobNoSuccess` | ✅ Built |
| 4.1 | Is the object store holding up? | `HarborStorageSlow` | ✅ Built |
| 4.2 | Is a project about to stop accepting pushes? | `HarborProjectQuotaNearlyFull`, `HarborProjectQuotaExceeded` | ✅ Built |
| 4.3 | How fast is the registry growing? | none, by design — panels only | ✅ Built |
| 5.1 | Are images actually being scanned? | `HarborScansNotRunning`, `HarborScanFailureRate` | ✅ Built |
| 5.2 | Is the vulnerability database stale? | **none possible** | ❌ Deferred — no metric exists |
| 5.3 | Has the security posture drifted? | `HarborSelfRegistrationEnabled` | ✅ Built |
| 6.1 | Can a client outside the cluster actually pull? | `HarborUnreachable`, `HarborCertExpiringSoon` (off until `probe.target` is set) | ✅ Built |

**26 alerts, 27 dashboard panels in 8 rows, 10 offline validation layers, 23 mutation
cases, and a 10-check e2e against a live Harbor.**

### Two bugs the gate caught during the build, worth recording

1. **`grafana.instanceSelector` merged instead of replacing.** The default lived in
   `values.yaml`, so a per-cluster override of `{dashboards: harbor}` rendered as
   `{app: grafana, dashboards: harbor}` — which is an AND, matches **no** Grafana, and
   imports nothing while reporting no error. The default now lives in the template and
   `values.yaml` ships `{}`. Layer 9 exists for precisely this and found it.
2. **`HarborRegistryMemoryHigh`'s join matched nothing.** cAdvisor's series carry
   `{namespace, pod, container}`; kube-state-metrics' carry those **plus `resource`**, and
   PromQL's default matching needs identical label sets. The obvious form silently matched
   zero series. Fixed with an explicit `on(namespace, pod, container)`.

Neither would have been visible by reading the templates.

---

## Sources

- Harbor metrics reference, 2.16.0/edge — <https://goharbor.io/docs/edge/administration/metrics/>
  (stale in three places; see "What the capture and the review changed")
- Harbor job status values — `src/jobservice/runner/redis.go` at `v2.16.0`, lines 128–155
- Harbor job status enum (**not** what the metric emits) — `src/jobservice/job/status.go`
- Harbor's own example dashboard — `contrib/grafana-dashboard/metrics-example.json`
- Harbor monitoring mixin — <https://monitoring.mixins.dev/harbor/>, source
  <https://github.com/grafana/jsonnet-libs/tree/master/harbor-mixin>
- Community dashboards — grafana.com
  [15792](https://grafana.com/grafana/dashboards/15792-harbor/),
  [19716](https://grafana.com/grafana/dashboards/19716-harbor-overview/)
- This capture — `tests/fixtures/README.md`
- The hardened Harbor chart's design ledger (`charts/harbor/chart.yaml` in
  `stakater/hardened-images`)
