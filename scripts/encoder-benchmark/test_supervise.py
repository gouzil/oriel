from io import BytesIO
from subprocess import TimeoutExpired
from unittest import TestCase
from unittest.mock import Mock,patch
from supervise import available,finish_child,keep_stderr

class Tests(TestCase):
    def test_stderr_cap_chunks(self):
        f=BytesIO()
        seen=keep_stderr(f,b"abcde",0,6)
        seen=keep_stderr(f,b"12345678",seen,6)
        seen=keep_stderr(f,b"never",seen,6)
        self.assertEqual((seen,f.getvalue()),(18,b"abcde1"))
    def test_child_already_stopped(self):
        child=Mock()
        child.poll.return_value=0
        self.assertIsNone(finish_child(child,None))
        child.terminate.assert_not_called()
    def test_owned_term_and_no_force_on_timeout(self):
        child=Mock()
        child.poll.return_value=None
        child.wait.side_effect=TimeoutExpired("probe",10)
        self.assertIn("no forced kill",finish_child(child,"no progress"))
        child.terminate.assert_called_once_with()
        child.kill.assert_not_called()
        child.wait.assert_called_once_with(timeout=10)

    @patch("supervise.conflicts", return_value=False)
    @patch("supervise.shutil.disk_usage")
    @patch("supervise.free_memory", return_value=54)
    def test_avoid_starting_but_allow_own_run_to_continue(self, memory, disk, conflicts):
        disk.return_value.free=11*1024**3
        self.assertFalse(available("."))
        self.assertTrue(available(".",7))
        conflicts.assert_called_once_with(7)
        disk.return_value.free=9*1024**3
        self.assertFalse(available(".",7))
