import Darwin
import Foundation
import Synchronization

/// What a body of work costs in wall time and heap: the parser's memory bounds (`ParityLatencyTests`,
/// `ParityParseRegressionTests`) assert the peak.
enum HeapMeasurement {
    /// The heap in use, all zones.
    static func heapInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    /// The wall time of body and the most its heap grew above where it started, sampled every millisecond.
    static func measure(_ body: () throws -> Void) rethrows -> (seconds: Double, peakBytes: Int) {
        let baseline = heapInUse()
        let peak = Mutex(baseline)
        let running = Mutex(true)
        let sampler = Thread {
            while running.withLock({ $0 }) {
                let now = heapInUse()
                peak.withLock { $0 = max($0, now) }
                usleep(1_000)
            }
        }
        sampler.start()
        let clock = ContinuousClock()
        let start = clock.now
        try body()
        let elapsed = start.duration(to: clock.now)
        let end = heapInUse()
        running.withLock { $0 = false }
        let peakBytes = peak.withLock { max($0, end) } - baseline
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return (seconds, peakBytes)
    }
}
