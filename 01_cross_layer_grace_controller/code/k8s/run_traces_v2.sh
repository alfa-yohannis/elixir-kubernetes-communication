#!/usr/bin/env bash
# The revised design's Kubernetes runs, after setup_v2.sh. The coordinator keeps its rate history from
# one run to the next unless a run restarts it (RESTART_COORD=1), and the drain trace and the fault
# checks restart it themselves (kubectl drain evicts it; F1 deletes it), so the order matters for the
# first grace of each run. This is the order of the paper's runs. (The paper's drain trace is a rerun
# made after the fault checks; the first run, in data/superseded/trace_drain_run1, lost the
# coordinator's log when the drain evicted the coordinator.)
#   bash code/k8s/run_traces_v2.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")/../.."
OUT=data/trace_v2_cold BACKLOGS="50 150 300" RESTART_COORD=1 bash code/k8s/trace_v2.sh
OUT=data/trace_v2_warm BACKLOGS="300 150 50" RESTART_COORD=0 bash code/k8s/trace_v2.sh
OUT=data/trace_v2_beyond BACKLOGS="0 0 1500" RESTART_COORD=0 TIMEOUT_S=900 bash code/k8s/trace_v2.sh
OUT=data/trace_faults_v2 bash code/k8s/trace_faults_v2.sh
OUT=data/trace_drain bash code/k8s/trace_drain.sh
OUT=data/k8s_coord_overhead.txt bash code/k8s/coord_overhead.sh
