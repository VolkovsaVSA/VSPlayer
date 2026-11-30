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
    private var lastFrame: (source: Int64, playlist: CMTime?, timestamp: Int64, duration: Int64)?

    func reset() {
        lock.lock()
        bufferedPlaylist = nil
        lastFrame = nil
        lock.unlock()
    }

    // Both ends use EXTINF time. Presentation time may have discarded padding at earlier joins.
    var bufferedDuration: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return bufferedPlaylist.map { ($0.upperBound - $0.lowerBound).seconds }
    }

    func didReadPacket(at time: CMTime?) {
        guard let time else { return }
        lock.lock()
        defer { lock.unlock() }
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
            // Untagged pictures can outlast every measured packet. Resume the ordinary
            // queue estimate once the measured reserve has actually been consumed.
            bufferedPlaylist = time > range.upperBound ? nil : max(range.lowerBound, time) ... range.upperBound
        }
    }

    func remapFrame(_ frame: VideoVTBFrame, segmentOffset: CMTime? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let timebase = frame.timebase
        let oneFrame = Self.frameDurationTicks(timebase: timebase, fps: frame.fps)
        let source = frame.timestamp
        let playlist = segmentOffset.map { frame.cmtime + $0 }
        frame.playlistTime = playlist
        var duration = oneFrame
        if let last = lastFrame {
            let (delta, overflow) = source.subtractingReportingOverflow(last.source)
            let advances = last.source != Int64.min && !overflow && delta > 0
            if advances, delta <= oneFrame * Self.maxPreservedDeltaFrames { duration = delta }

            var step = last.duration
            if let previous = last.playlist {
                if let playlist {
                    // EXTINF bridges a source clock reset; continuous PTS omit padding.
                    let playlistDelta = timebase.ticks(for: playlist - previous)
                    let interval = advances ? min(delta, playlistDelta) : playlistDelta
                    step = interval > 0 ? interval : oneFrame
                } else {
                    step = duration
                    frame.playlistTime = previous + timebase.cmtime(for: step)
                }
            }
            let (next, wraps) = last.timestamp.addingReportingOverflow(step)
            frame.timestamp = wraps ? 0 : next
        } else {
            frame.timestamp = playlist.map(timebase.ticks(for:)) ?? 0
        }
        if playlist == nil {
            frame.duration = duration
        } else if frame.duration <= 0 {
            frame.duration = oneFrame
        }
        lastFrame = (source, frame.playlistTime, frame.timestamp, frame.duration)
    }

    private static func frameDurationTicks(timebase: Timebase, fps: Float) -> Int64 {
        let safeFps = fps.isFinite && fps > 1 ? fps : 1
        let ticks = Double(timebase.den) / (Double(max(timebase.num, 1)) * Double(safeFps))
        return clampToFrameDurationTicks(ticks.rounded())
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

}

private extension Timebase {
    func ticks(for time: CMTime) -> Int64 {
        CMTimeConvertScale(time, timescale: den, method: .roundTowardZero).value / Int64(num)
    }
}
