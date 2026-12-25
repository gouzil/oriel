#!/usr/bin/env python3
"""Two-process macOS acceptance check. Build with scripts/build-app.sh --test."""
import argparse
import contextlib
import json
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time
import uuid


class Peer:
    def __init__(self, directory, profile, name, bonjour, synthetic=False):
        self.name = name
        self.bonjour = bonjour
        binary = Path(__file__).resolve().parents[1] / "build/access-checks"
        args = [binary, directory / profile, name]
        if bonjour:
            args.append("--bonjour")
        if synthetic:
            args.append("--synthetic-video")
        self.process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            self.identity = self.read()
        except BaseException:
            # A failed constructor never enters the caller's ExitStack.
            for cleanup in (
                lambda: self.process.kill() if self.process.poll() is None else None,
                lambda: self.process.wait(timeout=5),
                self.process.stdin.close,
                self.process.stdout.close,
            ):
                try:
                    cleanup()
                except Exception as error:
                    with contextlib.suppress(OSError, ValueError):
                        print(f"{self.name}: startup cleanup failed: {error}", file=sys.stderr)
            raise

    def read(self):
        if not select.select([self.process.stdout], [], [], 15)[0]:
            raise TimeoutError(f"{self.name} did not reply")
        response = json.loads(self.process.stdout.readline())
        if "error" in response:
            raise RuntimeError(response["error"])
        return response

    def command(self, op, **fields):
        self.process.stdin.write(json.dumps(dict(op=op, **fields)) + "\n")
        self.process.stdin.flush()
        return self.read()

    def wait(self, *, discovered=None, **expected):
        end = time.monotonic() + 12
        while time.monotonic() < end:
            status = self.command("status")
            found = discovered is None or discovered in status["nearby"]
            if found and all(status.get(key) == value for key, value in expected.items()):
                return status
            time.sleep(0.04)
        status.pop("code", None)
        raise AssertionError(f"{self.name} expected {expected}, got {status}")

    def connect(self, source):
        if self.bonjour:
            self.wait(discovered=source.name)
        self.command("connect", name=source.name, cert=source.identity["cert"],
                     address=f"[::1]:{source.identity['port']}")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        try:
            if self.process.poll() is None:
                self.command("stop")
        finally:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
            self.process.stdout.close()


def compare(source, viewer):
    viewer.connect(source)
    left = source.wait(phase="comparing", reads=0, windows=[], peers=0)
    right = viewer.wait(phase="comparing", windows=[], preview=False)
    assert len(left["code"]) == 14 and left["code"] == right["code"]


def run(directory, bonjour):
    suffix = uuid.uuid4().hex[:8]
    host_name, client_name = f"Oriel-source-{suffix}", f"Oriel-viewer-{suffix}"

    def peers(stack, viewer_file="viewer", source_file="source"):
        host = stack.enter_context(Peer(directory, source_file, host_name, bonjour))
        client = stack.enter_context(Peer(directory, viewer_file, client_name, bonjour))
        return host, client

    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack)
        for reason in ["rejected", "cancelled", "mismatch"]:
            compare(source, viewer)
            actor = source if reason == "rejected" else viewer
            actor.command("end", reason=reason)
            source.wait(phase="idle", reads=0, captures=0, peers=0)
            viewer.wait(phase="idle", windows=[], preview=False, peers=0)
        compare(source, viewer)
        viewer.command("match")
        source.wait(phase="canApprove")
        source.command("approve")
        source.wait(phase="hosting", reads=0, windows=[], peers=1)
        viewer.wait(phase="viewing", recording=False, windows=[], peers=1)
        print("PASS  denied, cancelled, mismatched and approved pairings", flush=True)

        before = viewer.command("status")
        viewer.command("drop")
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            viewer_status = viewer.command("status")
            source_status = source.command("status")
            if (
                viewer_status["phase"] == "viewing"
                and source_status["phase"] == "hosting"
                and viewer_status["connections"] > before["connections"]
                and viewer_status["inventoryReady"]
            ):
                break
            time.sleep(0.05)
        else:
            raise AssertionError(
                f"viewer did not reconnect after a dropped control link: "
                f"viewer={viewer_status} source={source_status} before={before}"
            )
        assert viewer_status["windows"] == [] and source_status["windows"] == []
        print("PASS  dropped control link reconnects with a fresh verified session", flush=True)

        if bonjour:
            # Restart the source with the same identity on a new random port.
            # The viewer must refresh discovery instead of redialling the old
            # endpoint forever. Hold the old port so the restart must change it.
            before = viewer.command("status")["connections"]
            old_port = source.identity["port"]
            # Kill the source without a goodbye so the old Bonjour record stays
            # cached; discovery must refresh and re-resolve the new endpoint.
            source.process.kill()
            source.process.wait(timeout=5)
            hold = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            try:
                hold.bind(("::", old_port))
            except OSError:
                hold.close()
                hold = None
            try:
                restarted = stack.enter_context(Peer(directory, "source", host_name, bonjour))
            finally:
                if hold is not None:
                    hold.close()
            new_port = restarted.identity["port"]
            assert new_port != old_port, f"restarted source reused port {old_port}"
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline:
                viewer_status = viewer.command("status")
                source_status = restarted.command("status")
                if (
                    viewer_status["phase"] == "viewing"
                    and source_status["phase"] == "hosting"
                    and viewer_status["connections"] > before
                    and viewer_status["inventoryReady"]
                ):
                    break
                time.sleep(0.1)
            else:
                raise AssertionError(
                    f"viewer did not reconnect to a restarted source: "
                    f"viewer={viewer_status} source={source_status} "
                    f"old_port={old_port} new_port={new_port}"
                )
            assert viewer_status["endpoints"].split(" → ")[-1].endswith(f":{new_port}"), (
                f"viewer reconnected to a different endpoint: {viewer_status['endpoints']} "
                f"(new port {new_port})"
            )
            print("PASS  restarted source on a new port is found again", flush=True)
            source = restarted

        source.command("permissions", recording=True, ax=False)
        source.wait(localWindows=["A", "B"])
        viewer.wait(windows=[], recording=True)
        source.command("allowView", enabled=True)
        viewer.wait(windows=["Shared fixture"], control=[])
        viewer.command("preview")
        viewer.wait(preview=True, frame="A/1")
        for operation in ["input", "resize"]:
            viewer.command(operation)
            viewer.wait(operation="denied")
        viewer.command("requestControl")
        source.wait(pending=["A"], control=[])
        source.command("allowControl", enabled=True)
        source.wait(pending=["A"], control=[])
        source.command("permissions", recording=True, ax=True)
        source.wait(ax=True)
        source.command("allowControl", enabled=True)
        viewer.wait(control=["A"])
        viewer.command("input")
        viewer.wait(operation="unavailable")  # Authorized, awaiting the input implementation.
        source.command("allowView", id="B", enabled=True)
        viewer.wait(windows=["Shared fixture", "Private fixture"], control=["A"])
        viewer.command("resize", id="B")
        viewer.wait(operation="denied")
        source.command("allowView", id="B", enabled=False)
        viewer.wait(windows=["Shared fixture"], control=["A"])
        source.command("allowControl", enabled=False)
        viewer.wait(control=[])
        viewer.command("requestControl")
        source.wait(pending=["A"])
        source.command("allowControl", enabled=True)
        viewer.wait(control=["A"])
        source.command("permissions", recording=True, ax=False)
        viewer.wait(ax=False, control=[])
        viewer.command("input")
        viewer.wait(operation="denied")
        print("PASS  screen-only, per-window approval, AX and control revocation", flush=True)

        source.command("hold", enabled=True)
        before = source.command("status")["captures"]
        viewer.command("preview")
        source.wait(captures=before + 1)
        source.command("allowView", enabled=False)
        viewer.wait(windows=[], preview=False)
        source.command("allowView", enabled=True)
        viewer.wait(windows=["Shared fixture"], preview=False)
        viewer.command("preview")
        source.command("hold", enabled=False)
        viewer.wait(preview=True, frame=f"A/{before + 2}")
        source.command("permissions", recording=False, ax=False)
        viewer.wait(recording=False, windows=[], preview=False)
        print("PASS  view and recording revocation, including an in-flight capture", flush=True)

    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack)
        source.command("permissions", recording=True, ax=False)
        viewer.connect(source)
        host = source.wait(phase="hosting", windows=["Shared fixture"], control=[])
        client = viewer.wait(phase="viewing", windows=["Shared fixture"], control=[], preview=False)
        assert host["endpoints"].split(" → ") == client["endpoints"].split(" → ")[::-1]
        print(f"PASS  cold restart  source {host['endpoints']}  viewer {client['endpoints']}  read-only", flush=True)
        viewer.command("preview")
        viewer.wait(preview=True)
        source.command("revoke", checkBeforeSave=True)
        source.wait(phase="idle", peers=0, retiredBeforeSave=True)
        viewer.wait(phase="idle", preview=False, windows=[], peers=0)
        viewer.connect(source)
        viewer.wait(phase="comparing", peers=0, windows=[])
        viewer.command("end", reason="cancelled")
        source.wait(phase="idle")
        print("PASS  active trust revocation retires content before persistence, requires reapproval", flush=True)

    # Persist trust, then rotate the viewer's identity without changing its
    # display name. The new viewer must pair, and gets no previous grants.
    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack)
        compare(source, viewer)
        viewer.command("match")
        source.wait(phase="canApprove")
        source.command("approve")
        viewer.wait(phase="viewing", peers=1)
    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack, "rotated-viewer")
        viewer.connect(source)
        source.wait(phase="comparing", reads=0, captures=0, peers=1)
        viewer.wait(windows=[], peers=0, phase="comparing")
        print("PASS  same device name with a new viewer key needs approval", flush=True)

    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack, source_file="rotated-source")
        viewer.connect(source)
        source.wait(phase="comparing", reads=0, peers=0)
        viewer.wait(phase="comparing", windows=[], peers=1)
        print("PASS  same device name with a new source key needs approval", flush=True)

    with contextlib.ExitStack() as stack:
        source, viewer = peers(stack)
        source.command("revoke")  # Original viewer is offline.
        viewer.connect(source)
        viewer.wait(phase="idle", peers=0, windows=[], preview=False)
        source.wait(phase="idle", reads=0)
        print("PASS  offline revocation refuses a formerly pinned viewer", flush=True)

    # Watch a granted window before the link drops (or the source restarts) and
    # make sure reconnect restores the same viewer window.
    with contextlib.ExitStack() as stack:
        source = stack.enter_context(
            Peer(directory, "watch-source", host_name, bonjour, synthetic=True))
        viewer = stack.enter_context(Peer(directory, "watch-viewer", client_name, bonjour))
        compare(source, viewer)
        viewer.command("match")
        source.wait(phase="canApprove")
        source.command("approve")
        source.wait(phase="hosting", peers=1)
        source.command("permissions", recording=True, ax=False)
        source.wait(localWindows=["A", "B"])
        viewer.wait(phase="viewing", recording=True)
        source.command("allowView", enabled=True)
        viewer.wait(windows=["Shared fixture"])
        viewer.command("watch", id="A")
        viewer.wait(watching=1)
        before = viewer.command("status")["connections"]
        if bonjour:
            old_port = source.identity["port"]
            source.process.kill()
            source.process.wait(timeout=5)
            hold = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            try:
                hold.bind(("::", old_port))
            except OSError:
                hold.close()
                hold = None
            try:
                source = stack.enter_context(
                    Peer(directory, "watch-source", host_name, bonjour, synthetic=True))
            finally:
                if hold is not None:
                    hold.close()
            source.command("permissions", recording=True, ax=False)
            # Drop the old link so the viewer starts reconnecting right away
            # instead of waiting for the QUIC idle timeout.
            viewer.command("drop")
        else:
            viewer.command("drop")
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            viewer_status = viewer.command("status")
            source_status = source.command("status")
            if (
                viewer_status["phase"] == "viewing"
                and source_status["phase"] == "hosting"
                and viewer_status["connections"] > before
                and viewer_status["inventoryReady"]
                and viewer_status["windows"] == ["Shared fixture"]
                and viewer_status["watching"] == 1
                and viewer_status["notice"] == ""
                and viewer_status["viewerProblem"] == ""
            ):
                break
            time.sleep(0.1)
        else:
            raise AssertionError(
                f"viewer did not restore the watched window: "
                f"viewer={viewer_status} source={source_status}"
            )
        print(
            "PASS  watched window is restored after reconnect"
            + (" and source restart" if bonjour else ""),
            flush=True,
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--bonjour", action="store_true", help="resolve the live DNS-SD services on this Mac")
    with tempfile.TemporaryDirectory() as temp:
        run(Path(temp), parser.parse_args().bonjour)
