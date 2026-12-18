"""Independent 1080p HEVC stress evidence; overload is not malformed input."""
from collections import defaultdict
from fractions import Fraction
import argparse
import json
import math
import statistics

RATES=(1,60,120,160,200)
SCALE=2400

def check(ok,why):
    if not ok:
        raise ValueError(why)

def analyze(lines,*,resolution=(1920,1080),required_rates=None):
    cases={}
    for line in lines:
        name,tag,*row=line.rstrip("\n").split("\t")
        check(name in {f"stress{n}" for n in RATES},"unknown stress trial")
        case=cases.setdefault(name,defaultdict(list))
        check(tag in {"config","window","pace","submit","callback","end","create","prepare","hint","drain"} and not case["end"],f"{name}: unknown row or rows after end")
        case[tag].append(row)
    check(bool(cases),"empty stress log")
    if required_rates is not None:
        check(set(cases)=={f"stress{fps}" for fps in required_rates},"wrong/incomplete requested stress matrix")
    out={}
    for name,rows in cases.items():
        def single(tag):
            check(len(rows[tag])==1,f"{name}: missing/duplicate {tag}")
            return rows[tag][0]
        fps=int(name[6:])
        seconds=30 if fps==1 else 5
        warm=2*SCALE
        measured=seconds*SCALE
        check(list(map(int,single("config")))==[fps,warm,measured,SCALE,*resolution,10000000],f"{name}: unexpected configuration")
        end,=map(int,single("end"))
        create,=map(int,single("create"))
        if create:
            check(end==create and not any(rows[k] for k in ("prepare","hint","window","drain","pace","submit","callback")),f"{name}: invalid creation rejection")
            out[name]={"status":"encoder_rejected_create","fps":fps,"os_status":create}
            continue
        prepare,=map(int,single("prepare"))
        if prepare:
            check(end==prepare and not any(rows[k] for k in ("window","drain","pace","submit","callback")),f"{name}: invalid prepare rejection")
            out[name]={"status":"encoder_rejected_prepare","fps":fps,"os_status":prepare}
            continue
        start,stop,drain=map(int,single("window"))
        drain_start,drain_status=map(int,single("drain"))
        check(start>0 and stop-start==seconds*10**9 and stop<=drain_start<=drain and end==drain_status,f"{name}: invalid clock or drain status")
        hints={}
        allowed={"MaxKeyFrameInterval","MaxKeyFrameIntervalDuration","ExpectedFrameRate","AverageBitRate","hardware"}
        for phase,key,status,value in rows["hint"]:
            check(phase=="prepared" and key in allowed and key not in hints,f"{name}: invalid hint")
            code=int(status)
            if key=="hardware":
                check((code==0 and value in ("hardware","software")) or (code!=0 and value=="-"),f"{name}: invalid backend hint")
            elif code==0:
                check(math.isfinite(float(value)),f"{name}: nonfinite hint")
            else:
                check(value=="-",f"{name}: invalid failed readback")
            hints[key]={"status":code,"value":value}
        check(set(hints)==allowed,f"{name}: incomplete hints")
        step=SCALE//fps
        expected=set(range(0,warm+measured,step))
        def index(tag,width):
            vals={}
            for tick,*fields in rows[tag]:
                k=int(tick)
                check(k in expected and k not in vals and len(fields)==width,f"{name}/{tag}: invalid or duplicate scheduled PTS")
                vals[k]=fields
            return vals
        pace=index("pace",2)
        submits=index("submit",2)
        callbacks=index("callback",9)
        check(set(pace)==set(submits) and set(callbacks)<=set(submits),f"{name}: unmatched completion or submission")
        misses=sync_drop=async_drop=sync_error=async_error=missing=valid=late=callback_in_window=warmup_spill=non_vcl=0
        values=[]
        for k in sorted(expected):
            counted=k>=warm
            if k not in pace:
                misses+=int(counted)
                continue
            target,actual=map(int,pace[k])
            check(target==start+(k-warm)*10**9//SCALE and target-1000<=actual<=drain,f"{name}: bad submission clock")
            s,sflag=map(int,submits[k])
            check(sflag>=0,f"{name}: negative submit flags")
            sync_error+=int(counted and s!=0)
            sync_drop+=int(counted and bool(sflag&2))
            if k not in callbacks:
                missing+=int(counted and s==0 and not(sflag&2))
                continue
            c,cf,pn,pd,done,vcl,key,nbyte,lat=callbacks[k]
            c,cf,done,vcl,key,nbyte=map(int,(c,cf,done,vcl,key,nbyte))
            check(cf>=0 and actual<=done<=drain and vcl in (0,1) and key in (0,1) and nbyte>=0,f"{name}: bad callback fields")
            good=s==c==0 and not ((sflag|cf)&2)
            if pn!="-" or pd!="-":
                check(pn!="-" and pd!="-" and int(pd)>0 and Fraction(int(pn),int(pd))==Fraction(k,SCALE),f"{name}: wrong callback PTS")
            else:
                check(not (good and vcl),f"{name}: missing successful VCL PTS")
            if lat!="-":
                x=float(lat)
                check(math.isfinite(x) and x>=0,f"{name}: invalid callback latency")
            if good and vcl:
                check(nbyte>0 and lat!="-",f"{name}: incomplete VCL sample")
                callback_in_window+=int(counted and start<=done<stop)
                warmup_spill+=int(not counted and start<=done<stop)
                if counted:
                    valid+=1
                    late+=int(done>=stop)
                    values.append(x)
            else:
                async_drop+=int(counted and bool(cf&2))
                async_error+=int(counted and c!=0)
                non_vcl+=int(counted and good and not vcl)
        p95=lambda v: sorted(v)[math.ceil(.95*len(v))-1] if v else None
        out[name]={"status":"drain_error" if drain_status else "completed", "drain_status":drain_status,"readbacks":hints,"configuration":{"requested_fps":fps,"measured_seconds":seconds,"size":list(resolution),"bitrate_bps":10000000,"pts_timescale":SCALE},
            "expected":fps*seconds,"actual_submissions":sum(k>=warm for k in pace),"missed_schedule":misses,
            "submission_success":sum(int(k>=warm and int(s)==0 and not(int(f)&2)) for k,(s,f) in submits.items()),
            "valid_distinct_vcl":valid,"completion_ratio_after_drain":valid/(fps*seconds),"vcl_callback_wall_fps":callback_in_window/seconds,
            "warmup_vcl_spill_count":warmup_spill,
            "all_origins_wall_fps_including_warmup_spill":(callback_in_window+warmup_spill)/seconds,
            "vcl_after_measurement_window":late,"sync_drop":sync_drop,"async_drop":async_drop,
            "sync_error":sync_error,"async_error":async_error,"missing_success_callback":missing,"non_vcl":non_vcl,
            "p50_ms":statistics.median(values) if values else None,"p95_ms":p95(values),
            "drain_ns":drain-stop,
            "timing_policy":"report-only; callback wall FPS counts measured inputs only and excludes drain"}
    return out

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("log")
    p.add_argument("--mode",choices=("ladder","200","diagnostic"),default="ladder")
    p.add_argument("--legacy-720p",action="store_true",help="read existing archives explicitly; not the 1080p acceptance run")
    a=p.parse_args()
    try:
        with open(a.log,encoding="utf-8") as f:
            summary=analyze(f,resolution=(1280,720) if a.legacy_720p else (1920,1080),
                            required_rates={"ladder":RATES,"200":(200,),"diagnostic":None}[a.mode])
            print(json.dumps(summary,indent=2,allow_nan=False))
    except (ValueError,OSError) as e:
        p.exit(1,f"unreliable stress log: {e}\n")
if __name__=="__main__":
    main()
