#!/usr/bin/env bash
# The control-plane delay, rate change and simultaneous drain traces (review comment 9), on the cluster
# of setup_v2.sh after run_traces_v2.sh. Each run restarts the coordinator, so every run starts without
# rate history. The last run combines a 300 ms control-plane delay, a rate drop from 10/s to 5/s after
# the first eviction, and a kubectl drain that starts at the second eviction.
#   bash code/k8s/run_conditions.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")/../.."
OUT=data/trace_cond_delay0   DELAY_MS=0   bash code/k8s/trace_conditions.sh
OUT=data/trace_cond_delay100 DELAY_MS=100 bash code/k8s/trace_conditions.sh
OUT=data/trace_cond_delay300 DELAY_MS=300 bash code/k8s/trace_conditions.sh
OUT=data/trace_cond_drain    DRAIN_DURING=1 bash code/k8s/trace_conditions.sh
OUT=data/trace_cond_combined DELAY_MS=300 RATE_AFTER=5 DRAIN_DURING=1 bash code/k8s/trace_conditions.sh
python3 code/k8s/trace_conditions_summary.py --csv data/results_k8s_conditions \
  data/trace_cond_delay0 data/trace_cond_delay100 data/trace_cond_delay300 data/trace_cond_drain \
  data/trace_cond_combined | tee data/trace_cond_summary.txt
