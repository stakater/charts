#!/usr/bin/env python3
"""Check which job scrapes each pod in tests/scrape-targets.yaml.

Usage: check_scrape_targets.py <rendered.yaml> <scrape-targets.yaml>

A pod is a target of a rendered Service whose selector its labels match, and of
every ServiceMonitor that selects that Service. The ServiceMonitor's keep and
drop relabelings then decide, as in Prometheus, whether the target stays. The
script fails when a pod is scraped as another job than the one it expects.
"""
import re
import sys

import yaml


def meta_labels(pod_labels):
    return {"__meta_kubernetes_pod_label_" + re.sub(r"[^a-zA-Z0-9_]", "_", k): v
            for k, v in pod_labels.items()}


def kept(relabelings, labels):
    for r in relabelings:
        action = r.get("action", "replace")
        if action not in ("keep", "drop"):
            continue
        value = r.get("separator", ";").join(labels.get(s, "") for s in r["sourceLabels"])
        matched = re.fullmatch(r.get("regex", "(.*)"), value) is not None
        if matched == (action == "drop"):
            return False
    return True


def job(relabelings):
    for r in relabelings:
        if r.get("action", "replace") == "replace" and r.get("targetLabel") == "job":
            return r["replacement"]
    raise SystemExit("a ServiceMonitor endpoint does not pin the job label")


def subset(want, have):
    return all(have.get(k) == v for k, v in want.items())


docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
services = [d for d in docs if d["kind"] == "Service"]
monitors = [d for d in docs if d["kind"] == "ServiceMonitor"]
pods = yaml.safe_load(open(sys.argv[2]))["pods"]

failures = 0
for pod in pods:
    jobs = set()
    for svc in services:
        if not subset(svc["spec"]["selector"], pod["labels"]):
            continue
        for sm in monitors:
            if sm["metadata"]["namespace"] != svc["metadata"]["namespace"]:
                continue
            if not subset(sm["spec"]["selector"]["matchLabels"], svc["metadata"]["labels"]):
                continue
            for ep in sm["spec"]["endpoints"]:
                if kept(ep.get("relabelings", []), meta_labels(pod["labels"])):
                    jobs.add(job(ep["relabelings"]))
    want = {pod["job"]} if pod["job"] else set()
    if jobs != want:
        failures += 1
        print(f"FAIL {pod['name']}: scraped as {sorted(jobs) or 'nothing'}, want {sorted(want) or 'nothing'}")
if failures:
    sys.exit(1)
print(f"{len(pods)} pods scraped as expected")
