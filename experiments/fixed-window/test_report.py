"""Offline CLI regressions for the fixed-window report. No probe or input events are run."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPORT = Path(__file__).with_name("report.py")


def mark(phase):
    return {"event": "mark", "case": phase}


def row(output, phase):
    line = next(line for line in output.splitlines() if line.startswith(f"| {phase} |"))
    return [cell.strip() for cell in line.strip("|").split("|")]


class ReportTests(unittest.TestCase):
    def run_report(self, source=(), receiver=(), *, generation="fixture", notes=None, exit_code=0):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp)
            environment = dict(os="test", safari="test", notes="test", generation="fixture")
            sender = dict(environment, event="source", device="A", sourceLabel="fixture", launched=0)
            viewer = dict(environment, event="receiver", device="B")
            for name, rows in (("source", [sender, *source]), ("receiver", [viewer, *receiver])):
                (run / f"{name}.jsonl").write_text(
                    "".join(json.dumps(record) + "\n" for record in rows), encoding="utf-8")
            (run / "target.json").write_text(json.dumps({"generation": generation}), encoding="utf-8")
            command = [sys.executable, "-IB", str(REPORT), str(run)]
            if notes is not None:
                path = run / "notes.txt"
                path.write_text(notes, encoding="utf-8")
                command.extend(["--notes", str(path)])
            result = subprocess.run(command, capture_output=True, encoding="utf-8", timeout=10)
            self.assertEqual(result.returncode, exit_code, result.stderr)
            return result.stdout + result.stderr

    def test_channels_are_scoped_to_each_phase_including_revocation(self):
        output = self.run_report([
            mark("ax-only"), dict(event="delivered", gesture="click", channel="ax"),
            mark("fallback"), dict(event="delivered", gesture="find", channel="event"),
            mark("revoked"), dict(event="denied", gesture="find", channel=""),
        ])
        self.assertIn("| 源调用（AX／event／未知） | 旧 postedToPID | 源拒绝 |", output)
        self.assertEqual(row(output, "ax-only")[-3:], ["1／0／0", "0", "0"])
        self.assertEqual(row(output, "fallback")[-3:], ["0／1／0", "0", "0"])
        self.assertEqual(row(output, "revoked")[-3:], ["0／0／0", "0", "1"])
        self.assertIn("投递通道 {'ax': 1, 'event': 1}", output)

    def test_denial_does_not_mask_other_calls_in_the_same_phase(self):
        output = self.run_report([
            mark("revoked"), dict(event="denied", gesture="find"),
            dict(event="delivered", gesture="click", channel="ax"),
            dict(event="delivered", gesture="find", channel="event"),
            dict(event="delivered", gesture="find"),
            dict(event="delivered", gesture="find", channel=""),
            dict(event="delivered", gesture="find", channel="future"),
            dict(event="postedToPID", gesture="scroll"),
        ])
        self.assertEqual(row(output, "revoked")[-3:], ["1／1／3", "1", "1"])
        self.assertIn("'unknown': 3", output)

    def test_legacy_pid_calls_are_not_modern_deliveries(self):
        output = self.run_report([
            dict(event="postedToPID", gesture="click"), dict(event="denied", gesture="find"),
        ])
        self.assertEqual(row(output, "selection")[-3:], ["0／0／0", "1", "1"])
        self.assertIn("postedToPID {'click': 1}", output)
        self.assertIn("delivered {}", output)
        self.assertIn("投递通道 {}", output)

    def test_frame_attribution_and_receiver_totals_are_unchanged(self):
        output = self.run_report([
            mark("round-01"), dict(event="frame", rawSeq=7, wall=1, published=True, jpegChanged=True),
        ], [
            mark("round-01"), dict(event="attempt"), dict(event="denialChallenge"),
            dict(event="suppressed"), mark("round-02"), dict(event="drawn", seq=7, wall=2),
        ])
        phase = row(output, "round-01")
        self.assertIn("#7 00:00:01.000", phase[1])
        self.assertEqual(phase[2], "1／1 of 1")
        self.assertIn("#7 00:00:02.000", phase[3])
        self.assertEqual(phase[4], "2／1")
        self.assertEqual(row(output, "round-02")[3], "0")
        self.assertIn("焦点轮次 1 / 20", output)

    def test_mixed_window_generations_are_rejected(self):
        self.assertIn("代次不一致", self.run_report(generation="other", exit_code=2))

    def test_notes_mismatch_still_fails(self):
        self.assertIn("备忘录测试串不匹配", self.run_report(notes="incomplete", exit_code=1))


if __name__ == "__main__":
    unittest.main()
