import unittest
from soak import summarize, Watchdog

C=dict(fps=60,bin_seconds=10,bins=180,latency_upper_ms=[2,5,10])

def row(seq,distribution=(580,10,5,5)):
    valid=sum(distribution)
    return dict(seq=seq,expected=600,submitted=600,valid=valid,drops=600-valid,misses=0,errors=0,late=0,latency_hist=list(distribution))

class Tests(unittest.TestCase):
    def test_histogram_and_partial_minute(self):
        bins=[row(i) for i in range(6)]+[row(6,(0,0,0,0))]
        r=summarize(C,bins,dict(status=1,bins=7))
        self.assertEqual(len(r["minutes"]),2)
        self.assertEqual(r["minutes"][0]["p95_upper_ms"],2)
        self.assertEqual(r["minutes"][1]["seconds"],10)
        self.assertEqual(r["longest_no_valid_output_seconds"],10)
    def test_invalid(self):
        for bins,end in (([row(1)],dict(status=1,bins=1)),([row(0)],dict(status=0,bins=1)),([dict(row(0),misses=2)],dict(status=1,bins=1))):
            with self.assertRaises(ValueError):summarize(C,bins,end)
    def test_watchdog(self):
        wd=Watchdog(10,35,100)
        self.assertIsNone(wd.reason(44))
        self.assertEqual(wd.reason(45),"no valid progress")
        wd.progressed(44)
        self.assertIsNone(wd.reason(45))
        self.assertEqual(wd.reason(45,resource_ok=False),"resource pressure")
        self.assertEqual(wd.reason(110),"total timeout")
    def test_rss_and_overflow(self):
        r=summarize(C,[row(0,(0,0,0,600))],dict(status=2,bins=1),
                    [dict(cpu_percent=40,rss_kib=1000+i*50) for i in range(10)])
        self.assertTrue(r["minutes"][0]["p95_overflow"])
        self.assertEqual(r["rss_late_minus_early_median_kib"],400)

    def test_swift_contract_and_partial(self):
        from soak import swift_report
        config=dict(kind="start",fps=60,total_bins=180,profile="soak",bin_seconds=10,warmup_ns=2000000000,resolution=[1920,1080],bitrate=10000000,hist_upper_ms=[2,5,10,16.67,25,50,100,250,500,1000,2000,5000])
        def make(i):
            return dict(kind="bin",seq=i,expected=600,submitted=599,valid=598,drop=1,miss=1,
                        backpressure=0,submit_errors=0,callback_errors=0,invalid_pts=0,unexpected_callbacks=0,
                        pending=1,oldest_pending_ns=100,max_completion_gap_ns=200,observed_ns=i*10000000000,
                        latency_hist=[598]+[0]*12)
        prefix=[config]+[make(i) for i in range(1,8)]
        r=swift_report(prefix)
        self.assertEqual(r["minutes"][0]["p95_upper_ms"],2)
        self.assertEqual(r["minutes"][0]["valid_wall_fps"],59.8)
        self.assertEqual(r["state"],"partial_no_end")
        with self.assertRaises(ValueError):swift_report(prefix+[make(7)])
        with self.assertRaises(ValueError):swift_report([config,{**make(1),"latency_hist":[0]*13}])
        end=dict(kind="end",status=0,bins_completed=180,pending=0,late_valid=0,drain_valid=0,sync_drops=0)
        self.assertEqual(swift_report([config]+[make(i) for i in range(1,181)]+[end])["state"],"complete")

        smoke=dict(config,profile="smoke",total_bins=2)
        trailer=dict(end,bins_completed=2)
        self.assertEqual(swift_report([smoke,make(1),make(2),trailer],smoke=True)["state"],"complete")
        with self.assertRaises(ValueError):swift_report([smoke,make(1),make(2),trailer])
