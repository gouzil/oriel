import copy
import unittest

from verify import EvidenceError, verify_short, verify_soak


class StrictEvidenceTests(unittest.TestCase):
    def test_focus_uses_actual_wall_not_accepted_packet_count(self):
        case = {"status": "completed", "drain_status": 0,
                "configuration": {"size": [1920, 1080], "requested_fps": 200},
                "readbacks": {"hardware": {"status": 0, "value": "hardware"},
                              "AverageBitRate": {"status": 0, "value": "10000000"}},
                **dict.fromkeys(("expected", "actual_submissions", "submission_success",
                                 "valid_distinct_vcl"), 1000),
                **dict.fromkeys(("missed_schedule", "sync_drop", "async_drop", "sync_error",
                                 "async_error", "missing_success_callback", "non_vcl"), 0),
                "all_origins_wall_fps_including_warmup_spill": 200,
                "vcl_callback_wall_fps": 200}
        rows = {"stress200": case}
        self.assertEqual(verify_short(rows, focus_200=True)["result"], "verified_synthetic_encoder")
        # A warmup callback can mask one measured frame missing its deadline.
        case["vcl_callback_wall_fps"] = 199.8
        with self.assertRaisesRegex(EvidenceError, "below 200"):
            verify_short(rows, focus_200=True)

    def make_smoke(self):
        ns = 10**9
        start = {"kind": "start", "resolution": [1920, 1080], "bitrate": 10000000,
                 "warmup_ns": 2 * ns, "fps": 60, "profile": "smoke", "total_bins": 2,
                 "bin_seconds": 10, "hist_upper_ms": [2,5,10,16.67,25,50,100,250,500,1000,2000,5000]}
        rows = [start]
        for seq, valid in ((1, 599), (2, 600)):
            rows.append({"kind": "bin", "seq": seq, "expected": 600, "submitted": 600,
                         "valid": valid, "drop": 0, "miss": 0, "backpressure": 0,
                         "submit_errors": 0, "callback_errors": 0, "invalid_pts": 0,
                         "unexpected_callbacks": 0, "pending": 1, "oldest_pending_ns": 1,
                         "max_completion_gap_ns": 10**7, "observed_ns": (100 + 10*seq)*ns,
                         "latency_hist": [valid] + [0]*12})
        rows.append({"kind": "end", "status": 0, "bins_completed": 2, "pending": 0,
                     "late_valid": 0, "drain_valid": 1, "late_invalid": 0, "sync_drops": 0,
                     "measured_submitted": 1200, "measured_valid_in_window": 1199})
        receipt = {"child_exit": 0, "supervisor_reason": None, "terminal": copy.deepcopy(rows[-1])}
        return rows, receipt

    def test_smoke_reports_late_frames_without_counting_as_wall(self):
        rows, receipt = self.make_smoke()
        v = verify_soak(rows, [], receipt, fps=60, smoke=True)
        self.assertEqual(v["drain_valid"], 1)
        self.assertEqual(v["actual_measured_window_fps"], 59.95)
        self.assertIsNone(v["rss_steady_late_minus_early_median_kib"])
        with self.assertRaises(ValueError):
            verify_soak(rows, [], receipt, fps=60)

    def test_rss_uses_supervisor_observation_clock_not_swift_epoch(self):
        rows, receipt = self.make_smoke()
        receipt["resource_observation_ns"] = [12 * 10**9, 22 * 10**9]
        samples = [
            {"rss_kib": 50, "monotonic_ns": 10 * 10**9},
            {"rss_kib": 120, "monotonic_ns": 20 * 10**9},
        ]
        parsed = verify_soak(rows, samples, receipt, fps=60, smoke=True)
        self.assertEqual(parsed["rss_peak_kib"], 120)
        self.assertEqual(parsed["rss_samples"], 1)
        receipt.pop("resource_observation_ns")
        self.assertIsNone(verify_soak(rows, samples, receipt, fps=60, smoke=True)["rss_peak_kib"])

    def test_soak_rejects_non_object_receipt(self):
        rows, _ = self.make_smoke()
        with self.assertRaisesRegex(EvidenceError, "invalid process receipt"):
            verify_soak(rows, [], None, fps=60, smoke=True)

    def test_fast_bin_replay_and_unaccounted_output_rejected(self):
        rows, receipt = self.make_smoke()
        rows[2]["observed_ns"] = rows[1]["observed_ns"] + 1
        with self.assertRaisesRegex(EvidenceError, "physical observation"):
            verify_soak(rows, [], receipt, fps=60, smoke=True)
        rows, receipt = self.make_smoke()
        rows[-1]["drain_valid"] = 0
        receipt["terminal"] = copy.deepcopy(rows[-1])
        with self.assertRaisesRegex(EvidenceError, "unaccounted"):
            verify_soak(rows, [], receipt, fps=60, smoke=True)
