//
//  MediaTimelinePtsRemapper.swift
//  VSPlayer
//
//  Created by Sergei Volkov on 2026/8/11.
//

import Foundation
import CoreMedia

/// Maps decoded video onto a continuous media timeline without changing compressed packets.
/// With HLS segment metadata, EXTINF supplies the segment's media start and source PTS
/// preserves every interval within it, including sparse fast-forward frames.
///
/// Other server-paced sources keep the bounded PTS-delta fallback: small deltas are
/// preserved, discontinuities and missing timestamps advance by one nominal frame.
/// Each picture retains its original presentation time for the application's archive clock.
final class MediaTimelinePtsRemapper: @unchecked Sendable {
    /// Deltas wider than this many frame slots are treated as segment discontinuities.
    private static let maxPreservedDeltaFrames: Int64 = 2
    /// Keeps `oneFrame * maxPreservedDeltaFrames` inside `Int64`.
    private static let maxFrameDurationTicks = Int64.max / maxPreservedDeltaFrames

    private let lock = NSLock()
    private var nextPts: Int64 = 0
    private var lastOriginalPts: Int64?
    private var cachedFrameDuration: Int64 = 0
    private var cachedTimebaseDen: Int32 = 0
    private var cachedTimebaseNum: Int32 = 0
    private var cachedFps: Float = 0

    func reset() {
        lock.lock()
        nextPts = 0
        lastOriginalPts = nil
        cachedFrameDuration = 0
        cachedTimebaseDen = 0
        cachedTimebaseNum = 0
        cachedFps = 0
        lock.unlock()
    }

    func remapFrame(_ frame: VideoVTBFrame) {
        lock.lock()
        defer { lock.unlock() }
        let oneFrame = frameDurationTicksLocked(timebase: frame.timebase, fps: frame.fps)
        let originalPts = frame.timestamp
        frame.sourceTime = frame.cmtime
        if let segment = frame.hlsSegment {
            // EXTINF defines the media timeline. Preserve sparse fast-forward frames and
            // variable frame intervals inside a segment instead of collapsing their PTS.
            let time = segment.mediaTime + frame.cmtime - segment.startTime
            frame.timestamp = CMTimeConvertScale(time, timescale: frame.timebase.den,
                                                method: .roundTowardZero).value / Int64(frame.timebase.num)
            if frame.duration <= 0 { frame.duration = oneFrame }
            return
        }
        let duration = durationTicksLocked(originalPts: originalPts, oneFrame: oneFrame)
        frame.timestamp = nextPts
        frame.duration = duration
        advanceLocked(by: duration)
        lastOriginalPts = Self.isUsableTimestamp(originalPts) ? originalPts : nil
    }

    /// Restarts the timeline instead of trapping if the accumulation ever leaves `Int64`.
    private func advanceLocked(by duration: Int64) {
        let (advanced, overflow) = nextPts.addingReportingOverflow(duration)
        nextPts = overflow ? 0 : advanced
    }

    private func durationTicksLocked(originalPts: Int64, oneFrame: Int64) -> Int64 {
        guard let lastOriginalPts, Self.isUsableTimestamp(originalPts), originalPts > lastOriginalPts else {
            return oneFrame
        }
        let (delta, deltaOverflow) = originalPts.subtractingReportingOverflow(lastOriginalPts)
        let (maxPreserved, maxPreservedOverflow) = oneFrame.multipliedReportingOverflow(by: Self.maxPreservedDeltaFrames)
        guard !deltaOverflow, !maxPreservedOverflow, delta <= maxPreserved else {
            return oneFrame
        }
        return max(1, delta)
    }

    private func frameDurationTicksLocked(timebase: Timebase, fps: Float) -> Int64 {
        let safeFps = fps.isFinite && fps > 1 ? fps : 1
        if cachedFrameDuration > 0,
           cachedTimebaseDen == timebase.den,
           cachedTimebaseNum == timebase.num,
           abs(cachedFps - safeFps) < 0.01
        {
            return cachedFrameDuration
        }
        let secondsPerFrame = 1 / Double(safeFps)
        let ticks = (secondsPerFrame * Double(timebase.den) / Double(max(timebase.num, 1))).rounded()
        cachedFrameDuration = Self.clampToFrameDurationTicks(ticks)
        cachedTimebaseDen = timebase.den
        cachedTimebaseNum = timebase.num
        cachedFps = safeFps
        return cachedFrameDuration
    }

    /// A broken stream header can yield a non-finite or out-of-range tick count.
    private static func clampToFrameDurationTicks(_ ticks: Double) -> Int64 {
        guard ticks.isFinite, ticks >= 1 else {
            return 1
        }
        guard ticks < Double(maxFrameDurationTicks) else {
            return maxFrameDurationTicks
        }
        return Int64(ticks)
    }

    /// `AV_NOPTS_VALUE`: the demuxer reports no timestamp for this packet, which RTSP sources do.
    private static func isUsableTimestamp(_ timestamp: Int64) -> Bool {
        timestamp != Int64.min
    }
}
