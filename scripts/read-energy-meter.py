#!/usr/bin/env python3
"""Validate one scripts/energy-meter.c CSV window and report own + billed energy deltas."""
import argparse
import csv
import json
import math
import re
from pathlib import Path

KEYS = (
    "i pid start uuid abs_ns cont_ns read_ns cpu_ns p_cpu_ns own_nj billed_nj "
    "serviced_nj p_own_nj rss_B foot_B peak_B neural_B diskwrite_B logical_B intr pkgidle"
).split()
MONOTONE = (
    "cpu_ns p_cpu_ns own_nj billed_nj serviced_nj p_own_nj peak_B "
    "diskwrite_B logical_B intr pkgidle"
).split()


def require(value, reason):
    if not value:
        raise ValueError(reason)


def normalized_uuid(value):
    return value.replace("-", "").lower()


def load_rows(filename):
    with Path(filename).open(newline="") as f:
        r = csv.DictReader(f, strict=True)
        require(r.fieldnames == KEYS, "header")
        rows = []
        for raw in r:
            require(set(raw) == set(KEYS), "extra field")
            parsed = {}
            for k, v in raw.items():
                if k == "uuid":
                    require(v and re.fullmatch(r"[0-9a-f]{32}", v) and int(v, 16), "uuid")
                    parsed[k] = v
                else:
                    require(v and re.fullmatch(r"[0-9]+", v) and 0 <= int(v) < 2**64, k)
                    parsed[k] = int(v)
            rows.append(parsed)
    return rows


def analyze(rows, seconds, period_ms, pid=None, uuid=None):
    require(isinstance(seconds, int) and 1 <= seconds <= 86400 and period_ms in (100, 1000), "arguments")
    period = period_ms * 1_000_000
    require(len(rows) == 1 + seconds * 1000 // period_ms, "sample count")
    a, z = rows[0], rows[-1]
    require(a["start"] > 0 and a["pid"] > 0, "bad identity")
    if pid is not None:
        require(pid == a["pid"], "unexpected pid")
    if uuid is not None:
        require(normalized_uuid(uuid) == a["uuid"], "unexpected executable UUID")
    for j, r in enumerate(rows):
        require(r["i"] == j, "index")
        require(all(r[k] == a[k] for k in ("pid", "start", "uuid")), "identity changed")
        require(r["read_ns"] <= period // 10, "slow read")
        require(r["foot_B"] > 0 and r["rss_B"] > 0, "no memory data")
        if j:
            last = rows[j - 1]
            delta = r["abs_ns"] - last["abs_ns"]
            require(abs(delta - period) <= period // 4, "gap or excessive jitter")
            require(abs(r["cont_ns"] - last["cont_ns"] - delta) <= 1_000_000, "clock disagreement")
            for k in MONOTONE:
                require(r[k] >= last[k], "reset or decreasing " + k)
    d = {k: z[k] - a[k] for k in MONOTONE}
    t = (z["abs_ns"] - a["abs_ns"]) / 1e9
    require(abs(t - seconds) <= period_ms / 4000, "duration")
    require(d["own_nj"] > 0, "no own energy signal")
    gross = d["own_nj"] + d["billed_nj"]

    def rate(n):
        return 3600 * n * 1e-9 / t

    def mem(k):
        vals = sorted(r[k] / 2**20 for r in rows)
        return {
            "p50": vals[math.ceil(0.5 * len(rows)) - 1],
            "p95": vals[math.ceil(0.95 * len(rows)) - 1],
            "max_sampled": vals[-1],
            "first": a[k] / 2**20,
            "last": z[k] / 2**20,
        }

    return {
        "pid": a["pid"],
        "start": a["start"],
        "uuid": a["uuid"],
        "samples": len(rows),
        "elapsed_s": t,
        "own_J_h": rate(d["own_nj"]),
        "billed_J_h": rate(d["billed_nj"]),
        "serviced_J_h": rate(d["serviced_nj"]),
        "gross_J_h": rate(gross),
        "logical_J_h": rate(gross - d["serviced_nj"]),
        "gross_J": gross * 1e-9,
        "gross_mW": rate(gross) / 3.6,
        "CPU_s_h": rate(d["cpu_ns"]),
        "p_CPU_s_h": rate(d["p_cpu_ns"]),
        "p_own_J_h": rate(d["p_own_nj"]),
        "foot_MiB": mem("foot_B"),
        "rss_MiB": mem("rss_B"),
        "neural_MiB": mem("neural_B"),
        "lifetime_peak_MiB": z["peak_B"] / 2**20,
        "max_read_ms": max(r["read_ns"] for r in rows) / 1e6,
        "deltas": d,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("file")
    parser.add_argument("seconds", type=int)
    parser.add_argument("period_ms", type=int)
    parser.add_argument("--work-seconds", type=int)
    parser.add_argument("--pid", type=int)
    parser.add_argument("--uuid")
    args = parser.parse_args()
    try:
        data = load_rows(args.file)
        fields = analyze(data, args.seconds, args.period_ms, args.pid, args.uuid)
        if args.work_seconds is not None:
            require(0 < args.work_seconds < args.seconds, "work window")
            end = args.work_seconds * 1000 // args.period_ms
            work = analyze(data[: end + 1], args.work_seconds, args.period_ms, args.pid, args.uuid)
            fields = {
                "total": fields,
                "work": work,
                "tail_gross_J": fields["gross_J"] - work["gross_J"],
                "gross_with_tail_per_work_h": fields["gross_J"] * 3600 / work["elapsed_s"],
            }
        print(json.dumps(fields, indent=2))
    except (ValueError, csv.Error, OSError) as exc:
        parser.error("reject window: " + str(exc))
