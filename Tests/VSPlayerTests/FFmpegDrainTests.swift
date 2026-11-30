import Libavformat
import XCTest
@testable import VSPlayer

final class FFmpegDrainTests: XCTestCase {
    func testEOFDeliversDelayedBFramesInPresentationOrder() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "delayed-frames", withExtension: "mkv"))
        var context: UnsafeMutablePointer<AVFormatContext>?
        XCTAssertEqual(avformat_open_input(&context, url.path, nil, nil), 0)
        let format = try XCTUnwrap(context)
        defer { avformat_close_input(&context) }
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(format, nil), 0)
        let stream = try XCTUnwrap(format.pointee.streams[0])
        let track = try XCTUnwrap(FFmpegAssetTrack(stream: stream))
        let options = VSOptions()
        options.hardwareDecode = false
        options.isServerPacedStream = true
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
        XCTAssertLessThan(frames.count, 12, "The fixture must exercise delayed output")
        decoder.drain(completionHandler: receive)
        XCTAssertEqual(frames.count, 12)
        let times = frames.map { $0.cmtime.seconds }
        XCTAssertEqual(times.count, 12)
        for (index, time) in times.enumerated() {
            XCTAssertEqual(time, Double(index) / 10, accuracy: 0.001)
        }
    }

    func testFinishedQueueDrainsOnceAndASeekReopensIt() {
        let queue = CircularBuffer<VideoVTBFrame>()
        let frame = VideoVTBFrame(fps: 25, isDovi: false)
        queue.push(frame)
        queue.finish()
        queue.finish()
        queue.push(frame)
        XCTAssertTrue(queue.pop(wait: true) === frame)
        XCTAssertNil(queue.pop(wait: true))
        queue.flush()
        XCTAssertFalse(queue.isFinished)
        queue.push(frame)
        XCTAssertTrue(queue.pop() === frame)
    }

    func testEmptyEOFWakesTheWaitingDecoder() {
        let track = AsyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: 2, options: VSOptions())
        defer { track.shutdown() }
        track.decode()
        track.finish()
        let deadline = Date().addingTimeInterval(2)
        while !track.isFinished, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertTrue(track.isFinished)
        XCTAssertEqual(track.frameCount, 0)
    }

    func testAsyncEOFDrainsPacketsAndDelayedFramesBeforeFinishing() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "delayed-frames", withExtension: "mkv"))
        var context: UnsafeMutablePointer<AVFormatContext>?
        XCTAssertEqual(avformat_open_input(&context, url.path, nil, nil), 0)
        let format = try XCTUnwrap(context)
        defer { avformat_close_input(&context) }
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(format, nil), 0)
        let asset = try XCTUnwrap(FFmpegAssetTrack(stream: try XCTUnwrap(format.pointee.streams[0])))
        let options = VSOptions()
        options.hardwareDecode = false
        let track = AsyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: 2, options: options)
        defer { track.shutdown() }
        track.decode()
        while true {
            let packet = Packet()
            guard av_read_frame(format, packet.corePacket) >= 0 else { break }
            packet.assetTrack = asset
            track.putPacket(packet: packet)
        }
        track.finish()
        var timestamps: [Double] = []
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let frame = track.getOutputRender(where: nil) { timestamps.append(frame.cmtime.seconds) }
            else { Thread.sleep(forTimeInterval: 0.001) }
        } while (!track.isFinished || track.frameCount > 0) && Date() < deadline
        XCTAssertTrue(track.isFinished)
        XCTAssertEqual(timestamps.count, 12)
        XCTAssertEqual(try XCTUnwrap(timestamps.last), 1.1, accuracy: 0.001)
    }
}
