import CoreMedia
import Libavformat
import XCTest
@testable import VSPlayer

final class HlsSegmentMetadataTests: XCTestCase {
    func testExpiredWindowReportsLostTimingAndAFreshOpenStartsAtZero() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segment = try XCTUnwrap(Bundle.module.url(forResource: "hls-first", withExtension: "ts"))
        try FileManager.default.copyItem(at: segment, to: dir.appendingPathComponent("frame.ts"))
        let url = dir.appendingPathComponent("archive.m3u8")
        func publish(sequence: Int, finished: Bool) throws {
            let window = String(repeating: "#EXTINF:0.6,\nframe.ts\n", count: 3)
            let playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(sequence)\n" +
                window + (finished ? "#EXT-X-ENDLIST\n" : "")
            try playlist.write(to: url, atomically: true, encoding: .utf8)
        }
        func openPlaylist() throws -> UnsafeMutablePointer<AVFormatContext>? {
            var context: UnsafeMutablePointer<AVFormatContext>?
            var settings: OpaquePointer?
            av_dict_set(&settings, "export_segment_metadata", "1", 0)
            av_dict_set(&settings, "live_start_index", "0", 0)
            av_dict_set(&settings, "max_reload", "8", 0)
            defer { av_dict_free(&settings) }
            XCTAssertEqual(avformat_open_input(&context, url.path, nil, &settings), 0)
            return try XCTUnwrap(context)
        }

        try publish(sequence: 0, finished: false)
        var context = try openPlaylist()
        defer { avformat_close_input(&context) }
        try publish(sequence: 10, finished: true)
        var sawOffset = false
        XCTAssertThrowsError(try {
            let packet = Packet()
            while av_read_frame(context, packet.corePacket) >= 0 {
                if try packet.segmentOffset != nil { sawOffset = true }
                av_packet_unref(packet.corePacket)
            }
        }()) { error in
            XCTAssertEqual((error as NSError).domain, VSPlayerErrorDomain)
            XCTAssertEqual((error as NSError).code, VSPlayerErrorCode.hlsTimelineLost.rawValue)
        }
        XCTAssertTrue(sawOffset)
        avformat_close_input(&context)

        context = try openPlaylist()
        let packet = Packet()
        XCTAssertEqual(av_read_frame(context, packet.corePacket), 0)
        let offset = try XCTUnwrap(packet.segmentOffset)
        let stream = try XCTUnwrap(context?.pointee.streams[0])
        let pts = try XCTUnwrap(packet.corePacket).pointee.pts
        XCTAssertEqual(Double(pts) * av_q2d(stream.pointee.time_base) + offset.seconds, 0, accuracy: 0.001)
    }

    func testReadAheadAndDecoderDrainKeepTheOriginatingSegment() throws {
        let frames = try decode(exportMetadata: true)
        XCTAssertEqual(frames.count, 12)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.cmtime.seconds, Double(index) / 10, accuracy: 0.001)
        }
    }

    func testUntitledSegmentsPreserveTimeWhenAnIntermediateSegmentCannotBeRead() throws {
        let frames = try decode(exportMetadata: true, playlist: "skipped")
        XCTAssertEqual(frames.count, 12)
        for (index, frame) in frames.enumerated() {
            let missingDuration = index < 6 ? 0.0 : 1.7
            XCTAssertEqual(frame.cmtime.seconds, Double(index) / 10 + missingDuration, accuracy: 0.001)
        }
    }

    func testUnmodifiedHlsOptionsDoNotExportOrNormalizeSegmentTiming() throws {
        let frames = try decode(exportMetadata: false)
        XCTAssertEqual(frames.count, 12)
        XCTAssertGreaterThan(try XCTUnwrap(frames.last).cmtime.seconds, 20)
    }

    private func decode(exportMetadata: Bool, playlist: String = "segments") throws -> [VideoVTBFrame] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: playlist, withExtension: "m3u8"))
        var context: UnsafeMutablePointer<AVFormatContext>?
        var settings: OpaquePointer?
        if exportMetadata { av_dict_set(&settings, "export_segment_metadata", "1", 0) }
        defer { av_dict_free(&settings) }
        XCTAssertEqual(avformat_open_input(&context, url.path, nil, &settings), 0)
        let format = try XCTUnwrap(context)
        defer { avformat_close_input(&context) }
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(format, nil), 0)
        let stream = try XCTUnwrap(format.pointee.streams[0])
        let track = try XCTUnwrap(FFmpegAssetTrack(stream: stream))
        let options = VSOptions()
        options.hardwareDecode = false
        options.isServerPacedStream = exportMetadata
        let decoder = FFmpegDecode(assetTrack: track, options: options)
        defer { decoder.shutdown() }
        var frames: [VideoVTBFrame] = []
        let receive: (Result<MEFrame, Error>) -> Void = { result in
            switch result {
            case let .success(frame):
                if let frame = frame as? VideoVTBFrame { frames.append(frame) }
            case let .failure(error): XCTFail("Decode failed: \(error)")
            }
        }
        while true {
            let packet = Packet()
            guard av_read_frame(format, packet.corePacket) >= 0 else { break }
            packet.assetTrack = track
            decoder.decodeFrame(from: packet, completionHandler: receive)
        }
        decoder.drain(completionHandler: receive)
        return frames
    }
}
