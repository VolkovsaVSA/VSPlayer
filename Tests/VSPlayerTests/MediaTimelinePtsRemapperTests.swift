@testable import VSPlayer
import CoreMedia
import XCTest

final class MediaTimelinePtsRemapperTests: XCTestCase {
    func testPresentationStartsAtZeroAndBoundsAnUntaggedDiscontinuity() {
        let remapper = MediaTimelinePtsRemapper()
        let frames = [frame(90_000), frame(93_600), frame(180_000)]
        frames.forEach { remapper.remapFrame($0) }
        XCTAssertEqual(frames.map(\.timestamp), [0, 3_600, 7_200])
    }

    func testCompressedFrameSpacingIsPreserved() {
        let remapper = MediaTimelinePtsRemapper()
        let frames = (0 ..< 8).map { frame(Int64($0) * 900) }
        frames.forEach { remapper.remapFrame($0) }
        XCTAssertEqual(frames.map(\.timestamp), [0, 3_600, 4_500, 5_400, 6_300, 7_200, 8_100, 9_000])
        XCTAssertEqual(frames.dropFirst().map(\.duration), Array(repeating: 900, count: 7))
    }

    func testResetDiscardsThePresentationAnchor() {
        let remapper = MediaTimelinePtsRemapper()
        remapper.remapFrame(frame(90_000))
        remapper.reset()
        let next = frame(180_000)
        remapper.remapFrame(next)
        XCTAssertEqual(next.timestamp, 0)
    }

    func testMissingAndExtremeTimestampsDoNotOverflow() {
        let remapper = MediaTimelinePtsRemapper()
        var previous: Int64 = -1
        for source in [Int64.min, 0, Int64.max, 7_200, Int64.min, -1, Int64.max] {
            let picture = frame(source)
            remapper.remapFrame(picture)
            XCTAssertGreaterThan(picture.timestamp, previous)
            XCTAssertGreaterThan(picture.duration, 0)
            XCTAssertLessThanOrEqual(picture.duration, 7_200)
            previous = picture.timestamp
        }
    }

    func testInvalidFrameRatesDoNotOverflow() {
        for fps: Float in [0, .nan, .infinity, -.infinity, .leastNonzeroMagnitude] {
            let remapper = MediaTimelinePtsRemapper()
            let picture = frame(Int64.max, fps: fps, denominator: Int32.max)
            remapper.remapFrame(picture)
            XCTAssertEqual(picture.timestamp, 0)
            XCTAssertGreaterThan(picture.duration, 0)
        }
    }

    func testHlsTimelinePreservesSparseFastForwardFramesInsideAndAcrossSegments() {
        let remapper = MediaTimelinePtsRemapper()
        for (source, offset, expected) in [(10.0, -10.0, 0.0), (11.5, -10.0, 1.5), (50.0, -48.0, 2.0), (51.0, -48.0, 3.0)] {
            let picture = VideoVTBFrame(fps: 25, isDovi: false)
            picture.timebase = Timebase(num: 1, den: 90_000)
            picture.timestamp = Int64(source * 90_000)
            remapper.remapFrame(picture, segmentOffset: CMTime(seconds: offset, preferredTimescale: 90_000))
            XCTAssertEqual(picture.cmtime.seconds, expected, accuracy: 0.001)
        }
    }

    func testSparseFramesKeepTheirSpacingAndAnUntaggedFrameContinuesFromTheLastPicture() {
        let remapper = MediaTimelinePtsRemapper()
        let frames = [frame(720_000, fps: 20), frame(765_000, fps: 20), frame(769_500, fps: 20)]
        let offset = CMTime(value: -6, timescale: 1)
        remapper.remapFrame(frames[0], segmentOffset: offset)
        remapper.remapFrame(frames[1], segmentOffset: offset)
        remapper.remapFrame(frames[2])

        XCTAssertEqual(frames.map(\.timestamp), [180_000, 225_000, 229_500])
    }

    func testMissingSegmentOffsetKeepsOnePresentationClock() {
        let timeline = MediaTimelinePtsRemapper()
        let frames = [0, 10, 20, 30].map { frame(Int64($0), denominator: 1_000) }
        for (index, picture) in frames.enumerated() {
            timeline.remapFrame(picture, segmentOffset: index == 1 ? nil : .zero)
        }
        XCTAssertEqual(frames.map(\.timestamp), [0, 10, 20, 30])
        XCTAssertEqual(frames.compactMap(\.playlistTime).map(\.seconds), [0, 0.01, 0.02, 0.03])
    }

    func testPaddedSegmentsKeepContinuousSourceTimeAndTimestampResetsFollowThePlaylist() {
        let remapper = MediaTimelinePtsRemapper()
        // A 4s segment has its last picture at 3.4s. The next picture is only 100ms later.
        // The third segment restarts its source clock at zero.
        let offsets = [0.0, 0.5, 8.0].map { CMTime(seconds: $0, preferredTimescale: 90_000) }
        let samples = [(0, 0.0, 0.0), (0, 0.5, 0.5), (0, 3.4, 3.4), (1, 3.5, 3.5), (1, 6.5, 6.5), (2, 0.0, 7.5)]
        for (index, source, expected) in samples {
            let picture = frame(Int64((source * 90_000).rounded()), fps: 20)
            remapper.remapFrame(picture, segmentOffset: offsets[index])
            XCTAssertEqual(picture.cmtime.seconds, expected, accuracy: 0.001)
        }
    }

    func testPlayableUsesReadAndPresentedPlaylistTimesForSparseVideo() throws {
        let options = VSOptions()
        options.isServerPacedStream = true
        options.isSecondOpen = false
        options.preferredForwardBufferDuration = 5
        let track = SyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: 4, options: options)
        let timeline = options.mediaTimelinePtsRemapper
        let first = frame(90_000)
        let next = frame(180_000)
        timeline.remapFrame(first, segmentOffset: CMTime(value: 9, timescale: 1))
        timeline.remapFrame(next, segmentOffset: CMTime(value: 11, timescale: 1))
        track.outputRenderQueue.push(first)
        track.outputRenderQueue.push(next)
        timeline.didReadPacket(at: try XCTUnwrap(first.playlistTime))
        timeline.didReadPacket(at: CMTime(value: 15, timescale: 1))
        timeline.didReadPacket(at: CMTime(value: 14, timescale: 1)) // A reordered B-frame.

        let ready = options.playable(capacitys: [track], isFirst: true, isSeek: false)
        timeline.didReadPacket(at: nil)
        XCTAssertEqual(timeline.bufferedDuration, 5)
        timeline.didReadPacket(at: CMTime(value: 15, timescale: 1))
        XCTAssertTrue(options.playable(capacitys: [track], isFirst: true, isSeek: false).isPlayable)
        XCTAssertEqual(ready.loadedTime, 5)
        XCTAssertTrue(ready.isPlayable)
        XCTAssertEqual(next.seconds, 11) // Presentation omitted two seconds of EXTINF padding.
        timeline.didOutputFrame(at: try XCTUnwrap(next.playlistTime))
        let underrun = options.playable(capacitys: [track], isFirst: false, isSeek: false)
        XCTAssertEqual(underrun.loadedTime, 2)
        XCTAssertFalse(underrun.isPlayable)

        timeline.didReadPacket(at: nil)
        XCTAssertEqual(timeline.bufferedDuration, 2)
        timeline.didOutputFrame(at: CMTime(value: 16, timescale: 1))
        XCTAssertNil(timeline.bufferedDuration)
        timeline.didReadPacket(at: CMTime(value: 50, timescale: 1))
        XCTAssertEqual(timeline.bufferedDuration, 0)
        timeline.reset()
        XCTAssertNil(timeline.bufferedDuration)
    }

    private func frame(_ pts: Int64, fps: Float = 25, denominator: Int32 = 90_000) -> VideoVTBFrame {
        let picture = VideoVTBFrame(fps: fps, isDovi: false)
        picture.timebase = Timebase(num: 1, den: denominator)
        picture.timestamp = pts
        return picture
    }
}
