import Foundation

/// Tracks sustained memory footprint growth for the top processes while the panel is open.
/// Bounded to 64 processes × 30 samples (~30 KB) and reset on sleep or panel close.
public final class GrowthTracker {
    public struct Point: Sendable {
        public var time: Date
        public var bytes: UInt64
    }

    public static let sampleInterval: TimeInterval = 10
    public static let maxPoints = 30
    public static let maxTracked = 64
    public static let minObservedSeconds: TimeInterval = 60
    public static let minBytesPerMinute: Double = 20_000_000      // 20 MB/min
    public static let minNetGrowthBytes: Double = 20_000_000      // 20 MB total net rise
    public static let minRisingFraction: Double = 0.6             // filter one-shot spikes / GC

    private var series: [ProcessKey: [Point]] = [:]

    public init() {}

    public func reset() { series.removeAll() }

    /// Records a sample for the top `maxTracked` processes by footprint and returns current sustained growth rates.
    public func update(rows: [ProcessRow], at now: Date) -> [ProcessKey: MemoryGrowth] {
        let liveKeys = Set(rows.map(\.key))
        series = series.filter { liveKeys.contains($0.key) }

        let top = rows.sorted { $0.footprintBytes > $1.footprintBytes }.prefix(Self.maxTracked)
        let trackedKeys = Set(top.map(\.key))
        series = series.filter { trackedKeys.contains($0.key) }

        for row in top {
            var pts = series[row.key] ?? []
            if let last = pts.last {
                if now < last.time {
                    pts = [Point(time: now, bytes: row.footprintBytes)]
                } else if now.timeIntervalSince(last.time) >= Self.sampleInterval {
                    pts.append(Point(time: now, bytes: row.footprintBytes))
                    if pts.count > Self.maxPoints { pts.removeFirst(pts.count - Self.maxPoints) }
                }
            } else {
                pts = [Point(time: now, bytes: row.footprintBytes)]
            }
            series[row.key] = pts
        }

        var result: [ProcessKey: MemoryGrowth] = [:]
        for (key, pts) in series {
            if let g = Self.evaluate(pts) { result[key] = g }
        }
        return result
    }

    public static func evaluate(_ points: [Point]) -> MemoryGrowth? {
        guard points.count >= 4, let first = points.first, let last = points.last else { return nil }
        let span = last.time.timeIntervalSince(first.time)
        guard span >= minObservedSeconds else { return nil }
        let net = Double(last.bytes) - Double(first.bytes)
        guard net >= minNetGrowthBytes else { return nil }

        var rising = 0
        let intervals = points.count - 1
        for i in 1..<points.count where points[i].bytes > points[i - 1].bytes { rising += 1 }
        guard Double(rising) / Double(intervals) >= minRisingFraction else { return nil }
        // Require the most recent interval to still be rising so flat processes clear promptly.
        guard points[points.count - 1].bytes > points[points.count - 2].bytes else { return nil }

        let perMin = net / (span / 60.0)
        guard perMin >= minBytesPerMinute else { return nil }
        return MemoryGrowth(bytesPerMinute: perMin, observedSeconds: span)
    }
}
