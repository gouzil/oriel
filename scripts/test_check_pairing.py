import contextlib
import importlib.util
import io
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("check_pairing", Path(__file__).with_name("check-pairing.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class PeerStartupTests(unittest.TestCase):
    def test_startup_failure_cleanup(self):
        for ready, line, exit_code, error in (
            (False, "", None, TimeoutError),
            (True, "", 1, ValueError),
            (True, "bad JSON", None, ValueError),
        ):
            with self.subTest(ready=ready, line=line):
                child = Mock()
                child.poll.return_value = exit_code
                child.stdout.readline.return_value = line
                with patch.object(module.subprocess, "Popen", return_value=child), patch.object(
                    module.select, "select", return_value=([child.stdout] if ready else [], [], [])
                ):
                    with self.assertRaises(error):
                        module.Peer(Path("/unused"), "fixture", "QA", False)
                self.assertEqual(child.kill.call_count, int(exit_code is None))
                child.wait.assert_called_once_with(timeout=5)
                child.stdin.close.assert_called_once()
                child.stdout.close.assert_called_once()

    def test_failed_cleanup_preserves_startup_error(self):
        child = Mock()
        child.poll.return_value = None
        child.kill.side_effect = OSError("synthetic kill failure")
        stderr = io.StringIO()
        with patch.object(module.subprocess, "Popen", return_value=child), patch.object(
            module.select, "select", return_value=([], [], [])
        ), contextlib.redirect_stderr(stderr):
            with self.assertRaisesRegex(TimeoutError, "QA did not reply"):
                module.Peer(Path("/unused"), "fixture", "QA", False)
        self.assertIn("synthetic kill failure", stderr.getvalue())
        child.wait.assert_called_once_with(timeout=5)
        child.stdin.close.assert_called_once()
        child.stdout.close.assert_called_once()

    def test_closed_stderr_does_not_interrupt_cleanup(self):
        child = Mock()
        child.poll.return_value = None
        child.kill.side_effect = OSError("synthetic kill failure")
        stderr = io.StringIO()
        stderr.close()
        with patch.object(module.subprocess, "Popen", return_value=child), patch.object(
            module.select, "select", return_value=([], [], [])
        ), contextlib.redirect_stderr(stderr):
            with self.assertRaisesRegex(TimeoutError, "QA did not reply"):
                module.Peer(Path("/unused"), "fixture", "QA", False)
        child.wait.assert_called_once_with(timeout=5)
        child.stdin.close.assert_called_once()
        child.stdout.close.assert_called_once()

    def test_success_keeps_child(self):
        child = Mock()
        child.stdout.readline.return_value = '{"port": 1}'
        with patch.object(module.subprocess, "Popen", return_value=child), patch.object(
            module.select, "select", return_value=([child.stdout], [], [])
        ):
            peer = module.Peer(Path("/unused"), "fixture", "QA", False)
        self.assertEqual(peer.identity, {"port": 1})
        for operation in (child.kill, child.wait, child.stdin.close, child.stdout.close):
            operation.assert_not_called()


if __name__ == "__main__":
    unittest.main()
