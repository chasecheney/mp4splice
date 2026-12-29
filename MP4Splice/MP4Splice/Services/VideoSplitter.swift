import Foundation
import AVFoundation

/// A single output segment, defined by a half-open time range [start, end).
struct SplitSegment: Identifiable, Hashable {
    let id = UUID()
    var start: Double   // seconds
    var end: Double     // seconds

    var durationSeconds: Double { max(0, end - start) }
}

/// Splits a single media file into multiple MP4 segments using AVFoundation.
enum VideoSplitter {

    /// Builds equal-length segments covering the whole asset.
    static func equalSegments(totalSeconds: Double, count: Int) -> [SplitSegment] {
        guard count > 0, totalSeconds > 0 else { return [] }
        let step = totalSeconds / Double(count)
        return (0..<count).map { i in
            SplitSegment(start: Double(i) * step,
                         end: (i == count - 1) ? totalSeconds : Double(i + 1) * step)
        }
    }

    /// Builds segments from an ordered list of split points (in seconds).
    static func segments(fromSplitPoints points: [Double], totalSeconds: Double) -> [SplitSegment] {
        let bounds = ([0] + points.sorted() + [totalSeconds])
            .filter { $0 >= 0 && $0 <= totalSeconds }
        var result: [SplitSegment] = []
        for i in 0..<(bounds.count - 1) where bounds[i + 1] > bounds[i] {
            result.append(SplitSegment(start: bounds[i], end: bounds[i + 1]))
        }
        return result
    }

    /// Exports each segment to outputDir as "<baseName>-NN.mp4". Returns written file URLs.
    static func split(url: URL,
                      segments: [SplitSegment],
                      outputDir: URL,
                      baseName: String,
                      reencode: Bool = false,
                      settings: EncodeSettings = EncodeSettings(),
                      progress: @escaping @MainActor (Double) -> Void) async throws -> [URL] {
        guard !segments.isEmpty else { throw VideoError.noInputs }

        let asset = AVURLAsset(url: url)
        let timescale: CMTimeScale = 600
        let outputs = segments.indices.map { index in
            outputDir.appendingPathComponent(String(format: "%@-%02d.mp4", baseName, index + 1))
        }

        // Names were chosen not to collide, so never replace a file that appeared since.
        try await StagedOutput.write(to: outputs, replacingExisting: false) { staged in
            for (index, segment) in segments.enumerated() {
                let outURL = staged[index]
                let range = CMTimeRange(
                    start: CMTime(seconds: segment.start, preferredTimescale: timescale),
                    end: CMTime(seconds: segment.end, preferredTimescale: timescale))

                // Spread per-segment progress across the overall bar.
                let report: @MainActor (Double) -> Void = { p in
                    progress((Double(index) + p) / Double(segments.count))
                }

                if reencode {
                    // Explicit codec/bitrate control via AVAssetWriter (hardware-accelerated).
                    try await ReencodeEngine.encode(
                        asset: asset, timeRange: range, to: outURL,
                        settings: settings, progress: report)
                } else {
                    // Lossless passthrough remux.
                    guard let session = AVAssetExportSession(
                        asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                        throw VideoError.exportSessionUnavailable
                    }
                    session.outputURL = outURL
                    session.outputFileType = .mp4
                    session.shouldOptimizeForNetworkUse = true
                    session.timeRange = range
                    try await ExportHelper.run(session, progress: report)
                }
            }
        }

        await progress(1.0)
        return outputs
    }
}
