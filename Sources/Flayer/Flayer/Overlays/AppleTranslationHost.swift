import SwiftUI
import Translation

/// Runs the system translation session for the translate sheet.
///
/// The session that `.translationTask` hands out is tied to the view that provides it, so this host sits in the overlay host
/// and stays mounted while the sheet opens and closes. The task body does not return until the job has ended, which keeps
/// the session valid for the whole job; closing the sheet does not end it.
struct AppleTranslationHost: ViewModifier {
    let session: FlayerSession
    @StateObject private var configuration = FlayerLocal<Any?>(nil)

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .onChange(of: session.ui.appleTranslation) { _, request in
                    configuration.value = request.map {
                        TranslationSession.Configuration(source: Locale.Language(identifier: $0.source),
                                                         target: Locale.Language(identifier: $0.target))
                    }
                }
                .translationTask(configuration.value as? TranslationSession.Configuration) { translationSession in
                    await run(translationSession)
                }
        } else {
            content
        }
    }

    @available(macOS 15.0, *)
    @MainActor private func run(_ translationSession: TranslationSession) async {
        guard let request = session.ui.appleTranslation else { return }
        let service = session.controller.translationService
        service.installAppleSession(translationSession, source: request.source, target: request.target)
        defer {
            service.removeAppleSession(source: request.source, target: request.target)
            if session.ui.appleTranslation == request { session.ui.appleTranslation = nil }
            configuration.value = nil
        }
        do {
            try await translationSession.prepareTranslation()
        } catch {
            session.ui.appleTranslationMessage = FL("无法准备 Apple 翻译：\(error.localizedDescription)")
            return
        }
        let id: UUID
        do {
            if let file = request.fileURL {
                id = try service.startTranslation(source: file, sourceLanguage: request.source, targetLanguage: request.target,
                                                  engine: .apple, mode: request.mode)
            } else if let raw = request.trackRaw {
                id = try service.startTranslation(track: FlayerTrackID(kind: .subtitle, raw: raw), sourceLanguage: request.source,
                                                  targetLanguage: request.target, engine: .apple, mode: request.mode)
            } else { return }
        } catch {
            session.ui.appleTranslationMessage = FlayerTranslationController.flayerError(error).message
            return
        }
        session.ui.showOSD(FL("开始翻译字幕，完成后会自动加载"), symbol: "character.bubble")
        // Keep this task, and with it the session, alive until the job ends; if the host goes away, cancel the job.
        await withTaskCancellationHandler {
            await service.waitForTranslation(id)
        } onCancel: {
            Task { @MainActor in service.cancelTranslation(id) }
        }
    }
}
