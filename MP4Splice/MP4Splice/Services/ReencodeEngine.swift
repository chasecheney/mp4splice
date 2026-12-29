import Foundation
import AVFoundation

/// Re-encodes an asset (or composition) to MP4 using an AVAssetReader -> AVAssetWriter
/// pipeline. This gives explicit control over codec, bitrate, and audio sample rate.
/// On Apple Silicon, VideoToolbox routes H.264/HEVC encoding through the hardware media
/// engine automatically, so this path is hardware-accelerated.
enum ReencodeEngine {

    static func encode(asset: AVAsset,
                       videoComposition providedComposition: AVMutableVideoComposition? = nil,
                       timeRange: CMTimeRange?,
                       to outputURL: URL,
                       settings: EncodeSettings,
                       progress: @escaping @MainActor (Double) -> Void) async throws {

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { throw VideoError.noVideoTrack(outputURL) }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let videoComposition: AVMutableVideoComposition
        let outWidth: Int
        let outHeight: Int

        if let providedComposition {
            // Caller already built a composition sized to the desired output (join path).
            videoComposition = providedComposition
            outWidth = Int(providedComposition.renderSize.width)
            outHeight = Int(providedComposition.renderSize.height)
        } else {
            // Single-source path (split): normalize rotation/size, then scale via the writer.
            let vc = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
            vc.frameDuration = settings.frameRate.frameDuration
            let renderSize = vc.renderSize
            let aspect = renderSize.height > 0 ? renderSize.width / renderSize.height : 16.0 / 9.0
            var h = settings.resolution.targetHeight
            var w = Int((Double(h) * aspect).rounded())
            w -= w % 2
            h -= h % 2
            videoComposition = vc
            outWidth = w
            outHeight = h
        }
        let outFps = settings.frameRate.fps

        let fullDuration = try await asset.load(.duration)
        let range = timeRange ?? CMTimeRange(start: .zero, duration: fullDuration)
        let totalSeconds = range.duration.seconds

        // MARK: Reader
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range

        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        videoOutput.videoComposition = videoComposition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw VideoError.compositionFailed }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ])
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) { reader.add(out); audioOutput = out }
        }

        // MARK: Writer
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: Int(settings.videoBitrateMbps * 1_000_000),
            AVVideoExpectedSourceFrameRateKey: Int(outFps.rounded())
        ]
        if settings.codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        // VideoToolbox scales incoming frames to these dimensions during encode.
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: settings.codec.avCodec,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoScalingModeKey: settings.fillFrame ? AVVideoScalingModeResizeAspectFill : AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression
        ])
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw VideoError.exportSessionUnavailable }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: Double(settings.audioSampleRate),
                AVEncoderBitRateKey: settings.audioBitrateKbps * 1000
            ])
            ai.expectsMediaDataInRealTime = false
            if writer.canAdd(ai) { writer.add(ai); audioInput = ai }
        }

        // MARK: Run
        guard reader.startReading() else {
            throw VideoError.exportFailed(reader.error?.localizedDescription ?? "reader failed to start")
        }
        guard writer.startWriting() else {
            throw VideoError.exportFailed(writer.error?.localizedDescription ?? "writer failed to start")
        }
        writer.startSession(atSourceTime: range.start)

        var pumps = [SamplePump(output: videoOutput, input: videoInput, label: "reencode.video") { pts in
            guard totalSeconds > 0 else { return }
            let p = min(max((pts - range.start.seconds) / totalSeconds, 0), 1)
            Task { @MainActor in progress(p) }
        }]
        if let audioOutput, let audioInput {
            pumps.append(SamplePump(output: audioOutput, input: audioInput, label: "reencode.audio"))
        }
        let allPumps = pumps

        // A failed writer stops asking for data, so without this check the pumps would wait forever.
        let writerBox = UncheckedSendableBox(writer)
        let watchdog = Task {
            while !Task.isCancelled {
                if writerBox.value.status != .writing {
                    allPumps.forEach { $0.stop() }
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for pump in allPumps { group.addTask { await pump.run() } }
            }
        } onCancel: {
            allPumps.forEach { $0.stop() }
        }
        watchdog.cancel()

        // The pumps are idle now, so the reader and writer can be torn down safely.
        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw VideoError.cancelled
        }
        if writer.status == .failed {
            reader.cancelReading()
            throw VideoError.exportFailed(writer.error?.localizedDescription ?? "write error")
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw VideoError.exportFailed(reader.error?.localizedDescription ?? "read error")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VideoError.exportFailed(writer.error?.localizedDescription ?? "write error")
        }
        await progress(1.0)
    }
}

/// Copies sample buffers from a reader output to a writer input on its own serial queue.
/// `run()` returns when the output is exhausted, the writer rejects a sample, or `stop()` is called.
/// Unchecked Sendable: `stopped` is lock-protected and everything else is touched only on `queue`.
private final class SamplePump: @unchecked Sendable {
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput
    private let queue: DispatchQueue
    private let onSample: ((Double) -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?

    private let lock = NSLock()
    private var stopped = false

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, label: String,
         onSample: ((Double) -> Void)? = nil) {
        self.output = output
        self.input = input
        self.queue = DispatchQueue(label: label)
        self.onSample = onSample
    }

    func run() async {
        await withCheckedContinuation { cont in
            queue.async {
                self.continuation = cont
                guard !self.isStopped else { return self.finish() }
                self.input.requestMediaDataWhenReady(on: self.queue) { self.drain() }
            }
        }
    }

    /// Ends the pump promptly, even if the writer is not currently asking for data.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        queue.async { self.finish() }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func drain() {
        while continuation != nil, !isStopped, input.isReadyForMoreMediaData {
            guard let buffer = output.copyNextSampleBuffer() else {
                input.markAsFinished()
                return finish()
            }
            // On failure the writer's status is .failed; the watchdog stops the other pump.
            guard input.append(buffer) else { return finish() }
            onSample?(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
        }
    }

    private func finish() {
        continuation?.resume()
        continuation = nil
    }
}
