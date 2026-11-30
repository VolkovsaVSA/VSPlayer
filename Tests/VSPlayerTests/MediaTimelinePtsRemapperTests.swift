@testable import VSPlayer
import CoreMedia
import XCTest

final class MediaTimelinePtsRemapperTests: XCTestCase {
    func testPresentationNormalizationKeepsSourceTime() {
        let remapper = MediaTimelinePtsRemapper()
        let frames = [frame(90_000), frame(93_600), frame(180_000)]
        frames.forEach(remapper.remapFrame)
        XCTAssertEqual(frames.map(\.timestamp), [0, 3_600, 7_200])
        XCTAssertEqual(frames.map { $0.sourceTime?.value }, [90_000, 93_600, 180_000])
    }

    func testCompressedFrameSpacingIsPreserved() {
        let remapper = MediaTimelinePtsRemapper()
        let frames = (0 ..< 8).map { frame(Int64($0) * 900) }
        frames.forEach(remapper.remapFrame)
        XCTAssertEqual(frames.map(\.timestamp), [0, 3_600, 4_500, 5_400, 6_300, 7_200, 8_100, 9_000])
        XCTAssertEqual(frames.dropFirst().map(\.duration), Array(repeating: 900, count: 7))
    }

    func testResetDiscardsOnlyThePresentationAnchor() {
        let remapper = MediaTimelinePtsRemapper()
        remapper.remapFrame(frame(90_000))
        remapper.reset()
        let next = frame(180_000)
        remapper.remapFrame(next)
        XCTAssertEqual(next.timestamp, 0)
        XCTAssertEqual(next.sourceTime?.value, 180_000)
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
        let first = HlsSegment(sequence: 1, title: "first", startTime: CMTime(seconds: 10, preferredTimescale: 90_000),
                               mediaTime: .zero, duration: CMTime(seconds: 2, preferredTimescale: 90_000))
        let next = HlsSegment(sequence: 2, title: "next", startTime: CMTime(seconds: 50, preferredTimescale: 90_000),
                              mediaTime: CMTime(seconds: 2, preferredTimescale: 90_000), duration: CMTime(seconds: 2, preferredTimescale: 90_000))
        for (source, segment, expected) in [(10.0, first, 0.0), (11.5, first, 1.5), (50.0, next, 2.0), (51.0, next, 3.0)] {
            let picture = VideoVTBFrame(fps: 25, isDovi: false)
            picture.timebase = Timebase(num: 1, den: 90_000)
            picture.timestamp = Int64(source * 90_000)
            picture.hlsSegment = segment
            remapper.remapFrame(picture)
            XCTAssertEqual(picture.cmtime.seconds, expected, accuracy: 0.001)
            XCTAssertEqual(picture.sourceTime?.seconds, source)
        }
    }

    func testSparseFramesKeepTheirSpacingAndAnUntaggedFrameContinuesFromTheLastPicture() {
        let remapper = MediaTimelinePtsRemapper()
        let segment = HlsSegment(sequence: 4, title: "preview", startTime: CMTime(value: 8, timescale: 1),
                                 mediaTime: CMTime(value: 2, timescale: 1), duration: CMTime(value: 1, timescale: 1))
        let frames = [frame(720_000, fps: 20), frame(765_000, fps: 20), frame(769_500, fps: 20)]
        frames[0].hlsSegment = segment
        frames[1].hlsSegment = segment

        frames.forEach(remapper.remapFrame)

        XCTAssertEqual(frames.map(\.timestamp), [180_000, 225_000, 229_500])
    }

    func testPaddedSegmentsKeepContinuousSourceTimeAndTimestampResetsFollowThePlaylist() {
        let remapper = MediaTimelinePtsRemapper()
        // A 4s segment has its last picture at 3.4s. The next picture is only 100ms later.
        // The third segment restarts its source clock at zero.
        let segments = [0.0, 3.5, 0].enumerated().map { index, start in
            HlsSegment(sequence: Int64(index), title: "", startTime: CMTime(seconds: start, preferredTimescale: 90_000),
                       mediaTime: CMTime(value: Int64(index * 4), timescale: 1), duration: CMTime(value: 4, timescale: 1))
        }
        let samples = [(0, 0.0, 0.0), (0, 0.5, 0.5), (0, 3.4, 3.4), (1, 3.5, 3.5), (1, 6.5, 6.5), (2, 0.0, 7.5)]
        for (index, source, expected) in samples {
            let picture = frame(Int64((source * 90_000).rounded()), fps: 20)
            picture.hlsSegment = segments[index]
            remapper.remapFrame(picture)
            XCTAssertEqual(picture.cmtime.seconds, expected, accuracy: 0.001)
        }
    }

    private func frame(_ pts: Int64, fps: Float = 25, denominator: Int32 = 90_000) -> VideoVTBFrame {
        let picture = VideoVTBFrame(fps: fps, isDovi: false)
        picture.timebase = Timebase(num: 1, den: denominator)
        picture.timestamp = pts
        return picture
    }
}
