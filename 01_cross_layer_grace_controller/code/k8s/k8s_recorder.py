#!/usr/bin/env python3
"""Timestamped recorder of the Kubernetes objects involved in a pod termination.

Every PERIOD seconds it runs one `kubectl get` for the app pods, their EndpointSlices, ReplicaSets,
Deployments and StatefulSets, keeps only the fields that matter for the termination trace, and
appends one JSON line {"t": <unix seconds>, ...} to the output file. It stops when the file
<out>.stop exists. The trace analysis (trace_analyze.py) turns the snapshots into per-pod
timelines: when the DELETE was accepted, which grace the API server recorded for it
(metadata.deletionGracePeriodSeconds) versus the pod's own spec value, when the pod left the
Service endpoints, when its container terminated, and when the object disappeared.

Usage:  python3 k8s_recorder.py OUT.ndjson [selector] [period_s]

RECORDER_KUBECTL replaces the kubectl command, e.g. "docker exec grace2-control-plane kubectl
--kubeconfig /etc/kubernetes/admin.conf" to read the API server from inside the control-plane node
(trace_conditions.sh does this, so a netem delay on that node does not delay the snapshots).
"""
import json
import os
import subprocess
import sys
import time

out = sys.argv[1]
selector = sys.argv[2] if len(sys.argv) > 2 else "app=grace"
period = float(sys.argv[3]) if len(sys.argv) > 3 else 0.5
stop_file = out + ".stop"
kubectl = os.environ.get("RECORDER_KUBECTL", "kubectl").split()


def kget(kinds, extra=()):
    cmd = [*kubectl, "get", kinds, "-o", "json", *extra]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
    if r.returncode != 0:
        return []
    return json.loads(r.stdout).get("items", [])


def pod_view(p):
    md, sp, st = p["metadata"], p.get("spec", {}), p.get("status", {})
    cs = (st.get("containerStatuses") or [{}])[0]
    state = cs.get("state", {})
    term = state.get("terminated")
    ready = next((c.get("status") for c in st.get("conditions", []) if c.get("type") == "Ready"), None)
    return {
        "name": md["name"], "uid": md["uid"][:8],
        "rev": md.get("labels", {}).get("pod-template-hash")
        or md.get("labels", {}).get("controller-revision-hash"),
        "created": md.get("creationTimestamp"),
        "deletion_ts": md.get("deletionTimestamp"),
        "deletion_grace": md.get("deletionGracePeriodSeconds"),
        "spec_grace": sp.get("terminationGracePeriodSeconds"),
        "phase": st.get("phase"), "ip": st.get("podIP"), "ready": ready,
        "state": next(iter(state), None),
        "exit": term.get("exitCode") if term else None,
        "reason": term.get("reason") if term else None,
        "finished": term.get("finishedAt") if term else None,
        "restarts": cs.get("restartCount"),
    }


def eps_view(e):
    return [{"pod": (x.get("targetRef") or {}).get("name"),
             "ready": x.get("conditions", {}).get("ready"),
             "serving": x.get("conditions", {}).get("serving"),
             "terminating": x.get("conditions", {}).get("terminating")}
            for x in (e.get("endpoints") or [])]


def owner_view(o):
    md, sp, st = o["metadata"], o.get("spec", {}), o.get("status", {})
    return {
        "kind": o["kind"], "name": md["name"], "generation": md.get("generation"),
        "revision": md.get("annotations", {}).get("deployment.kubernetes.io/revision"),
        "template_grace": sp.get("template", {}).get("spec", {}).get("terminationGracePeriodSeconds"),
        "replicas": sp.get("replicas"), "ready": st.get("readyReplicas"),
        "update_revision": st.get("updateRevision"), "current_revision": st.get("currentRevision"),
        "created": md.get("creationTimestamp"),
    }


with open(out, "a") as f:
    while not os.path.exists(stop_file):
        t = time.time()
        try:
            pods = kget("pods", ["-l", selector])
            eps = kget("endpointslices", ["-l", "kubernetes.io/service-name=grace-headless"])
            owners = kget("replicasets,deployments,statefulsets", ["-l", selector])
            rec = {"t": round(t, 3),
                   "pods": [pod_view(p) for p in pods],
                   "eps": [x for e in eps for x in eps_view(e)],
                   "owners": [owner_view(o) for o in owners]}
            f.write(json.dumps(rec) + "\n")
            f.flush()
        except Exception as exc:  # keep recording through transient API errors
            f.write(json.dumps({"t": round(t, 3), "error": repr(exc)}) + "\n")
            f.flush()
        time.sleep(max(0.0, period - (time.time() - t)))
