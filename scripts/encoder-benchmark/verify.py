"""Strict evidence checks; validation only, never launches a process."""
import argparse
import json
from pathlib import Path
import statistics

from soak import swift_report
from stress import RATES, analyze


class EvidenceError(ValueError):
    pass


def require(ok, message):
    if not ok:
        raise EvidenceError(message)


def read_rows(path, max_rows=15000):
    with Path(path).open(encoding="utf-8") as f:
        for n in range(max_rows + 1):
            line = f.readline(8193)
            if not line:
                break
            require(n < max_rows, "too many log records")
            require(len(line) <= 8192 and line.endswith("\n"), "oversize or incomplete record")
            yield line


def verify_short(report, *, focus_200):
    rates = (200,) if focus_200 else RATES
    require(set(report) == {f"stress{rate}" for rate in rates}, "wrong requested short matrix")
    for rate in rates:
        row = report[f"stress{rate}"]
        conf = row.get("configuration", {})
        require(row["status"] == "completed" and row.get("drain_status") == 0, "encoder did not complete")
        require(conf.get("size") == [1920, 1080] and conf.get("requested_fps") == rate,
                "not the 1080p case requested")
        require(row["readbacks"].get("hardware") == {"status": 0, "value": "hardware"},
                "hardware encoding not verified")
        bitrate = row["readbacks"].get("AverageBitRate", {})
        require(bitrate.get("status") == 0 and float(bitrate.get("value", 0)) == 10000000,
                "10 Mbps encoder configuration not verified")
        expected = rate * (30 if rate == 1 else 5)
        for key in ("expected", "actual_submissions", "submission_success", "valid_distinct_vcl"):
            require(row[key] == expected, f"{rate} fps: {key} differs from {expected}")
        for key in ("missed_schedule", "sync_drop", "async_drop", "sync_error", "async_error",
                    "missing_success_callback", "non_vcl"):
            require(row[key] == 0, f"{rate} fps: nonzero {key}")
    if focus_200:
        row = report["stress200"]
        require(row["vcl_callback_wall_fps"] >= 200.0,
                "actual encoder output below 200 fps in the wall window")
    return {"result": "verified_synthetic_encoder", "latency_policy": "report_only", "cases": report}


def verify_soak(rows, samples, receipt, *, fps, smoke=False):
    require(isinstance(receipt, dict), "invalid process receipt")
    report = swift_report(rows, (), smoke=smoke)
    count = 2 if smoke else 180
    end = report["terminal"]
    bins = [row for row in rows if row.get("kind") == "bin"]
    require(report["state"] == "complete" and report["fps"] == fps and len(bins) == count,
            "wrong or incomplete soak mode")
    require(receipt.get("child_exit") == 0 and receipt.get("supervisor_reason") is None and
            receipt.get("terminal") == end, "missing clean process receipt")
    elapsed = (bins[-1]["observed_ns"] - bins[0]["observed_ns"]) / 1e9
    expected_span = (count - 1) * 10
    require(expected_span - 1 <= elapsed <= expected_span + 5,
            f"invalid physical observation span {elapsed:.3f}s for {count} bins")
    expected = fps * count * 10
    submitted, valid = (sum(row[field] for row in bins) for field in ("submitted", "valid"))
    require(submitted == end["measured_submitted"] == expected, "missed measured inputs")
    require(valid == end["measured_valid_in_window"], "terminal output disagrees with bins")
    for key in ("drop", "miss", "backpressure", "submit_errors", "callback_errors", "invalid_pts",
                "unexpected_callbacks"):
        require(not any(row[key] for row in bins), f"nonzero {key}")
    for key in ("pending", "late_invalid", "sync_drops"):
        require(end[key] == 0, f"nonzero terminal {key}")
    require(valid + end["late_valid"] + end["drain_valid"] == expected, "unaccounted measured output")
    # Python starts its monotonic epoch differently from DispatchTime on macOS.
    # Compare Python process samples only with bin receipts timed by Python.
    receipt_clock = receipt.get("resource_observation_ns")
    first = last = None
    if receipt_clock is not None:
        require(isinstance(receipt_clock, list) and len(receipt_clock) == 2
                and all(type(t) is int and t >= 0 for t in receipt_clock),
                "invalid resource observation bounds")
        first, last = receipt_clock
        require(first < last and abs((last - first) / 1e9 - elapsed) <= 5,
                "resource observation span disagrees with Swift bins")
    in_frame = [x for x in samples if first is not None
                and type(x.get("monotonic_ns")) is int and first <= x["monotonic_ns"] <= last]
    ts = [x["monotonic_ns"] for x in in_frame]
    require(all(a < b for a, b in zip(ts, ts[1:])), "resource sample clock is not ordered")
    observed_rss = [x["rss_kib"] for x in in_frame if type(x.get("rss_kib")) is int and x["rss_kib"] >= 0]
    rss_times = [x["monotonic_ns"] for x in in_frame if type(x.get("rss_kib")) is int and x["rss_kib"] >= 0]
    complete_clock = [first, *rss_times, last] if first is not None else []
    max_rss_gap = (max(b - a for a, b in zip(complete_clock, complete_clock[1:])) / 1e9
                   if complete_clock else None)
    usable_rss = (not smoke and len(observed_rss) >= count * 0.8
                  and max_rss_gap is not None and max_rss_gap <= 30)
    band = max(1, len(observed_rss) // 5)
    metrics = {"rss_samples": len(observed_rss), "rss_max_sample_gap_seconds": max_rss_gap,
               "rss_peak_kib": max(observed_rss, default=None),
               "rss_steady_late_minus_early_median_kib": (statistics.median(observed_rss[-band:]) -
                   statistics.median(observed_rss[:band])) if usable_rss else None,
               "rss_policy": "report_only; missing coverage is not evidence of stability"}
    return {"result": "verified_soak_smoke" if smoke else "verified_synthetic_encoder_soak",
            "physical_first_last_seconds": elapsed, "planned_measurement_seconds": count * 10,
            "actual_measured_window_fps": valid / (count * 10), "late_valid": end["late_valid"],
            "drain_valid": end["drain_valid"], **metrics}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    choices = parser.add_subparsers(dest="kind", required=True)
    short = choices.add_parser("short")
    short.add_argument("log")
    short.add_argument("--mode", choices=("200", "ladder"), required=True)
    soak = choices.add_parser("soak")
    soak.add_argument("run_directory", type=Path)
    soak.add_argument("--fps", choices=(1, 60), type=int, required=True)
    soak.add_argument("--smoke", action="store_true")
    args = parser.parse_args()
    try:
        if args.kind == "short":
            focused = args.mode == "200"
            output = verify_short(analyze(read_rows(args.log), required_rates=(200,) if focused else RATES),
                                  focus_200=focused)
        else:
            d = args.run_directory
            rows = [json.loads(line) for line in read_rows(d / "stream.jsonl", 182)]
            samples = [json.loads(line) for line in read_rows(d / "samples.jsonl", 250)]
            with (d / "report.json").open(encoding="utf-8") as f:
                output = verify_soak(rows, samples, json.load(f), fps=args.fps, smoke=args.smoke)
        print(json.dumps(output, indent=2, allow_nan=False))
    except (OSError, ValueError, TypeError, KeyError, IndexError) as exc:
        parser.exit(1, f"unverified evidence: {exc}\n")


if __name__ == "__main__":
    main()
