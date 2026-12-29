import Foundation
import AVFoundation

/// Wraps a non-Sendable value so it can be referenced from `@Sendable` closures
/// (cancellation handlers). Used only where access is otherwise serialized.
struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

enum ExportHelper {
    /// Runs an export session to completion while reporting progress on the main actor.
    /// Responds to task cancellation by cancelling the export.
    static func run(_ session: AVAssetExportSession,
                    progress: @escaping @MainActor (Double) -> Void) async throws {
        let box = UncheckedSendableBox(session)

        let pollTask = Task {
            while !Task.isCancelled {
                await progress(Double(box.value.progress))
                let status = box.value.status
                if status == .completed || status == .failed || status == .cancelled {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000) // 0.1s
            }
        }

        let gate = ExportGate(session)
        let started = await withTaskCancellationHandler {
            await gate.export()
        } onCancel: {
            gate.cancel()
        }

        pollTask.cancel()
        guard started else { throw VideoError.cancelled }

        switch session.status {
        case .completed:
            await progress(1.0)
        case .cancelled:
            throw VideoError.cancelled
        case .failed:
            throw VideoError.exportFailed(session.error?.localizedDescription ?? "unknown error")
        default:
            throw VideoError.exportFailed("unexpected status \(session.status.rawValue)")
        }
    }
}

/// Serializes starting and cancelling an export. AVFoundation raises an uncatchable exception
/// (crashing the app) if an export is started after `cancelExport()` was already called.
private final class ExportGate: @unchecked Sendable {
    private let session: AVAssetExportSession
    private let lock = NSLock()
    private var started = false
    private var cancelled = false

    init(_ session: AVAssetExportSession) { self.session = session }

    /// Returns false, without exporting, if cancellation came first.
    func export() async -> Bool {
        await withCheckedContinuation { cont in
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return cont.resume(returning: false) }
            started = true
            session.exportAsynchronously { cont.resume(returning: true) }
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if started { session.cancelExport() }
    }
}

/// Writes outputs to a temporary folder and moves them into place only when the whole
/// operation succeeds. A failed or cancelled job therefore never leaves partial files behind
/// and never touches a file that already existed at the destination (which may even be one
/// of the job's own inputs).
enum StagedOutput {
    static func write(to finalURLs: [URL],
                      replacingExisting: Bool,
                      body: ([URL]) async throws -> Void) async throws {
        guard let first = finalURLs.first else { throw VideoError.noInputs }
        let fm = FileManager.default

        // Prefer a folder on the destination's volume so the final move is instant.
        let staging: URL
        if let sameVolume = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: first, create: true) {
            staging = sameVolume
        } else {
            staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: staging) }

        let stagedURLs = finalURLs.map { staging.appendingPathComponent($0.lastPathComponent) }
        try await body(stagedURLs)
        try Task.checkCancellation()

        var moved: [URL] = []
        do {
            for (staged, final) in zip(stagedURLs, finalURLs) {
                if replacingExisting, fm.fileExists(atPath: final.path) {
                    _ = try fm.replaceItemAt(final, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: final)
                    moved.append(final)
                }
            }
        } catch {
            for url in moved { try? fm.removeItem(at: url) }
            throw error
        }
    }
}
