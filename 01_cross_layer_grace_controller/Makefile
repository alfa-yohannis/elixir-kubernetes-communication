# One-command reproduction for the grace-convergence controller artifact.
# Run from the project root (the folder containing code/, paper/, data/, figures/).
# Note: NEVER run `pkill -f '...@127.0.0.1'` around the experiments (it kills your own shell, exit 144).

ELIXIR := MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run
PY     ?= python3

.PHONY: help deps test cluster-test experiments figures paper reproduce clean

help:            ## Show the list of targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  %-14s %s\n", $$1, $$2}'

deps:            ## Install dependencies (Elixir + Python)
	cd code/app && mix deps.get
	$(PY) -m pip install -r code/analysis/requirements.txt

test:            ## Unit tests (grace policy + Probe/EWMA + property)
	cd code/app && mix test

cluster-test:    ## 2-node BEAM cluster integration tests (:peer)
	cd code/app && MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix test --only cluster

experiments:     ## Run all BEAM experiments -> data/*.csv
	cd code/app && $(ELIXIR) harness/run.exs
	cd code/app && $(ELIXIR) harness/sweep.exs
	cd code/app && $(ELIXIR) harness/repeats.exs
	cd code/app && $(ELIXIR) harness/scale.exs
	cd code/app && $(ELIXIR) harness/presence.exs
	cd code/app && $(ELIXIR) harness/multinode.exs

figures:         ## Render the figures from data/*.csv -> figures/*.pdf
	$(PY) code/analysis/plot.py

paper:           ## Build the paper (XeLaTeX)
	cd paper && latexmk -xelatex -interaction=nonstopmode main.tex

reproduce: deps test experiments figures paper  ## Full pipeline (except the Kubernetes experiments)

clean:           ## Clean the LaTeX build
	cd paper && latexmk -C
