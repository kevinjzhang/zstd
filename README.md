# zstd `--adapt` benchmarks for PR #5200

Graphs and raw results of `--adapt` before PR #5200 (`44f70203f`) and after it, on real Linux hosts.
Images are embedded in the PR description ; this branch only hosts them, it's not meant to be merged.

- `S1.png` ... `S9.png` : input throughput and compression level over time, per scenario (median of 3 runs per build)
- `summary.png` : average throughput and compression ratio, before and after
- `results/` : raw results of `tests/adapt_bench.py --save`, re-render with `adapt_bench.py --load` or `plot_pr.py`
- `bench.sh` : the script which ran the scenarios (needs root for cgroup limits and a loop device)
- `plot_pr.py` : the graphs (`plot_pr.py OUTDIR results/S*.json`, needs matplotlib)
