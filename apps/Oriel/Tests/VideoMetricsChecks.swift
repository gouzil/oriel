import Foundation

@main
private enum VideoMetricsChecks {
  static func main() {
    // Controlled uptime; sender timestamps and host wall clocks are not inputs.
    var view = ViewerVideoMeasurements(selectedAt: 1_000_000_000)
    precondition(view.snapshot(at: 1_050_000_000) == nil)
    precondition(view.recordEnqueue(at: 1_125_000_000))
    let first = VideoMetrics.receiver(enqueuedFPS: nil, firstEnqueueMillis: 125)
    precondition(view.snapshot(at: 1_125_000_000) == first)
    precondition(!view.recordEnqueue(at: 1_375_000_000))
    let rolling = VideoMetrics.receiver(enqueuedFPS: 2, firstEnqueueMillis: 125)
    precondition(view.snapshot(at: 1_625_000_000) == rolling)
    let idle = VideoMetrics.receiver(enqueuedFPS: 0, firstEnqueueMillis: 125)
    precondition(view.snapshot(at: 2_125_000_000) == idle)
    var newWatch = ViewerVideoMeasurements(selectedAt: 3_000_000_000, afterReconnect: true)
    precondition(newWatch.snapshot(at: 3_100_000_000) == nil)
    precondition(newWatch.recordEnqueue(at: 3_200_000_000))
    precondition(newWatch.snapshot(at: 3_200_000_000)
                   == .receiver(enqueuedFPS: nil, firstEnqueueMillis: 200, afterReconnect: true))
    precondition(newWatch.snapshot(at: 3_200_000_000)?.summary == "重连请求至首帧入队 200 ms")

    for item in [first, rolling, idle] {
      precondition(item.summary.contains("点选至首帧入队 125 ms"))
      precondition(!item.summary.contains("Mbps"))
      precondition(!item.summary.contains("网络"))
      precondition(!item.summary.contains("丢帧"))
      precondition(!item.summary.contains("显示"))
    }
    precondition(rolling.summary.contains("入队 2 fps"))
    precondition(!first.summary.contains("fps"))

    let encoded = VideoMetrics.source(
      encodedFPS: 24, payloadMbps: 2, encodeMedianMillis: 11)
    precondition(encoded.summary.contains("编码 24 fps"))
    precondition(encoded.summary.contains("编码载荷 2.0 Mbps"))
    precondition(encoded.summary.contains("编码 p50 11 ms"))
    precondition(!encoded.summary.contains("解码"))
    precondition(VideoStatistics.seconds(from: 175_000_000, to: 675_000_000) == 0.5)
    precondition(VideoStatistics.seconds(from: 20, to: 10) == 0)
    precondition(VideoStatistics.median([3, 1, 2, 4]) == 2.5)
    precondition(VideoStatistics.median([]) == nil)
    print("PASS  source and receiver use truthful local metrics and reset on each watch")
  }
}
