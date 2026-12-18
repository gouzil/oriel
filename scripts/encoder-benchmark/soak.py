"""Offline bounded soak monitor, with separate child watchdog support."""
from collections import Counter
import json
import math
import statistics

def check(ok,msg):
    if not ok:
        raise ValueError(msg)

def natural(x):
    return type(x) is int and x >= 0

def trend(values):
    if len(values)<6:
        return None
    sample=max(2,len(values)//5)
    return statistics.median(values[-sample:])-statistics.median(values[:sample])

class Watchdog:
    """Uses monotonic receipt time, not CPU cycles or growing stderr."""
    def __init__(self, now, progress_limit=35, total_limit=1860):
        self.started=self.last=now
        self.progress_limit=progress_limit
        self.total_limit=total_limit

    def progressed(self,now):
        self.last=now

    def reason(self,now,resource_ok=True):
        if not resource_ok:
            return "resource pressure"
        if now-self.started>=self.total_limit:
            return "total timeout"
        if now-self.last>=self.progress_limit:
            return "no valid progress"
        return None

def summarize(config,bins,end,samples=()):
    fps=config["fps"]
    sec=config["bin_seconds"]
    count=config["bins"]
    bounds=config["latency_upper_ms"]
    check(fps in (1,60) and sec==10 and count==180,"unsupported soak shape")
    check(bool(bounds) and len(bounds)<=256
          and all(type(x) in (int,float) and math.isfinite(x) and x>=0 for x in bounds)
          and sorted(set(bounds))==bounds,"invalid histogram bounds")
    check(end["bins"]==len(bins)<=count and natural(end["status"]),"bad terminal count/status")
    check(end["status"]!=0 or len(bins)==count,"successful run cannot be partial")
    minute=[]
    sums=Counter()
    hist=[0]*(len(bounds)+1)
    idle_run=longest_idle=0
    metrics=("expected","submitted","valid","drops","misses","errors","late")
    def seal(seconds):
        n=sum(hist)
        rank=math.ceil(.95*n)
        idx=next((i for i in range(len(hist)) if sum(hist[:i+1])>=rank),None) if n else None
        minute.append({**sums,"seconds":seconds,"hist_samples":n,
                       "p95_upper_ms":bounds[idx] if idx is not None and idx<len(bounds) else None,
                       "p95_overflow":idx==len(bounds)})
        sums.clear()
        hist[:]=[0]*len(hist)
    for seq,row in enumerate(bins):
        check(row["seq"]==seq and all(natural(row[k]) for k in metrics),"invalid bin index/counter")
        hist_row=row["latency_hist"]
        check(len(hist_row)==len(hist) and all(natural(x) for x in hist_row),"invalid histogram")
        expected,submitted,valid,drop,miss,error,late=(row[k] for k in metrics)
        check(expected==fps*sec and submitted+miss==expected and valid+drop+error<=submitted and late<=valid
              and sum(hist_row)==valid,"inconsistent pacing/counters")
        idle_run=0 if valid else idle_run+sec
        longest_idle=max(longest_idle,idle_run)
        sums.update({k:row[k] for k in metrics})
        for j,x in enumerate(hist_row):hist[j]+=x
        if (seq+1)%6==0:seal(60)
    if len(bins)%6:seal((len(bins)%6)*sec)
    check(all(type(x["cpu_percent"]) in (int,float) and math.isfinite(x["cpu_percent"]) and x["cpu_percent"]>=0
              and natural(x["rss_kib"]) for x in samples),"invalid process sample")
    rss=[x["rss_kib"] for x in samples]
    cpu=[x["cpu_percent"] for x in samples]
    return {"status":end["status"],"measured_seconds":len(bins)*sec,"minutes":minute,
            "longest_no_valid_output_seconds":longest_idle,"process_samples":len(samples),
            "rss_peak_kib":max(rss,default=None),"rss_late_minus_early_median_kib":trend(rss),
            "cpu_peak_percent":max(cpu,default=None),"cpu_median_percent":statistics.median(cpu) if cpu else None,
            "timing_policy":"report-only; percentile is histogram bucket upper bound"}

def swift_report(records,samples=(),*,smoke=False):
    """Read at most one 30-minute Swift JSONL stream, including timeout prefixes."""
    import itertools
    src=iter(records)
    start=next(src,None)
    check(isinstance(start,dict) and start.get("kind")=="start","missing start record")
    check(start.get("resolution")==[1920,1080] and start.get("bitrate")==10000000
          and start.get("warmup_ns")==2000000000,"unexpected fixture")
    fps=start.get("fps"); count=start.get("total_bins"); sec=start.get("bin_seconds")
    bounds=start.get("hist_upper_ms")
    check(fps in (1,60) and count==(2 if smoke else 180) and start.get("profile")==("smoke" if smoke else "soak") and sec==10 and bounds==[2,5,10,16.67,25,50,100,250,500,1000,2000,5000],"unexpected soak shape")
    bins=[]; terminal=None; previous=0
    names=("expected","submitted","valid","drop","miss","backpressure","submit_errors","callback_errors",
           "invalid_pts","unexpected_callbacks","pending","oldest_pending_ns","max_completion_gap_ns","observed_ns")
    for row in itertools.islice(src,182):
        check(terminal is None and isinstance(row,dict),"data after terminal record")
        if row.get("kind")=="end":
            terminal=row
            check(type(row.get("status")) is int and row.get("bins_completed")==len(bins),"bad end status/count")
            check(all(natural(row.get(k)) for k in ("pending","late_valid","drain_valid","sync_drops")),"invalid end counters")
            check(row["status"]!=0 or len(bins)==count,"terminal success reported for partial run")
            continue
        check(row.get("kind")=="bin" and row.get("seq")==len(bins)+1<=count,"wrong bin sequence")
        check(all(natural(row.get(k)) for k in names),"invalid counters")
        hist=row.get("latency_hist")
        check(isinstance(hist,list) and len(hist)==13 and all(natural(x) for x in hist)
              and sum(hist)==row["valid"],"invalid latency histogram")
        check(row["expected"]==fps*sec and row["submitted"]+row["miss"]+row["backpressure"]==row["expected"]
              and row["observed_ns"]>previous,"invalid pacing or clock")
        previous=row["observed_ns"]
        bins.append(row)
    check(next(src,None) is None,"too many rows")
    minutes=[]; idle=0; longest=0
    for i in range(0,len(bins),6):
        group=bins[i:i+6]
        counts=Counter()
        hist=[0]*13
        for row in group:
            counts.update({k:row[k] for k in names[:10]})
            idle=0 if row["valid"] else idle+10
            longest=max(longest,idle)
            hist=[a+b for a,b in zip(hist,row["latency_hist"])]
        rank=math.ceil(.95*sum(hist))
        idx=next((j for j in range(len(hist)) if sum(hist[:j+1])>=rank),None) if rank else None
        minutes.append({**counts,"seconds":10*len(group),"valid_wall_fps":counts["valid"]/(10*len(group)),
                       "p95_upper_ms":bounds[idx] if idx is not None and idx<len(bounds) else None,
                       "p95_overflow":idx==len(bounds),"peak_pending":max(r["pending"] for r in group),
                       "max_completion_gap_ns":max(r["max_completion_gap_ns"] for r in group)})
    rss=[s["rss_kib"] for s in samples if s.get("rss_kib") is not None]
    cpu=[s["cpu_percent"] for s in samples if s.get("cpu_percent") is not None]
    return {"state":"partial_no_end" if terminal is None else "complete" if terminal["status"]==0 else "runner_error",
            "fps":fps,"profile":start["profile"],"minutes":minutes,"longest_no_valid_output_seconds":longest,"terminal":terminal,
            "process_samples":len(samples),"rss_samples_available":len(rss),"cpu_samples_available":len(cpu),
            "rss_start_median_kib":statistics.median(rss[:3]) if rss else None,
            "rss_peak_kib":max(rss,default=None),"rss_final_median_kib":statistics.median(rss[-3:]) if rss else None,
            "rss_late_minus_early_median_kib":trend(rss),
            "cpu_peak_sampled_percent":max(cpu,default=None),
            "cpu_median_sampled_percent":statistics.median(cpu) if cpu else None,
            "cpu_policy":"sampled smoothed ps %CPU, 100% equals one core; missing excluded",
            "timing_policy":"report-only; per-minute p95 is the upper bucket bound, overflow reported distinctly"}

def main():
    import argparse
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("log")
    p.add_argument("--smoke",action="store_true")
    a=p.parse_args()
    try:
        with open(a.log,encoding="utf-8") as f:
            def rows():
                while line:=f.readline(8193):
                    check(len(line)<=8192 and line.endswith("\n"),"partial/oversize output record")
                    yield json.loads(line)
            report=swift_report(rows(),smoke=a.smoke)
        print(json.dumps(report,indent=2,allow_nan=False))
        return 0 if report["state"]=="complete" else 2
    except (OSError,ValueError,KeyError,TypeError) as e:
        p.exit(1,f"invalid soak log: {e}\n")

if __name__=="__main__":
    raise SystemExit(main())
