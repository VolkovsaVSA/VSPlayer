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
final class MediaTimelinePtsRemapper: @unchecked Sendable {
    /// Deltas wider than this many frame slots are treated as segment discontinuities.
    private static let maxPreservedDeltaFrames: Int64 = 2
    /// Keeps `oneFrame * maxPreservedDeltaFrames` inside `Int64`.
    private static let maxFrameDurationTicks = Int64.max / maxPreservedDeltaFrames

    private let lock = NSLock()
    private var bufferedPlaylist: ClosedRange<CMTime>?
    private var nextPts: Int64 = 0
    private var lastOriginalPts: Int64?
    private var lastHlsFrame: (source: CMTime, playlist: CMTime, presentation: CMTime)?
    private var cachedFrameDuration: Int64 = 0
    private var cachedTimebaseDen: Int32 = 0
    private var cachedTimebaseNum: Int32 = 0
    private var cachedFps: Float = 0

    func reset() {
        lock.lock()
        bufferedPlaylist = nil
        nextPts = 0
        lastOriginalPts = nil
        lastHlsFrame = nil
        cachedFrameDuration = 0
        cachedTimebaseDen = 0
        cachedTimebaseNum = 0
        cachedFps = 0
        lock.unlock()
    }

    // Both ends use EXTINF time. Presentation time may have discarded padding at earlier joins.
    var bufferedDuration: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return bufferedPlaylist.map { ($0.upperBound - $0.lowerBound).seconds }
    }

    func didReadPacket(at time: CMTime?) {
        lock.lock()
        defer { lock.unlock() }
        guard let time else {
            bufferedPlaylist = nil
            return
        }
        // Decode order can put B-frames behind the newest packet already read.
        if let range = bufferedPlaylist {
            bufferedPlaylist = range.lowerBound ... max(range.upperBound, time)
        } else {
            bufferedPlaylist = time ... time
        }
    }

    func didOutputFrame(at time: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        if let range = bufferedPlaylist {
            bufferedPlaylist = min(max(range.lowerBound, time), range.upperBound) ... range.upperBound
        }
    }

    func remapFrame(_ frame: VideoVTBFrame, segmentOffset: CMTime? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let oneFrame = frameDurationTicksLocked(timebase: frame.timebase, fps: frame.fps)
        let originalPts = frame.timestamp
        if let segmentOffset {
            let source = frame.cmtime
            let playlist = source + segmentOffset
            frame.playlistTime = playlist
            var presentation = playlist
            if let last = lastHlsFrame {
                // Both clocks agree inside a segment. At a boundary, EXTINF can include
                // padding, while source PTS can reset or jump across a recording gap.
                let sourceDelta = source - last.source
                let playlistDelta = playlist - last.playlist
                let step = sourceDelta > .zero ? min(sourceDelta, playlistDelta) : playlistDelta
                presentation = last.presentation + (step > .zero ? step : frame.timebase.cmtime(for: oneFrame))
            }
            lastHlsFrame = (source, playlist, presentation)
            nextPts = CMTimeConvertScale(presentation, timescale: frame.timebase.den,
                                         method: .roundTowardZero).value / Int64(frame.timebase.num)
            if frame.duration <= 0 { frame.duration = oneFrame }
        } else {
            frame.duration = durationTicksLocked(originalPts: originalPts, oneFrame: oneFrame)
        }
        frame.timestamp = nextPts
        advanceLocked(by: frame.duration)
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
