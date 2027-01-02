#!/usr/bin/env python3
"""
Metric-reality gate for harbor-observability.

Extracts every metric reference made by the chart (PrometheusRule expressions and
GrafanaDashboard panel queries) and checks FOUR things:

  1. EXTERNAL metric NAMES (e.g. harbor_up) must appear in
     tests/metrics-allowlist.captured.txt — captured from a real Harbor (tests/fixtures/)
     — or in tests/metrics-allowlist.documented.txt with a citation. A reference to a
     metric in neither fails: either it is a typo, or it does not exist on this build.

  2. LABEL VALUES. Every `metric{label="value"}` matcher must name a (metric, label,
     value) triple that was CAPTURED in the fixtures, or is listed in
     tests/label-values.documented.txt with a source citation. A `label=~"re"` matcher
     must match at least one known value.

     This layer exists because it is the one that actually bites. Harbor's
     harbor_jobservice_task_total reports status="fail", NOT the "Error" of its own
     job-status enum; registry handlers are lowercase `get` while the core's methods are
     uppercase `GET`; storage actions are capitalised `GetContent`; the driver is
     `s3aws`, not `s3`. Every one of those is a selector that renders, lints, parses,
     passes `promtool check rules`, and passes a unit test written beside it — while
     matching no production series, forever, with nothing reporting a fault. A
     name-only gate cannot see any of them.

  3. INTERNAL recording-rule names (contain ':') must be DEFINED by one of our own
     recording rules — catches a dangling reference between an alert and its recording
     rule.

  4. __name__=~ regex selectors must match at least one known metric.

This proves *consistency* and *membership*, not that a live query returns data — that is
what the e2e (a real scrape, with real things broken) is for.

Usage:
  python3 check_metrics.py --rules <rendered.yaml> --dashboard <dashboard.json> \
      --allowlist tests/metrics-allowlist.captured.txt \
      --documented tests/metrics-allowlist.documented.txt \
      --label-values tests/label-values.captured.txt \
      --label-values-documented tests/label-values.documented.txt [--list]
"""
import argparse, json, re, sys

# PromQL functions + aggregation operators + keywords. Identifiers in these sets are
# never metric names. Kept explicit so an unknown function surfaces as a "metric" and
# gets caught rather than silently ignored.
PROMQL_FUNCS = {
    "abs","absent","absent_over_time","ceil","changes","clamp","clamp_max","clamp_min",
    "day_of_month","day_of_week","day_of_year","days_in_month","delta","deriv","exp",
    "floor","histogram_quantile","histogram_count","histogram_sum","holt_winters","hour",
    "idelta","increase","irate","label_join","label_replace","ln","log2","log10","minute",
    "month","predict_linear","rate","resets","round","scalar","sgn","sort","sort_desc",
    "sqrt","time","timestamp","vector","year","quantile_over_time","avg_over_time",
    "min_over_time","max_over_time","sum_over_time","count_over_time","stddev_over_time",
    "stdvar_over_time","last_over_time","present_over_time","group",
    # aggregation operators
    "sum","min","max","avg","stddev","stdvar","count","count_values","bottomk","topk",
    "quantile",
}
KEYWORDS = {
    "by","without","on","ignoring","group_left","group_right","offset","bool","and","or",
    "unless","le","inf","nan","start","end","atan2",
}
IGNORE = PROMQL_FUNCS | KEYWORDS

IDENT = re.compile(r"[a-zA-Z_:][a-zA-Z0-9_:]*")
# __name__="x" (exact) or __name__=~"regex" selectors — these reference metrics by name
# from inside a label matcher, so they must be pulled out before clean() strips braces.
NAME_SELECTOR = re.compile(r'__name__\s*(=~|=)\s*"([^"]+)"')


def name_selectors(expr: str):
    """Yield (op, value) for __name__ selectors: op is '=' (exact) or '=~' (regex)."""
    return NAME_SELECTOR.findall(expr)


def clean(expr: str) -> str:
    """Strip the parts of a PromQL expression that are not metric references."""
    expr = re.sub(r'"(?:\\.|[^"\\])*"', " ", expr)      # double-quoted strings
    expr = re.sub(r"'(?:\\.|[^'\\])*'", " ", expr)      # single-quoted strings
    expr = re.sub(r"\{[^}]*\}", " ", expr)               # {label="..."} matchers
    expr = re.sub(r"\[[^\]]*\]", " ", expr)              # [5m] ranges
    # aggregation/vector-matching label lists: by (a,b), without(x), on(y), group_left(z)
    expr = re.sub(
        r"\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^)]*\)", " ", expr
    )
    return expr


# A metric reference carrying label matchers: NAME{ ... }. Captures the name and the
# raw matcher body so label_selectors can pick the body apart.
METRIC_WITH_LABELS = re.compile(r"\b([a-zA-Z_][a-zA-Z0-9_]*)\s*\{([^}]*)\}")
# One matcher inside the braces: label, operator, quoted value.
ONE_MATCHER = re.compile(r'\b([a-zA-Z_][a-zA-Z0-9_]*)\s*(=~|!~|!=|=)\s*"((?:\\.|[^"\\])*)"')

# Labels Prometheus itself attaches at scrape time, or that the operator relabels in.
# They are never in a raw /metrics read, so the fixtures cannot witness them and a gate
# that demanded it would reject every correct rule.
SCRAPE_LABELS = {
    "job", "instance", "namespace", "pod", "service", "endpoint", "container",
    "node", "prometheus", "cluster", "__name__", "pod_name", "deployment",
}


def label_selectors(expr: str):
    """Yield (metric, label, op, value) for every label matcher attached to a metric."""
    for m in METRIC_WITH_LABELS.finditer(expr):
        metric, body = m.group(1), m.group(2)
        for lm in ONE_MATCHER.finditer(body):
            label, op, value = lm.group(1), lm.group(2), lm.group(3)
            if label in SCRAPE_LABELS:
                continue
            yield metric, label, op, value


def load_triples(paths):
    """Load `metric label=value` lines into {(metric, label): {value, ...}}."""
    out = {}
    for p in paths:
        for line in open(p):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            try:
                metric, rest = line.split(None, 1)
                label, value = rest.split("=", 1)
            except ValueError:
                raise SystemExit(f"{p}: cannot parse {line!r}; want `metric label=value`")
            out.setdefault((metric, label.strip()), set()).add(value.strip())
    return out


def check_label_values(exprs, captured, documented):
    """Check every label matcher against the captured/documented triples."""
    errors, doc_hits, ok = [], [], 0
    for e in exprs:
        for metric, label, op, value in label_selectors(e):
            key = (metric, label)
            cap_vals = captured.get(key, set())
            doc_vals = documented.get(key, set())
            known = cap_vals | doc_vals
            if not known:
                # The label was never seen on this metric at all. Harbor's own docs get
                # this wrong (they list `operation` on harbor_core_http_inflight_requests,
                # which carries no labels), so it is worth failing on.
                errors.append(
                    f"  UNKNOWN LABEL: {metric}{{{label}=...}} — the fixtures show no "
                    f"`{label}` label on {metric}, and none is documented")
                continue
            if op in ("=", "!="):
                if value in cap_vals:
                    ok += 1
                elif value in doc_vals:
                    doc_hits.append(f"{metric}{{{label}=\"{value}\"}}")
                    ok += 1
                else:
                    errors.append(
                        f"  UNKNOWN LABEL VALUE: {metric}{{{label}=\"{value}\"}} — not "
                        f"captured and not documented. Known: "
                        f"{', '.join(sorted(known)) or '(none)'}")
            else:  # =~ / !~  — anchored, as PromQL anchors them
                try:
                    rx = re.compile("^(?:" + value + ")$")
                except re.error as exc:
                    errors.append(f"  BAD LABEL REGEX: {metric}{{{label}=~\"{value}\"}} ({exc})")
                    continue
                if any(rx.match(v) for v in known):
                    ok += 1
                else:
                    errors.append(
                        f"  LABEL REGEX MATCHES NOTHING: {metric}{{{label}=~\"{value}\"}} "
                        f"— no known value matches. Known: {', '.join(sorted(known))}")
    return errors, doc_hits, ok


def metrics_in(expr: str):
    """Yield candidate metric names from one expression."""
    s = clean(expr)
    for m in IDENT.finditer(s):
        name = m.group(0)
        # function-position identifier (immediately followed by '(') -> a function call
        rest = s[m.end():]
        if rest.lstrip().startswith("("):
            if name not in IGNORE:
                # an unknown function call we don't recognise - report so it's reviewed
                yield ("func?", name)
            continue
        if name in IGNORE:
            continue
        if name.replace(".", "").isdigit():
            continue
        yield ("metric", name)


def load_rule_exprs(path):
    import yaml
    exprs, defined = [], set()
    with open(path) as f:
        for doc in yaml.safe_load_all(f):
            if not doc or doc.get("kind") != "PrometheusRule":
                continue
            for g in doc["spec"].get("groups", []):
                for r in g.get("rules", []):
                    if "expr" in r:
                        exprs.append(r["expr"])
                    if "record" in r:
                        defined.add(r["record"])
    return exprs, defined


def load_dashboard_exprs(path):
    exprs = []
    def walk(panels):
        for p in panels or []:
            for t in p.get("targets", []) or []:
                if t.get("expr"):
                    exprs.append(t["expr"])
            if p.get("panels"):
                walk(p["panels"])
    walk(json.load(open(path)).get("panels", []))
    return exprs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rules", required=True)
    ap.add_argument("--dashboard", required=True)
    ap.add_argument("--allowlist", action="append", default=[],
                    help="CAPTURED metric set (real /metrics from the pinned fixtures). Repeatable.")
    ap.add_argument("--documented", action="append", default=[],
                    help="metrics confirmed in upstream docs but not emitted by the pinned "
                         "rig (different source / Phase 2 / Upjet / not exercised). Repeatable.")
    ap.add_argument("--label-values", action="append", default=[],
                    help="CAPTURED (metric, label, value) triples from the fixtures. Repeatable.")
    ap.add_argument("--label-values-documented", action="append", default=[],
                    help="label values confirmed from source/docs but not witnessed in the "
                         "fixtures; each needs a citation in the file. Repeatable.")
    ap.add_argument("--list", action="store_true", help="print referenced metrics and exit")
    a = ap.parse_args()

    rule_exprs, defined = load_rule_exprs(a.rules)
    dash_exprs = load_dashboard_exprs(a.dashboard)
    all_exprs = rule_exprs + dash_exprs

    external, internal, unknown_funcs = set(), set(), set()
    regex_name_pats = set()
    for e in all_exprs:
        for op, val in name_selectors(e):
            if op == "=~":
                regex_name_pats.add(val)
            else:
                external.add(val)  # exact __name__="x" is just a metric reference
        for kind, name in metrics_in(e):
            if kind == "func?":
                unknown_funcs.add(name)
            elif ":" in name:
                internal.add(name)
            else:
                external.add(name)

    if a.list:
        print("# External metrics referenced (must exist on the cluster):")
        for m in sorted(external):
            print(m)
        print("\n# __name__ regex patterns referenced (must match a real metric):")
        for p in sorted(regex_name_pats):
            print(p)
        print("\n# Internal recording-rule names referenced:")
        for m in sorted(internal):
            print(m)
        return 0

    def load(paths):
        s = set()
        for p in paths:
            for line in open(p):
                line = line.split("#", 1)[0].strip()
                if line:
                    s.add(line)
        return s

    captured = load(a.allowlist)
    documented = load(a.documented)
    known = captured | documented

    errors, doc_hits = [], []
    for m in sorted(external):
        if m in documented and m not in captured:
            doc_hits.append(m)
        elif m not in known:
            errors.append(f"  UNKNOWN METRIC: {m}  (not captured in fixtures, not in documented list — typo, or does not exist)")
    for m in sorted(internal):
        if m not in defined:
            errors.append(f"  DANGLING RECORDING REF: {m}  (referenced but no recording rule defines it)")
    for f in sorted(unknown_funcs):
        errors.append(f"  UNRECOGNISED FUNCTION: {f}  (review: real PromQL function, or a metric typo?)")

    # __name__=~ regex selectors: at least one known metric must match (anchored, like PromQL).
    pattern_hits = []
    for pat in sorted(regex_name_pats):
        try:
            rx = re.compile("^(?:" + pat + ")$")
        except re.error as e:
            errors.append(f"  BAD __name__ REGEX: {pat}  ({e})")
            continue
        matches = [m for m in known if rx.match(m)]
        if not matches:
            errors.append(f"  NO METRIC MATCHES __name__ pattern: {pat}  (typo, or no such metric captured/documented)")
        else:
            pattern_hits.append((pat, len(matches)))

    # Layer 2: label VALUES. The layer that catches status="failed" vs status="fail".
    lv_captured = load_triples(a.label_values)
    lv_documented = load_triples(a.label_values_documented)
    if lv_captured or lv_documented:
        lv_errors, lv_doc_hits, lv_ok = check_label_values(all_exprs, lv_captured, lv_documented)
        errors.extend(lv_errors)
    else:
        lv_doc_hits, lv_ok = [], 0
        errors.append(
            "  NO LABEL-VALUE GROUND TRUTH: pass --label-values; a name-only check cannot "
            "see a selector like status=\"failed\" that matches no series")

    if doc_hits:
        print(f"DOCUMENTED (real per upstream docs, not emitted by the pinned rig): {len(doc_hits)}")
        for m in doc_hits:
            print(f"  - {m}")
    if lv_doc_hits:
        print(f"DOCUMENTED LABEL VALUES (cited, not witnessed in the fixtures): {len(lv_doc_hits)}")
        for m in sorted(set(lv_doc_hits)):
            print(f"  - {m}")
    for pat, n in pattern_hits:
        print(f"PATTERN ok: {pat}  matches {n} known metric(s)")

    if errors:
        print("METRIC CHECK FAILED:")
        print("\n".join(errors))
        return 1
    n_captured = len([m for m in external if m in captured])
    print(f"METRIC CHECK OK: {n_captured}/{len(external)} external metrics CAPTURED in fixtures, "
          f"{len(doc_hits)} documented-upstream, {len(internal)} recording refs resolved, "
          f"{lv_ok} label matcher(s) resolved to a known value.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
