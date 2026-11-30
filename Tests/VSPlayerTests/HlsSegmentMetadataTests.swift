import CoreMedia
import Libavformat
import XCTest
@testable import VSPlayer

final class HlsSegmentMetadataTests: XCTestCase {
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
