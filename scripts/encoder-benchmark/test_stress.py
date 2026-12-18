from stress import analyze,SCALE,RATES
import unittest

def fixture(fps, width=1920, height=1080):
    n=f"stress{fps}"; start=100*10**9; sec=30 if fps==1 else 5
    end=start+sec*10**9; step=SCALE//fps; warm=2*SCALE
    yield f"{n}\tconfig\t{fps}\t{warm}\t{sec*SCALE}\t{SCALE}\t{width}\t{height}\t10000000"
    yield f"{n}\tcreate\t0"
    yield f"{n}\tprepare\t0"
    for k,v in dict(MaxKeyFrameInterval=fps,MaxKeyFrameIntervalDuration=1,ExpectedFrameRate=fps,AverageBitRate=10000000,hardware="hardware").items():
        yield f"{n}\thint\tprepared\t{k}\t0\t{v}"
    for k in range(0,warm+sec*SCALE,step):
        if k==warm: continue
        t=start+(k-warm)*10**9//SCALE
        if k==warm+step:
            yield f"{n}\tpace\t{k}\t{t}\t{t}"
            yield f"{n}\tsubmit\t{k}\t0\t2"
            continue
        done=end+5 if k==warm+sec*SCALE-step else t+1
        yield f"{n}\tpace\t{k}\t{t}\t{t}"
        yield f"{n}\tsubmit\t{k}\t0\t0"
        yield f"{n}\tcallback\t{k}\t0\t0\t{k}\t{SCALE}\t{done}\t1\t0\t100\t1.0"
    yield f"{n}\tdrain\t{end}\t0"
    yield f"{n}\twindow\t{start}\t{end}\t{end+10}"
    yield f"{n}\tend\t0"

class Tests(unittest.TestCase):
    def test_all_and_overload(self):
        results=analyze(row for fps in RATES for row in fixture(fps))
        for fps in RATES:
            r=results[f"stress{fps}"]; self.assertEqual(r["missed_schedule"],1)
            self.assertEqual(r["sync_drop"],1)
            self.assertEqual(r["vcl_after_measurement_window"],1)
            self.assertEqual(r["valid_distinct_vcl"],r["expected"]-2)
            self.assertEqual(r["vcl_callback_wall_fps"],(r["expected"]-3)/r["configuration"]["measured_seconds"])
            self.assertEqual(r["completion_ratio_after_drain"],(r["expected"]-2)/r["expected"])
    def test_bad(self):
        rows=list(fixture(200)); i=next(i for i,r in enumerate(rows) if "\tcallback\t" in r)
        wrong=rows[i].split("\t"); wrong[5]="1"
        for bad in (rows[:-1],rows[:i]+[rows[i]]+rows[i:],rows[:i]+["\t".join(wrong)]+rows[i+1:]):
            with self.assertRaises(ValueError): analyze(bad)
    def test_prepare_rejected_is_evidence(self):
        rows=list(fixture(1))[:2]+["stress1\tprepare\t-12900","stress1\tend\t-12900"]
        self.assertEqual(analyze(rows)["stress1"]["status"],"encoder_rejected_prepare")

    def test_resolution_guard_and_focused_200(self):
        data=list(fixture(200))
        result=analyze(data,required_rates=(200,))
        self.assertEqual(result["stress200"]["configuration"]["size"],[1920,1080])
        self.assertEqual(result["stress200"]["expected"],1000)
        with self.assertRaises(ValueError):analyze(data,required_rates=RATES)
        archive=list(fixture(200,1280,720))
        with self.assertRaises(ValueError):analyze(archive,required_rates=(200,))
        result=analyze(archive,required_rates=(200,),resolution=(1280,720))
        self.assertEqual(result["stress200"]["configuration"]["size"],[1280,720])
