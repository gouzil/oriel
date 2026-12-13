#!/usr/bin/env python3
"""Run the single-Mac AppKit control in the foreground and retain both window recordings."""
import argparse
import json
import subprocess
import time
from pathlib import Path


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def wait_for(predicate, processes, description, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        for proc in processes:
            if proc.poll() is not None:
                raise RuntimeError(f"{proc.args[1]} 提前退出，等待{description}失败")
        time.sleep(0.08)
    raise RuntimeError(f"等待{description}超时")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="尚未创建的实验目录")
    args = parser.parse_args()
    run = args.run.resolve()
    if run.exists():
        parser.error("请使用新的实验目录。")
    exe = Path(__file__).resolve().parent / ".build/release/window-probe"
    children = []
    try:
        source = subprocess.Popen([exe, "panel-control", run, "--record-panel"])
        children.append(source)
        wait_for((run / "panel-ready.json").is_file, children, "源面板录像就绪", 15)
        viewer = subprocess.Popen([exe, "view", run, "--record-panel"])
        children.append(viewer)

        def hidden_and_focused():
            state = read(run / "state.json")
            return ((state.get("marker") or {}).get("name") == "hide" and state["visibility"] == "hidden"
                    and (run / "focus.json").exists() and read(run / "focus.json").get("id"))

        wait_for(hidden_and_focused, children, "隐藏工况及接收焦点", 45)
        # Exercise the source's grant check directly, independently of receiver key handling.
        state = read(run / "state.json")
        challenge = dict(target=state["target"], sequence=1, focus=read(run / "focus.json")["id"],
                         grant=None, observedUptime=state["sourceUptime"], gesture="find", x=0, y=0)
        pending = run / "challenge.pending"
        pending.write_text(json.dumps(challenge), encoding="utf-8")
        pending.replace(run / "attempt-1.json")
        for child in children:
            if child.wait(timeout=45) != 0:
                raise RuntimeError(f"{child.args[1]} 失败")
        terminal = read(run / "state.json")
        if terminal["visibility"] != "closed" or terminal.get("image") is not None:
            raise RuntimeError("旧会话未清除最后一帧")
        rows = [json.loads(line) for line in (run / "source.jsonl").read_text().splitlines()]
        denials = [r for r in rows if r["event"] == "denied"]
        if (len(denials) != 1 or denials[0]["reason"] != "没有本次试投授权"
                or any(r["event"] in ("delivered", "postedToPID") for r in rows)):
            raise RuntimeError("未验证源端拒绝隐藏期间的无授权事件")
        receiver = [json.loads(line) for line in (run / "receiver.jsonl").read_text().splitlines()]
        if not any(r["event"] == "receiverStatus" and r["reason"] == terminal["reason"] for r in receiver):
            raise RuntimeError("接收日志缺少关闭提示")
        print("单机 AppKit 对照完成。两段录像及逐帧日志已写入实验目录。")
    finally:
        for child in reversed(children):
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)


if __name__ == "__main__":
    main()
