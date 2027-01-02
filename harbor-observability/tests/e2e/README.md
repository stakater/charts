# e2e — the tests that actually run the chart

Everything else under `tests/` is offline. It proves the chart renders, parses, and
references metric names and label values that exist **in a file on disk**. None of it can
prove a selector will *match a live series at the moment an alert needs it*.

That distinction is not academic. Every bug in the list below passed the full offline gate —
`helm lint`, `promtool check rules`, `promtool test rules`, the metric-reality gate with its
468 captured label-value triples, `kubeconform`, and a 23-case mutation test — and was found
only by running the chart against a real Prometheus watching a real Harbor.

## What running it found

| Bug | Why the offline gate could not see it |
|---|---|
| **A total core outage raised no critical alert.** Harbor's exporter reports component health by polling the core, so scaling the core to zero removed **all eight** `harbor_up` series — `HarborComponentDown` had nothing to match, and `HarborPullErrorRate`'s metrics vanished with the core too. Only a *warning* was left. | The selectors were all correct. The metric simply stops existing in that state, and no fixture can show you that. |
| **`HarborJobNoSuccess` and `HarborScansNotRunning` were silent on their own worst case.** `sum(increase(...)) == 0` over an **absent** series is an empty vector, not 0. | The unit test written beside each rule injected the very series whose absence was the bug. |
| **The headline "Pull success rate" panel read "No data"** on a healthy registry with live traffic. | Same empty-vector shape: no 5xx series means an empty numerator means an empty ratio. A panel query that *parses* tells you nothing about what it returns. |
| **The "Reachable from outside?" stat rendered a green "No data"** when the probe was simply off. | Only visible to a human looking at a rendered dashboard. |

The first of those is the reason `HarborPartUnreachable` exists.

## Running it

```bash
# against an existing Harbor, reusing an installed kube-prometheus-stack
SKIP_STACK=1 HARBOR_NS=harbor HARBOR_RELEASE=ct-harbor ./tests/e2e/run.sh

# full run, installing the monitoring stack, with screenshots
SHOTS=1 ./tests/e2e/run.sh
```

Needs a cluster with **Harbor already running** — this chart observes Harbor, it does not
install it — plus `kubectl`, `helm`, `docker`, `python3` and `curl`. Takes roughly 15
minutes, most of it waiting out real `for` windows, which is the point: an alert that fires
instantly in a unit test may not survive its own `for` against real scrape intervals.

| File | |
|---|---|
| `run.sh` | the ten checks below |
| `values.yaml` | the chart's values for the run (monitors on, KSM alerts on, a low ratio floor so scenarios are drivable) |
| `kps-values.yaml` | kube-prometheus-stack, watching all namespaces with no label selector, so the chart's objects are picked up **as shipped** |
| `screenshot.sh` | headless Chrome in Docker; no local browser needed |
| `.out/` | rules dump and screenshots, gitignored |

## The checks

1. **Preconditions** — Harbor is present under the expected release name.
2. **Monitoring stack** — including the grafana-operator CRDs, because the chart ships a
   `GrafanaDashboard` CR and the install fails without them. Worth asserting: it is a
   prerequisite the README has to state.
3. **Install** against the live Harbor.
4. **Every Harbor scrape target is UP.** A `ServiceMonitor` whose selector or port name
   matches nothing renders, validates and scrapes nothing — silently. This is the only check
   that can tell the two apart.
5. **Every rule is LOADED and healthy in Prometheus**, not merely rendered.
6. **Every selector in every rule matches live series** — or is on an explicit list of
   states that *should* be absent on a healthy Harbor (`code=~"5.."`, `status="fail"`,
   `self_registration="true"`, the probe). Anything else coming back empty is treated as a
   defect, because that is the `status="failed"` / `driver="s3"` / `method="GET"` class of
   silent no-op. **A new empty selector fails the run rather than being waved through.**
7. **Scenario: a pull-path part scaled to zero.** Asserts `HarborPartUnreachable` fires
   critical — *and* asserts that `HarborComponentDown` stays silent, because documenting
   that silence is the only way it stays understood. If the exporter's behaviour ever
   changes so that `harbor_up` survives a core outage, this check fails and tells you to
   revisit the alert.
8. **Scenario: recovery.** The alert must resolve. Only three alerts have resolution
   coverage in the unit tests; this adds the real one.
9. **Scenario: a non-pull-path part down.** Trivy going away must raise a *warning* and must
   **not** raise a critical — the severity split asserted against a real outage rather than
   a synthetic series.
10. **The headline SLI reads a number, not "No data"**, on a healthy registry.

## Three bugs this e2e found in itself

Worth recording, because each made the run report success or failure for the wrong reason —
the same class of fault the chart's own gate kept hitting.

1. **It asserted the SLI without generating traffic.** With no requests in the window the
   *denominator* is empty, so no numerator fallback can help. ("No data" is in fact the right
   reading for a registry nobody is using.) Traffic generation was added — and then had to be
   moved *ahead of check 5*, which needs it just as much.
2. **The traffic generator produced no traffic — twice, each time for a different reason,
   and each time reporting success.**
   - `crane catalog` is **UNAUTHORIZED** against Harbor even as admin (it answers
     `unauthorized to list catalog`, because Harbor gates the registry catalog separately),
     so discovery through `/v2/_catalog` yielded an empty list. The run reported "330s of
     traffic" and left checks 5 and 9 failing for want of any requests at all.
   - Moving discovery to Harbor's own API fixed that, but doing it **inside** the traffic
     pod meant three levels of shell quoting, and the `crane manifest` call was silently
     mangled: the next run produced only `v2_tags` series and still no `v2_manifest`.
     Discovery now happens in the e2e shell and the pod receives a plain list through env
     vars, with one level of quoting.

   The generator now **fails loudly** if no `v2_manifest`/`v2_blob` traffic appears, instead
   of letting every later check pass vacuously. That assertion is the only reason the second
   failure was visible at all.
3. **It did not restore state on exit.** Killed mid-scenario, it left the core at zero, and
   the next run spent five minutes failing a target check because of it. Every scale-down is
   now recorded and restored on any exit, including an interrupt.

## Check 5 is traffic-dependent, and that is a real limitation

A Prometheus counter that has never been incremented **does not exist**, and Harbor's core
resets its counters on every restart. So check 5 cannot distinguish "this selector is wrong"
from "nobody has pulled from this registry since the core last started".

Step 4b drives real pulls before check 5 for exactly that reason — it was added after the
first run failed two core selectors for no reason other than that the registry had been idle
since the previous scenario restarted the core. A check that depends on incidental traffic is
a flaky check.

This still leaves a gap: selectors for endpoints the traffic generator does not exercise
(pushes, garbage collection, replication) are only as well covered as the traffic is. If you
add an alert on a new endpoint, extend `generate_traffic` to hit it, or the check will pass
vacuously for that selector.

## What it still does not cover

Honest list, so nobody reads a green run as more than it is:

- **No real 5xx or failed job is produced.** `status="fail"` and a registry `5xx` are still
  cited from Harbor's source rather than ever observed. Forcing them needs a second Harbor
  to replicate to, or a fault injector in front of the registry.
- **21 of 26 alerts have no resolution assertion** anywhere, here or in the unit tests.
- **Thresholds are not validated.** Every number in `values.yaml` is still a placeholder
  from a one-replica kind cluster; this run proves the *shape* of each alert, not that its
  threshold is right for a production registry.
- **The upstream `goharbor/harbor-helm` path is untested.** The README claims support; the
  fixtures and this run both use the hardened chart only.
- **Single replica of each part**, so nothing about cross-pod aggregation is exercised —
  which matters most for the core's summary quantiles.
