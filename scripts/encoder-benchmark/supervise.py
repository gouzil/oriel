"""Guarded operator-invoked host-only supervisor; never signals an existing app."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import subprocess
import time
from soak import Watchdog, swift_report

BUSY=re.compile(r"VirtualMachine|OrielFinalTransferQA|Facet|qemu|/cargo$|/rustc$|swift-frontend|oriel-encoder-benchmark")

def free_memory():
    raw=subprocess.check_output(["/usr/bin/memory_pressure","-Q"],text=True,timeout=4)
    return int(re.search(r"System-wide memory free percentage:\s*(\d+)%",raw)[1])

def conflicts(own=None):
    raw=subprocess.check_output(["/bin/ps","-ax","-o","pid=","-o","comm="],text=True,timeout=4)
    return any(int(pid)!=own and BUSY.search(cmd) for line in raw.splitlines()
               if (fields:=line.strip().split(None,1)) and len(fields)==2 for pid,cmd in [fields])

def usage_sample(pid):
    try:
        fields=subprocess.check_output(["/bin/ps","-p",str(pid),"-o","pcpu=","-o","rss="],text=True,timeout=3).split()
        return {"cpu_percent":float(fields[0]),"rss_kib":int(fields[1]),"monotonic_ns":time.monotonic_ns()}
    except (OSError,ValueError,IndexError,subprocess.SubprocessError):
        return {"cpu_percent":None,"rss_kib":None,"monotonic_ns":time.monotonic_ns()}

def write_json(fp,row):
    fp.write(json.dumps(row,allow_nan=False)+"\n")
    fp.flush()

STDERR_CAP=128*1024
START_FREE_PERCENT=55
RUN_FREE_PERCENT=45
MIN_FREE_BYTES=10*1024**3

def available(path, own=None):
    floor=START_FREE_PERCENT if own is None else RUN_FREE_PERCENT
    return (free_memory()>=floor and shutil.disk_usage(path).free>=MIN_FREE_BYTES
            and not conflicts(own))

def keep_stderr(file,data,total,limit=STDERR_CAP):
    stored=min(len(data),max(0,limit-total))
    file.write(data[:stored])
    file.flush()
    return total+len(data)

def finish_child(worker,reason):
    if worker.poll() is None and not reason:
        try:worker.wait(timeout=3)
        except subprocess.TimeoutExpired:reason="child still running after stdout closed"
    if worker.poll() is None:
        worker.terminate()
        try:worker.wait(timeout=10)
        except subprocess.TimeoutExpired:
            reason=f"{reason}; child did not exit after TERM (no forced kill)"
    return reason

def supervise(args):
    binary=Path(args.binary).resolve(strict=True)
    if binary.name!="oriel-encoder-benchmark" or hashlib.sha256(binary.read_bytes()).hexdigest()!=args.sha256:
        raise ValueError("expected pinned benchmark binary")
    out=Path(args.output)
    if not available(out.parent):
        raise ValueError("Mini busy or insufficient memory/disk for dedicated soak")
    out.mkdir(mode=0o700)  # existing path refused
    with ((out/"stream.jsonl").open("xb") as raw,
          (out/"samples.jsonl").open("x") as metrics,
          (out/"stderr.log").open("xb") as stderr):
        stderr_total=0
        mode=("--soak-smoke" if args.smoke else "--soak")+("-1" if args.fps==1 else "")
        worker=subprocess.Popen([str(binary),mode],
                                stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        now=time.monotonic()
        watchdog=Watchdog(now,total_limit=65 if args.smoke else 1860)
        next_check=now
        rows=[]; samples=[]; pending=b""; reason=None; valid_report=None
        first_bin_received_ns = last_bin_received_ns = None
        try:
            with selectors.DefaultSelector() as sel:
                sel.register(worker.stdout,selectors.EVENT_READ)
                sel.register(worker.stderr,selectors.EVENT_READ)
                while True:
                    now=time.monotonic()
                    if now>=next_check:
                        sample=usage_sample(worker.pid)
                        samples.append(sample)
                        write_json(metrics,sample)
                        if worker.poll() is None and not available(out,worker.pid):
                            reason="resource pressure or competing worker"
                            break
                        next_check=now+10
                    if reason:=watchdog.reason(now):
                        break
                    events=sel.select(1)
                    if not events:
                        continue
                    chunk=None
                    for key,_ in events:
                        data=os.read(key.fd,4096)
                        if key.fileobj is worker.stderr:
                            if data:
                                stderr_total=keep_stderr(stderr,data,stderr_total)
                            else:
                                sel.unregister(worker.stderr)
                        else:
                            chunk=data
                    if chunk is None:
                        continue
                    if not chunk:
                        if pending:
                            reason="truncated terminal record"
                        break
                    raw.write(chunk)
                    raw.flush()
                    pending+=chunk
                    while b"\n" in pending:
                        line,pending=pending.split(b"\n",1)
                        if len(line)>8192 or len(rows)>=182:
                            raise ValueError("output bounds exceeded")
                        row=json.loads(line)
                        trial=swift_report([*rows,row],smoke=args.smoke)
                        rows.append(row)
                        if row["kind"] == "bin":
                            last_bin_received_ns = time.monotonic_ns()
                            if first_bin_received_ns is None:
                                first_bin_received_ns = last_bin_received_ns
                        valid_report=trial
                        watchdog.progressed(time.monotonic())
                    if len(pending)>8192:
                        raise ValueError("oversize partial record")
        except (ValueError,OSError,TypeError,KeyError,subprocess.SubprocessError) as e:
            reason=f"supervisor error: {e}"
        finally:
            reason=finish_child(worker,reason)
            worker.stdout.close()
            worker.stderr.close()
    report=swift_report(rows,samples,smoke=args.smoke) if valid_report else {"state":"no_valid_output"}
    if first_bin_received_ns is not None and first_bin_received_ns < last_bin_received_ns:
        report["resource_observation_ns"] = [first_bin_received_ns, last_bin_received_ns]
    report.update(supervisor_reason=reason,child_exit=worker.poll(),stderr_seen_bytes=stderr_total,
                  stderr_truncated=stderr_total>STDERR_CAP)
    with (out/"report.json").open("x") as f:write_json(f,report)
    return 0 if report["state"]=="complete" and reason is None and worker.poll()==0 else 2

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("sha256")
    parser.add_argument("output")
    parser.add_argument("--fps",type=int,choices=(1,60),required=True)
    parser.add_argument("--smoke",action="store_true")
    args=parser.parse_args()
    try:return supervise(args)
    except (OSError,ValueError,subprocess.SubprocessError) as e:
        parser.exit(1,f"not started or supervisor failed: {e}\n")

if __name__=="__main__":raise SystemExit(main())
