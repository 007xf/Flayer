import Foundation
import Speech
import Testing
@testable import Flayer

@Suite struct AppleSpeechTranscriberTests {
    private let audioURL = URL(fileURLWithPath: "/nonexistent/FlayerSpeechTest.m4a")
    private let language = "ja-JP"

    @Test(arguments: ["auto", " AUTO\n", ""])
    func missingLanguageIsRejectedBeforeAppleRecognition(language: String) async throws {
        let transcriber = AppleSpeechTranscriber { _ in
            Issue.record("Apple recognition must not resolve a recognizer without a spoken language")
            return nil
        }
        do {
            _ = try await transcriber.transcribe(mediaURL: audioURL, language: language, progress: nil)
            Issue.record("Expected an explicit spoken language")
        } catch AITranscriberError.spokenLanguageRequired { }
        do {
            _ = try await transcriber.transcribe(audioURL: audioURL, language: language, progress: nil)
            Issue.record("Expected an explicit spoken language")
        } catch AITranscriberError.spokenLanguageRequired { }
        do {
            _ = try await transcriber.transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: nil) {
                Issue.record("The modern recognizer must not be invoked")
                return []
            }
            Issue.record("Expected an explicit spoken language")
        } catch AITranscriberError.spokenLanguageRequired { }
    }

    @Test(arguments: [false, true])
    func unsupportedRequestedLocaleNeverStartsRecognition(recognizerExists: Bool) async {
        var requestedLocales: [Locale] = []
        var started = false
        let transcriber = AppleSpeechTranscriber { locale in
            requestedLocales.append(locale)
            guard recognizerExists else { return nil }
            return AppleSpeechTranscriber.LegacyRecognizer(isAvailable: true, supportsOnDeviceRecognition: false) { _, handler in
                started = true
                handler(nil, CancellationError())
                return nil
            }
        }

        do {
            _ = try await transcriber.transcribeLegacy(audioURL: audioURL, language: language, progress: nil)
            Issue.record("Expected recognition to reject the requested locale")
        } catch AITranscriberError.unavailable {
            #expect(!recognizerExists)
        } catch AITranscriberError.onDeviceModelUnavailable {
            #expect(recognizerExists)
        } catch {
            Issue.record("Expected a locale or on-device model error, got \(error)")
        }
        #expect(requestedLocales == [Locale(identifier: language)])
        #expect(!started)
    }

    @available(macOS 26.0, *)
    @Test func modernSpeechRejectsTheRequestedLocaleWithoutFallingBackToEnglish() async {
        var requestedLocales: [Locale] = []
        let english = Locale(identifier: "en-US")
        do {
            _ = try await ModernSpeechTranscriber.resolveLocale(for: language) { locale in
                requestedLocales.append(locale)
                return locale == english ? english : nil
            }
            Issue.record("Expected the requested locale to be unavailable")
        } catch AITranscriberError.unavailable {
        } catch {
            Issue.record("Expected unavailable recognition, got \(error)")
        }
        #expect(requestedLocales == [Locale(identifier: language)])
    }

    @Test(arguments: [false, true])
    func modernFailureIsPreservedWhenLegacyCannotRecognizeOnDevice(recognizerExists: Bool) async {
        var requestedLocale: Locale?
        let transcriber = AppleSpeechTranscriber { locale in
            requestedLocale = locale
            guard recognizerExists else { return nil }
            return AppleSpeechTranscriber.LegacyRecognizer(isAvailable: true, supportsOnDeviceRecognition: false) { _, handler in
                handler(nil, CancellationError())
                return nil
            }
        }

        let modernError = URLError(.notConnectedToInternet)
        await #expect(throws: modernError) {
            try await transcriber.transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: nil) {
                throw modernError
            }
        }
        #expect(requestedLocale == Locale(identifier: language))
    }

    @available(macOS 26.0, *)
    @Test func unresolvedModernLocaleReportsMissingLegacyOnDeviceModel() async {
        let transcriber = AppleSpeechTranscriber { _ in
            AppleSpeechTranscriber.LegacyRecognizer(isAvailable: true, supportsOnDeviceRecognition: false) { _, handler in
                handler(nil, CancellationError())
                return nil
            }
        }

        do {
            _ = try await transcriber.transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: nil) {
                _ = try await ModernSpeechTranscriber.resolveLocale(for: language) { _ in nil }
                return []
            }
            Issue.record("Expected the legacy on-device model error")
        } catch AITranscriberError.onDeviceModelUnavailable {
        } catch {
            Issue.record("Expected the legacy on-device model error, got \(error)")
        }
    }

    @Test func supportedRequestedLocaleStartsOnlyAnOnDeviceRequest() async {
        var request: SFSpeechURLRecognitionRequest?
        let transcriber = AppleSpeechTranscriber { _ in
            AppleSpeechTranscriber.LegacyRecognizer(isAvailable: true, supportsOnDeviceRecognition: true) { received, handler in
                request = received
                handler(nil, CancellationError())
                return nil
            }
        }

        await #expect(throws: AITranscriberError.self) {
            try await transcriber.transcribeLegacy(audioURL: audioURL, language: language, progress: nil)
        }
        #expect(request?.requiresOnDeviceRecognition == true)
        #expect(request?.url == audioURL)
    }

    @Test(arguments: [false, true])
    func cancellationStopsLegacyRecognitionWithoutAResultCallback(cancelParentTask: Bool) async {
        let started = AsyncStream<Void>.makeStream()
        let stopped = AsyncStream<Void>.makeStream()
        let transcriber = AppleSpeechTranscriber { _ in
            AppleSpeechTranscriber.LegacyRecognizer(isAvailable: true, supportsOnDeviceRecognition: true) { _, _ in
                started.continuation.yield(())
                return { stopped.continuation.yield(()) }
            }
        }
        let operation = Task {
            try await transcriber.transcribeLegacy(audioURL: audioURL, language: language, progress: nil)
        }
        var starts = started.stream.makeAsyncIterator()
        _ = await starts.next()
        started.continuation.finish()

        if cancelParentTask { operation.cancel() } else { transcriber.cancel() }
        do {
            _ = try await operation.value
            Issue.record("Expected a cancelled speech operation")
        } catch AITranscriberError.cancelled {
        } catch {
            Issue.record("Expected cancellation, got \(error)")
        }
        stopped.continuation.finish()
        var stops = stopped.stream.makeAsyncIterator()
        #expect(await stops.next() != nil)
        #expect(await stops.next() == nil)
    }

    @Test func modernCancellationDoesNotStartLegacyRecognition() async {
        var triedLegacy = false
        let transcriber = AppleSpeechTranscriber { _ in
            triedLegacy = true
            return nil
        }

        do {
            _ = try await transcriber.transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: nil) {
                throw CancellationError()
            }
            Issue.record("Expected cancellation from the modern engine")
        } catch AITranscriberError.cancelled {
        } catch {
            Issue.record("Expected cancellation, got \(error)")
        }
        #expect(!triedLegacy)
    }
}
