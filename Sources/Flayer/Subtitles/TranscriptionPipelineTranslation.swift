import Foundation

/// The translation step of the one-click job on the real controller: starts the job on the written transcript, follows it to its
/// end and hands back what it wrote. The translated file is loaded by the controller's own path (`loadOutput`), not here.
enum TranscriptionPipelineTranslation {
    /// How often the job's counters are read for the step's progress.
    static let pollInterval: Duration = .milliseconds(250)

    @MainActor
    static func run(_ request: TranscriptionTranslationRequest, progress: @escaping @MainActor (Double) -> Void,
                    using controller: FlayerTranslationController, persistHistory: Bool = true,
                    recordStagedOutput: (@MainActor (URL) throws -> Void)? = nil,
                    stagedOutputLoader: FlayerTranslationController.OutputLoader? = nil) async throws -> TranscriptionTranslationOutput {
        try Task.checkCancellation()
        if let reason = TranscriptionPipelineLanguage.sameLanguageFailure(source: request.sourceLanguage, target: request.targetLanguage) {
            throw FlayerError(category: .unsupportedFormat, message: reason)
        }
        let id: UUID
        if let stagedOutputLoader {
            id = try controller.startTranscriptionTranslation(request, persistHistory: persistHistory, recordOutput: recordStagedOutput,
                                                              loadOutput: stagedOutputLoader)
        }
        else {
            id = try controller.startTranslation(source: request.source, sourceLanguage: request.sourceLanguage,
                                                 targetLanguage: request.targetLanguage, engine: request.engine, mode: request.mode)
        }
        func job() -> FlayerTranslationJob? { controller.model.translationJobs.first { $0.id == id } }
        return try await withTaskCancellationHandler {
            let poll = Task { @MainActor in
                while !Task.isCancelled {
                    if let job = job(), job.totalSegments > 0 { progress(Double(job.completedSegments) / Double(job.totalSegments)) }
                    try? await Task.sleep(for: pollInterval)
                }
            }
            await controller.waitForTranslation(id)
            poll.cancel()
            guard let job = job() else { throw CancellationError() }
            switch job.state {
            case .finished(let output):
                progress(1)
                return TranscriptionTranslationOutput(output: output, translatedLines: job.completedSegments, warnings: job.warnings)
            case .failed(let error): throw error
            case .cancelled, .preparing, .running: throw CancellationError()
            }
        } onCancel: {
            Task { @MainActor in controller.cancelTranslation(id) }
        }
    }
}
