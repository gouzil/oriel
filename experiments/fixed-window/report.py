#!/usr/bin/env python3
"""Summarize two clocks independently. A channel call is not a delivery receipt."""
import argparse
import json
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path


def groups(file):
    phases = defaultdict(list)
    phase = "selection"
    with file.open(encoding="utf-8") as rows:
        for line in rows:
            row = json.loads(line)
            if row["event"] == "mark":
                phase = row["case"]
            phases[phase].append(row)
    return phases


def interval(rows, event, key):
    matched = [row for row in rows if row["event"] == event]
    if not matched:
        return "0"

    def label(row):
        stamp = datetime.fromtimestamp(row.get("observedWall", row["wall"]), timezone.utc)
        return f'#{row[key]} {stamp.isoformat(timespec="milliseconds")[11:23]}'

    return f"{len(matched)} ({label(matched[0])} → {label(matched[-1])})"


def header(phases, role):
    return next(row for row in phases.get("selection", []) if row["event"] == role)


def delivery_channel(row):
    channel = row.get("channel")
    return channel if channel in ("ax", "event") else "unknown"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--notes", type=Path, help="本轮测试串的 UTF-8 纯文本副本")
    args = parser.parse_args()
    try:
        src = groups(args.run / "source.jsonl")
        dst = groups(args.run / "receiver.jsonl")
        target = json.loads((args.run / "target.json").read_text(encoding="utf-8"))
        sender, viewer = header(src, "source"), header(dst, "receiver")
    except (OSError, ValueError, KeyError, StopIteration) as error:
        parser.exit(2, f"实验记录不完整，请核对两端日志与 target.json。{error}\n")
    if sender["generation"] != target["generation"] or viewer["generation"] != target["generation"]:
        parser.exit(2, "两份日志与目标窗口的代次不一致，请核对实验目录。\n")
    # Attribute each draw to its captured frame even if the case marker
    # arrived at the two processes on opposite sides of a poll.
    origin = {row["rawSeq"]: phase for phase, rows in src.items() for row in rows if row["event"] == "frame"}
    draws = defaultdict(list)
    for rows in dst.values():
        for row in rows:
            if row["event"] == "drawn":
                draws[origin.get(row["seq"], "unmatched-frame")].append(row)
    print("本次采集对象", sender["sourceLabel"])
    for role, env in [("source", sender), ("receiver", viewer)]:
        print(f'{role}　{env["os"]}, Safari {env["safari"]}, Notes {env["notes"]}')
    if sender["device"] == viewer.get("device"):
        print("同一设备标识的两个进程")
    elif viewer.get("device"):
        print("两端设备标识不同，请结合两端录像确认台架")
    else:
        print("接收端设备标识未记录")
    print("窗口身份", json.dumps(target, ensure_ascii=False))
    started = datetime.fromtimestamp(sender["launched"], timezone.utc)
    print("源进程启动 UTC", started.isoformat(timespec="milliseconds"))
    print()
    print("| 工况 | 源有效帧数及首末帧 UTC | 发布／JPEG 变化 | 接收绘制数及首末帧 UTC | 接收尝试／本地拦截 | 源调用（AX／event／未知） | 旧 postedToPID | 源拒绝 |")
    print("|---|---|---|---|---|---|---|---|")
    channels = Counter()
    for phase in dict.fromkeys([*src, *dst, *draws]):
        left, right = src.get(phase, []), dst.get(phase, [])
        s = Counter(row["event"] for row in left)
        r = Counter(row["event"] for row in right)
        calls = Counter(delivery_channel(row) for row in left if row["event"] == "delivered")
        channels.update(calls)
        frames = [row for row in left if row["event"] == "frame" and row["published"]]
        changed = sum(row.get("jpegChanged") is True for row in frames)
        compared = sum("jpegChanged" in row for row in frames)
        print(f'| {phase} | {interval(left, "frame", "rawSeq")} | {len(frames)}／{changed} of {compared} | '
              f'{interval(draws[phase], "drawn", "seq")} | '
              f'{r["attempt"] + r["denialChallenge"]}／{r["suppressed"]} | '
              f'{calls["ax"]}／{calls["event"]}／{calls["unknown"]} | '
              f'{s["postedToPID"]} | {s["denied"]} |')
    rounds = [f"round-{i:02}" for i in range(1, 21)]
    print("\n双端均记录到标记的焦点轮次", sum(name in src and name in dst for name in rounds), "/ 20")
    for event in ("delivered", "denied", "postedToPID"):
        counts = Counter(row.get("gesture", "unknown") for rows in src.values()
                         for row in rows if row["event"] == event)
        if event != "postedToPID" or counts:
            print(event, dict(counts))
    print("投递通道", dict(channels))
    print("源调用仅表示通道已执行，实际落点需另行核对。")
    if args.notes:
        expected = "\n".join(f"ORIEL-{i:02}-abc-0123456789" for i in range(1, 21))
        actual = args.notes.read_text(encoding="utf-8-sig").removesuffix("\n")
        print("\n备忘录 20 行逐字符一致" if actual == expected else "\n备忘录测试串不匹配")
        if actual != expected:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
