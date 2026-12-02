import AVFoundation
import Libavformat
@testable import VSPlayer
import XCTest

class AudioTest: XCTestCase {
    func testChannelLayout() {
        for (tag, mask) in layoutMapTuple {
            assert(tag: tag, mask: mask)
        }
    }

    private func assert(tag: AudioChannelLayoutTag, mask: UInt64) {
        let channelLayout = AVAudioChannelLayout(layout: tag.channelLayout)
        XCTAssertEqual(channelLayout.channelLayout().u.mask == mask, true)
    }

    func testAudioBufferUsesTheCodecFrameDuration() throws {
        let context = try XCTUnwrap(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try XCTUnwrap(avformat_new_stream(context, nil))
        let parameters = try XCTUnwrap(stream.pointee.codecpar)
        parameters.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        parameters.pointee.codec_id = AV_CODEC_ID_AAC
        parameters.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
        av_channel_layout_default(&parameters.pointee.ch_layout, 1)
        stream.pointee.time_base = AVRational(num: 1, den: 90_000)

        for (sampleRate, samplesPerFrame, expectedRate): (Int32, Int32, Float) in [
            (8_000, 1_024, 7.8125), (44_100, 1_024, 43.06640625), (8_000, 0, 48)
        ] {
            parameters.pointee.sample_rate = sampleRate
            parameters.pointee.frame_size = samplesPerFrame
            let track = try XCTUnwrap(FFmpegAssetTrack(stream: stream))
            XCTAssertEqual(track.nominalFrameRate, expectedRate)
            XCTAssertEqual(VSOptions().audioFrameMaxCount(fps: track.nominalFrameRate, channelCount: 1), 12)
        }
    }

    func testAudioDisableDefaultsToFalse() {
        let options = VSOptions()
        XCTAssertFalse(options.audioDisable)
    }
}
