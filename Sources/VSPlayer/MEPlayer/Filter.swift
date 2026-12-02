//
//  Filter.swift
//  VSPlayer
//
//  Created by kintan on 2021/8/7.
//

import Foundation
import Libavfilter
import Libavutil

class MEFilter {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var bufferSrcContext: UnsafeMutablePointer<AVFilterContext>?
    private var bufferSinkContext: UnsafeMutablePointer<AVFilterContext>?
    private var filters: String?
    let timebase: Timebase
    private let isAudio: Bool
    private var params = AVBufferSrcParameters()
    private let nominalFrameRate: Float
    deinit { reset() }

    init(timebase: Timebase, isAudio: Bool, nominalFrameRate: Float) {
        self.timebase = timebase
        self.isAudio = isAudio
        self.nominalFrameRate = nominalFrameRate
    }

    func reset() {
        graph?.pointee.opaque = nil
        avfilter_graph_free(&graph)
        bufferSrcContext = nil
        bufferSinkContext = nil
    }

    private func setup(filters: String, options: VSOptions) -> Bool {
        graph = avfilter_graph_alloc()
        guard let graph else { return false }
        graph.pointee.opaque = Unmanaged.passUnretained(options).toOpaque()
        var inputs: UnsafeMutablePointer<AVFilterInOut>?
        var outputs: UnsafeMutablePointer<AVFilterInOut>?
        defer {
            avfilter_inout_free(&inputs)
            avfilter_inout_free(&outputs)
        }
        var ret = avfilter_graph_parse2(graph, filters, &inputs, &outputs)
        guard ret >= 0, let inputs, let outputs else { return false }
        let bufferSink = avfilter_get_by_name(isAudio ? "abuffersink" : "buffersink")
        ret = avfilter_graph_create_filter(&bufferSinkContext, bufferSink, "out", nil, nil, graph)
        guard ret >= 0 else { return false }
        ret = avfilter_link(outputs.pointee.filter_ctx, UInt32(outputs.pointee.pad_idx), bufferSinkContext, 0)
        guard ret >= 0 else { return false }
        let buffer = avfilter_get_by_name(isAudio ? "abuffer" : "buffer")
        bufferSrcContext = avfilter_graph_alloc_filter(graph, buffer, "in")
        guard bufferSrcContext != nil else { return false }
        av_buffersrc_parameters_set(bufferSrcContext, &params)
        ret = avfilter_init_str(bufferSrcContext, nil)
        guard ret >= 0 else { return false }
        ret = avfilter_link(bufferSrcContext, 0, inputs.pointee.filter_ctx, UInt32(inputs.pointee.pad_idx))
        guard ret >= 0 else { return false }
        if let ctx = params.hw_frames_ctx {
            let framesCtxData = UnsafeMutableRawPointer(ctx.pointee.data).bindMemory(to: AVHWFramesContext.self, capacity: 1)
            inputs.pointee.filter_ctx.pointee.hw_device_ctx = av_buffer_ref(framesCtxData.pointee.device_ref)
        }
        return avfilter_graph_config(graph, nil) >= 0
    }

    public func filter(options: VSOptions, inputFrame: UnsafeMutablePointer<AVFrame>, completionHandler: (UnsafeMutablePointer<AVFrame>) -> Void) {
        let filters: String
        if isAudio {
            filters = options.audioFilters.joined(separator: ",")
        } else {
            if options.autoDeInterlace, !options.videoFilters.contains("idet") {
                options.videoFilters.append("idet")
            }
            filters = options.videoFilters.joined(separator: ",")
        }
        guard !filters.isEmpty else {
            if graph != nil { reset() }
            completionHandler(inputFrame)
            return
        }
        var params = AVBufferSrcParameters()
        params.format = inputFrame.pointee.format
        params.time_base = timebase.rational
        params.width = inputFrame.pointee.width
        params.height = inputFrame.pointee.height
        params.sample_aspect_ratio = inputFrame.pointee.sample_aspect_ratio
        params.frame_rate = AVRational(num: 1, den: Int32(nominalFrameRate))
        params.hw_frames_ctx = inputFrame.pointee.hw_frames_ctx
        params.sample_rate = inputFrame.pointee.sample_rate
        params.ch_layout = inputFrame.pointee.ch_layout
        if graph == nil || self.params != params || self.filters != filters {
            reset()
            self.params = params
            self.filters = filters
            if !setup(filters: filters, options: options) {
                reset()
                completionHandler(inputFrame)
                return
            }
        }
        if av_buffersrc_add_frame_flags(bufferSrcContext, inputFrame, 0) >= 0 {
            readOutput(into: inputFrame, completionHandler: completionHandler)
        }
    }

    func finish(into frame: UnsafeMutablePointer<AVFrame>, completionHandler: (UnsafeMutablePointer<AVFrame>) -> Void) {
        guard let bufferSrcContext else { return }
        defer { reset() }
        if av_buffersrc_add_frame_flags(bufferSrcContext, nil, 0) >= 0 {
            readOutput(into: frame, completionHandler: completionHandler)
        }
    }

    private func readOutput(into frame: UnsafeMutablePointer<AVFrame>, completionHandler: (UnsafeMutablePointer<AVFrame>) -> Void) {
        let outputTimeBase = av_buffersink_get_time_base(bufferSinkContext)
        while av_buffersink_get_frame_flags(bufferSinkContext, frame, 0) >= 0 {
            // Filters such as yadif assign a distinct presentation time to each output field.
            if frame.pointee.pts != Int64.min {
                frame.pointee.pts = av_rescale_q(frame.pointee.pts, outputTimeBase, timebase.rational)
                frame.pointee.best_effort_timestamp = frame.pointee.pts
            }
            frame.pointee.duration = av_rescale_q(frame.pointee.duration, outputTimeBase, timebase.rational)
            completionHandler(frame)
            av_frame_unref(frame)
        }
    }
}
