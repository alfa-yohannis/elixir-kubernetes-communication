#!/usr/bin/env bash
# Coordinated node drain. Cordons NODE and marks the application pods on it with
# grace.io/evict=requested; the coordinator then evicts them one at a time, each with its own grace
# (deleteOptions.gracePeriodSeconds). Once they are gone, run the ordinary drain for everything else:
#   kubectl drain NODE --ignore-daemonsets --delete-emptydir-data
# A plain `kubectl drain` without this step also works, but its evictions carry no grace, so each
# application pod gets the template value (g_max) and its preStop hook drains until done.
#   usage: bash code/k8s/grace-drain.sh NODE [selector]
set -euo pipefail
NODE=$1
SEL=${2:-app=grace}
kubectl cordon "$NODE"
for p in $(kubectl get pods -l "$SEL" --field-selector "spec.nodeName=$NODE" -o name); do
  kubectl annotate "$p" grace.io/evict=requested --overwrite
done
echo "marked; the coordinator evicts them one at a time (kubectl logs deploy/grace-operator | grep COORD)"
