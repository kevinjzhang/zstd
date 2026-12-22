"""Graphs of adapt_bench.py results for PR #5200 : before vs after, per scenario, and a summary.
usage : plot_pr.py OUTDIR results/S1.json ... [--machine S1=TEXT ...]"""

import argparse
import json
import os

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.ticker import MaxNLocator

MiB = 1 << 20
AFTER, BEFORE, FIXED = "#2a78d6", "#eb6834", "#898781"
INK, INK2, GRID = "#0b0b0b", "#52514e", "#e1e0d9"
NAMES = {"before": "before #5200", "after": "after #5200"}

plt.rcParams.update({
    "font.family": "sans-serif", "font.size": 10.5, "axes.edgecolor": "#c3c2b7", "axes.labelcolor": INK2,
    "xtick.color": INK2, "ytick.color": INK2, "axes.spines.top": False, "axes.spines.right": False,
    "axes.grid": True, "grid.color": GRID, "grid.linewidth": 0.8, "axes.axisbelow": True,
    "figure.facecolor": "white", "axes.facecolor": "white", "savefig.dpi": 160,
})


def median_run(runs):
    ranked = sorted(runs, key=lambda r: r["in"] / r["wall"])
    return ranked[(len(ranked) - 1) // 2]


def pick(results):
    runs = results["runs"]
    out = {}
    for name in ("before", "after"):
        group = [r for r in runs if r["name"] == name and r["adaptive"]]
        if group:
            out[name] = (median_run(group), len(group))
    fixed = [r for r in runs if not r["adaptive"]]
    if fixed:
        best = max(r["in"] / r["wall"] for r in fixed)
        # among fixed levels within 2% of the best throughput, the one which compresses most
        out["fixed"] = (max((r for r in fixed if r["in"] / r["wall"] >= 0.98 * best), key=lambda r: r["in"] / r["out"]), 1)
    return out


def throughput(run, window):
    """centered moving average of input throughput, MiB/s"""
    s = run["samples"]
    t = [p[0] for p in s]
    x = [p[1] for p in s]

    def at(tt):   # bytes in at time tt, interpolated
        if tt <= t[0]:
            return x[0]
        if tt >= t[-1]:
            return x[-1]
        lo, hi = 0, len(t) - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            if t[mid] <= tt:
                lo = mid
            else:
                hi = mid
        f = (tt - t[lo]) / (t[hi] - t[lo]) if t[hi] > t[lo] else 0
        return x[lo] + f * (x[hi] - x[lo])

    end = t[-1]
    times, rates = [], []
    step = 0.25
    tt = 0.0
    while tt <= end:
        a, b = max(0.0, tt - window / 2), min(end, tt + window / 2)
        if b - a > 0:
            times.append(tt)
            rates.append((at(b) - at(a)) / (b - a) / MiB)
        tt += step
    return times, rates


def levels_steps(run):
    lv = run["levels"]
    if not lv:
        return [], []
    t = [p[0] for p in lv] + [run["wall"]]
    y = [p[1] for p in lv] + [lv[-1][1]]
    return t, y


def schedule_period(text):
    parts = str(text).split(",")
    if len(parts) > 1 and all(":" in p for p in parts):
        return sum(float(p.split(":")[1]) for p in parts)
    return 0


def stats(run):
    return run["in"] / MiB / run["wall"], run["in"] / max(run["out"], 1)


def scenario_figure(results, machine, path):
    sc = results["scenario"]
    picked = pick(results)
    longest = max(r["wall"] for r, _ in picked.values())
    window = max(3.0, longest / 40, schedule_period(sc["in_rate"]), schedule_period(sc["out_rate"]) / 2)

    fig, (ax, axl) = plt.subplots(2, 1, figsize=(9.6, 6.4), sharex=True, gridspec_kw={"height_ratios": [3, 1.25], "hspace": 0.12})
    series = [("fixed", FIXED), ("before", BEFORE), ("after", AFTER)]
    peak_all = []
    for key, color in series:
        if key not in picked:
            continue
        run, n = picked[key]
        t, r = throughput(run, window)
        tp, ratio = stats(run)
        if key == "fixed":
            label = f"fixed level {run['label'].lstrip('-')} (reference) : {tp:.1f} MiB/s, ratio {ratio:.2f}"
            ax.plot(t, r, color=color, lw=1.4, ls=(0, (4, 3)), label=label, zorder=2)
        else:
            label = f"{NAMES[key]} --adapt : {tp:.1f} MiB/s, ratio {ratio:.2f}"
            ax.plot(t, r, color=color, lw=2.0, label=label, zorder=3)
            ax.plot([run["wall"]], [r[-1] if r else 0], "o", ms=5, color=color, zorder=4)
            lt, ly = levels_steps(run)
            axl.step(lt, ly, where="post", color=color, lw=1.8)
        peak_all += r
    ordered = sorted(peak_all)
    cap = ordered[int(len(ordered) * 0.98)] * 1.15 if ordered else 1
    ax.set_ylim(0, cap)
    if ordered and ordered[-1] > cap:
        ax.text(1.0, 1.0, f"start-up peaks up to {ordered[-1]:.0f} MiB/s clipped ", transform=ax.transAxes,
                ha="right", va="top", fontsize=8.5, color=INK2)
    ax.set_ylabel("Input throughput (MiB/s)", color=INK)
    handles, labels = ax.get_legend_handles_labels()
    order = [labels.index(l) for l in sorted(labels, key=lambda l: ("after" not in l, "before" not in l))]
    # header above the plot : title, machine, then the legend
    ax.legend([handles[i] for i in order], [labels[i] for i in order], loc="lower left", bbox_to_anchor=(0, 1.01),
              frameon=False, fontsize=9.5, labelcolor=INK, borderaxespad=0, handlelength=2.6)
    nb = len(labels)
    ax.text(0, 1.03 + 0.064 * nb, machine, transform=ax.transAxes, fontsize=9.5, color=INK2, va="bottom")
    ax.text(0, 1.03 + 0.064 * nb + 0.06, sc.get("title") or sc["data"], transform=ax.transAxes, fontsize=12.5,
            color=INK, fontweight="semibold", va="bottom")
    axl.set_ylabel("Compression\nlevel", color=INK)
    axl.yaxis.set_major_locator(MaxNLocator(integer=True, nbins=5))
    axl.set_xlabel("Time since start (s)", color=INK)
    axl.set_xlim(0, longest * 1.02)
    n = picked.get("after", (None, 1))[1]
    fig.text(0.125, 0.005, f"Median of {n} runs per build, ending at a dot. Throughput : input MiB/s, "
             f"{window:.0f} s moving average. Higher is better ; a run which ends earlier finished sooner.",
             fontsize=8.5, color=INK2)
    fig.savefig(path, bbox_inches="tight")
    plt.close(fig)
    return picked


def summary_figure(all_picked, path):
    rows = list(reversed(all_picked))   # first scenario on top
    fig, (a1, a2) = plt.subplots(1, 2, figsize=(11, 0.62 * len(rows) + 1.6), sharey=True,
                                 gridspec_kw={"width_ratios": [1.6, 1], "wspace": 0.08})
    h = 0.36
    labels = []
    for i, (title, picked) in enumerate(rows):
        labels.append(title)
        for key, color, off in (("before", BEFORE, h / 2), ("after", AFTER, -h / 2)):
            run, _ = picked[key]
            tp, ratio = stats(run)
            a1.barh(i + off, tp, height=h - 0.04, color=color)
            speedup = ""
            if key == "after":
                x = tp / stats(picked["before"][0])[0]
                speedup = f"   x{x:.2f}" if x < 2 else f"   x{x:.1f}"
            a1.text(tp, i + off, f" {tp:.1f}{speedup}", va="center", fontsize=9, color=INK)
            a2.barh(i + off, ratio, height=h - 0.04, color=color)
            a2.text(ratio, i + off, f" {ratio:.2f}", va="center", fontsize=9, color=INK)
    a1.set_yticks(range(len(rows)))
    a1.set_yticklabels(labels, fontsize=9.5, color=INK)
    a1.set_xlabel("Average input throughput (MiB/s), higher is better", color=INK)
    a2.set_xlabel("Compression ratio (input / output)", color=INK)
    xmax = max(stats(p[k][0])[0] for _, p in rows for k in ("before", "after"))
    a1.set_xlim(0, xmax * 1.28)
    rmax = max(stats(p[k][0])[1] for _, p in rows for k in ("before", "after"))
    a2.set_xlim(0, rmax * 1.2)
    for ax in (a1, a2):
        ax.grid(axis="y", visible=False)
        ax.tick_params(axis="y", length=0)
    handles = [plt.Rectangle((0, 0), 1, 1, color=BEFORE), plt.Rectangle((0, 0), 1, 1, color=AFTER)]
    a1.legend(handles, ["before #5200 --adapt", "after #5200 --adapt"], loc="lower left", ncol=2, frameon=False,
              bbox_to_anchor=(0, 1.0), fontsize=10, labelcolor=INK, borderaxespad=0.4)
    a1.annotate("Median of 3 runs per build, on real Linux hosts. x : speedup of average throughput, after vs before.",
                xy=(0, 0), xycoords="axes fraction", xytext=(0, -46), textcoords="offset points",
                fontsize=8.5, color=INK2, va="top")
    fig.savefig(path, bbox_inches="tight")
    plt.close(fig)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("outdir")
    p.add_argument("results", nargs="+")
    p.add_argument("--machine", action="append", default=[], help="SCENARIO=description, e.g. S1='host : AMD EPYC, 32 cores'")
    p.add_argument("--short", action="append", default=[], help="SCENARIO=short title for the summary")
    args = p.parse_args()
    machines = dict(m.split("=", 1) for m in args.machine)
    shorts = dict(m.split("=", 1) for m in args.short)
    os.makedirs(args.outdir, exist_ok=True)
    all_picked = []
    for path in args.results:
        key = os.path.splitext(os.path.basename(path))[0]
        with open(path) as f:
            results = json.load(f)
        picked = scenario_figure(results, machines.get(key, ""), os.path.join(args.outdir, f"{key}.png"))
        if "before" in picked and "after" in picked:
            all_picked.append((shorts.get(key, key), picked))
    if all_picked:
        summary_figure(all_picked, os.path.join(args.outdir, "summary.png"))


if __name__ == "__main__":
    main()
