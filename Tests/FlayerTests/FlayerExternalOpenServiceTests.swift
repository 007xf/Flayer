import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("External open confirmation", .serialized)
struct FlayerExternalOpenServiceTests {
    typealias Decision = FlayerExternalOpenService.Decision
    typealias PendingRequest = FlayerExternalOpenService.PendingRequest

    @Test(arguments: [Decision.openOnce, .openAndRememberSource, .cancel])
    func appliesEachDecisionToTheCleanedRequest(_ decision: Decision) async throws {
        var asked: [PendingRequest] = []
        var opened: [URL] = []
        var remembered: [String] = []
        let service = FlayerExternalOpenService(rememberHost: { remembered.append($0) }) { request in
            guard case .url(let url) = request.source else { Issue.record("Expected a URL"); return }
            opened.append(url)
        }
        service.confirmer = { request in
            asked.append(request)
            #expect(opened.isEmpty)
            return decision
        }

        await service.open([link(to: "Watch https://MEDIA.example.com/movie.mp4!")])

        let pending = try #require(asked.first)
        #expect(asked.count == 1)
        #expect(pending.target.absoluteString == "https://media.example.com/movie.mp4")
        #expect(pending.scheme == "https")
        #expect(pending.host == "media.example.com")
        #expect(pending.sourceLabel == "media.example.com")
        #expect(pending.displayPath == nil)
        #expect(pending.rememberableHost == "media.example.com")
        #expect(opened == (decision == .cancel ? [] : [pending.target]))
        #expect(remembered == (decision == .openAndRememberSource ? ["media.example.com"] : []))
    }

    @Test func onlyExactRememberedHTTPHostsSkipTheQuestion() async {
        var remembered = ["media.example.com"]
        var asked: [PendingRequest] = []
        var opened: [URL] = []
        let service = FlayerExternalOpenService(
            rememberedHosts: { remembered },
            rememberHost: { remembered.append($0) }
        ) { request in
            guard case .url(let url) = request.source else { Issue.record("Expected a URL"); return }
            opened.append(url)
        }
        service.confirmer = { request in
            asked.append(request)
            return request.scheme == "rtsp" || request.scheme == "file" ? .openAndRememberSource : .cancel
        }
        let exactHTTPS = URL(string: "https://media.example.com/clip")!
        let exactHTTP = URL(string: "http://media.example.com/clip")!
        let subdomain = URL(string: "https://sub.media.example.com/clip")!
        let nonHTTP = URL(string: "rtsp://media.example.com/clip")!
        let file = URL(string: "file:///fixture/demo%20movie.mkv")!

        await service.open([
            link(to: "https://MEDIA.example.com/clip"), link(to: exactHTTP.absoluteString),
            link(to: subdomain.absoluteString), link(to: nonHTTP.absoluteString),
            link(to: file.absoluteString), link(to: file.absoluteString)
        ])

        #expect(asked.map(\.target) == [subdomain, nonHTTP, file, file])
        #expect(Array(asked.dropFirst()).allSatisfy { $0.rememberableHost == nil })
        #expect(asked.last?.sourceLabel == FL("本地文件"))
        #expect(asked.last?.displayPath == "/fixture/demo movie.mkv")
        #expect(opened == [exactHTTPS, exactHTTP, nonHTTP, file, file])
        #expect(remembered == ["media.example.com"])
    }

    @Test func missingConfirmerRefusesEvenRememberedHostsAndAllowsDirectOpens() async throws {
        var opened: [FlayerOpenRequest.Source] = []
        var errors: [FlayerError] = []
        let service = FlayerExternalOpenService(rememberedHosts: { ["media.example.com"] }) {
            opened.append($0.source)
        }
        service.onError = { errors.append($0) }
        let direct = URL(string: "https://media.example.com/direct")!
        let file = URL(fileURLWithPath: "/fixture/finder.mkv")

        await service.open([link(to: "https://new.example.com/one"), link(to: "https://media.example.com/two"), file, direct])

        #expect(opened.count == 2)
        if case .files(let files) = try #require(opened.first) { #expect(files == [file]) }
        else { Issue.record("The Finder file should use the normal file queue") }
        if case .url(let url) = try #require(opened.last) { #expect(url == direct) }
        else { Issue.record("The direct URL should use the normal URL path") }
        #expect(errors == Array(repeating: FlayerError(
            category: .permissionDenied, message: FL("当前无法确认打开外部链接，已拒绝打开。")
        ), count: 2))
    }

    @Test func servicesMenuAddressesUseTheGateAndHandlerErrorsStayRedacted() async {
        var errors: [FlayerError] = []
        var asked: [URL] = []
        var attempts: [URL] = []
        let service = FlayerExternalOpenService { request in
            guard case .url(let url) = request.source else { Issue.record("Expected a URL"); return }
            attempts.append(url)
            throw FlayerError(category: .network, message: "Downstream diagnostic", detail: "Downstream detail")
        }
        service.onError = { errors.append($0) }
        service.confirmer = { request in
            asked.append(request.target)
            return .openOnce
        }
        let direct = URL(string: "https://media.example.com/clip")!
        await service.enqueue([direct], fromServicesMenu: true).value
        #expect(asked == [direct])
        #expect(attempts == [direct])
        #expect(errors == [FlayerError(category: .network, message: FL("无法打开此链接"))])
    }

    @Test func queuesIncomingLinksInOrderWithoutApplyingTrustWhileTheQuestionIsOpen() async {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        var asked: [String] = []
        var opened: [String] = []
        var remembered = ["trusted.example.com"]
        let service = FlayerExternalOpenService(
            rememberedHosts: { remembered },
            rememberHost: { remembered.append($0) }
        ) { request in
            guard case .url(let url) = request.source else { return }
            opened.append(url.path)
        }
        service.confirmer = { request in
            asked.append(request.target.path)
            if request.target.path == "/first" {
                started.continuation.yield(())
                var releaseIterator = release.stream.makeAsyncIterator()
                _ = await releaseIterator.next()
                return .openAndRememberSource
            }
            return request.target.path == "/second" ? .cancel : .openOnce
        }
        let first = service.enqueue([link(to: "https://media.example.com/first")])
        Task {
            await first.value
            started.continuation.finish()
        }
        var starts = started.stream.makeAsyncIterator()
        guard await starts.next() != nil else {
            Issue.record("The first link should reach its confirmer")
            return
        }
        let second = service.enqueue([
            link(to: "https://media.example.com/second"),
            link(to: "https://trusted.example.com/third")
        ])
        let last = service.enqueue([link(to: "https://media.example.com/fourth")])
        #expect(asked == ["/first"])
        #expect(opened.isEmpty)
        release.continuation.yield(())
        await last.value
        await second.value
        await first.value

        #expect(asked == ["/first", "/second", "/third", "/fourth"])
        #expect(opened == ["/first", "/third", "/fourth"])
        #expect(remembered == ["trusted.example.com", "media.example.com"])
    }

    @Test func capsOutstandingLinksAcrossBatchesAndRecoversCapacity() async {
        var asked: [String] = []
        var errors: [FlayerError] = []
        let service = FlayerExternalOpenService { _ in Issue.record("Cancelled requests must not open") }
        service.onError = { errors.append($0) }
        service.confirmer = { request in
            asked.append(request.target.path)
            return .cancel
        }
        let targets = (1...20).map { link(to: "https://media.example.com/\($0)") }
        let first = service.enqueue(Array(targets.prefix(10)))
        let second = service.enqueue(Array(targets.dropFirst(10)))
        await second.value
        await first.value

        #expect(asked == (1...16).map { "/\($0)" })
        #expect(errors == [FlayerError(category: .permissionDenied,
                                      message: FL("待确认的外部链接过多，已拒绝打开多余的链接。"))])
        await service.open([targets[19]])
        #expect(asked.last == "/20")
        #expect(asked.count == 17)
        #expect(errors.count == 1)
    }

    @Test func playbackCancellationKeepsLaterConfirmationsInTheSameBatch() async {
        var asked: [String] = []
        var attempted: [String] = []
        let service = FlayerExternalOpenService { request in
            guard case .url(let url) = request.source else { Issue.record("Expected a URL"); return }
            attempted.append(url.path)
            if url.path == "/first" { throw CancellationError() }
        }
        service.confirmer = { request in
            asked.append(request.target.path)
            return .openOnce
        }

        await service.open([
            link(to: "https://media.example.com/first"),
            URL(string: "https://media.example.com/direct")!,
            link(to: "https://media.example.com/second")
        ])

        #expect(asked == ["/first", "/second"])
        #expect(attempted == ["/first", "/second"])
    }

    @Test func appWideDefaultConfirmerServesServicesWithoutTheirOwnAndRememberedHostsStillAsk() async {
        var asked: [String] = []
        var opened: [String] = []
        FlayerExternalOpenService.defaultConfirmer = { request in
            asked.append(request.target.path)
            return .openOnce
        }
        defer { FlayerExternalOpenService.defaultConfirmer = nil }
        let service = FlayerExternalOpenService(rememberedHosts: { ["media.example.com"] }) { request in
            if case .url(let url) = request.source { opened.append(url.path) }
        }
        await service.open([link(to: "https://media.example.com/remembered"), link(to: "https://other.example.com/new")])
        #expect(asked == ["/new"])
        #expect(opened == ["/remembered", "/new"])

        var own: [String] = []
        service.confirmer = { own.append($0.target.path); return .cancel }
        await service.open([link(to: "https://other.example.com/own")])
        #expect(own == ["/own"])
        #expect(asked == ["/new"])
        #expect(opened == ["/remembered", "/new"])
    }

    @Test func servicesMenuFileAddressAsksWithLocalFileLabelAndPath() async {
        var asked: [FlayerExternalOpenService.PendingRequest] = []
        var opened = 0
        let service = FlayerExternalOpenService { _ in opened += 1 }
        service.confirmer = { asked.append($0); return .cancel }
        let file = URL(fileURLWithPath: "/fixture/services movie.mkv")
        await service.enqueue([file], fromServicesMenu: true).value
        #expect(asked.count == 1)
        #expect(asked.first?.sourceLabel == FL("本地文件"))
        #expect(asked.first?.displayPath == "/fixture/services movie.mkv")
        #expect(asked.first?.rememberableHost == nil)
        #expect(opened == 0)
    }

    @Test func dialogLabelsResolveToTheirSourceStrings() {
        #expect(FlayerExternalOpenService.Labels.title == FL("是否打开此外部链接？"))
        #expect(FlayerExternalOpenService.Labels.openOnce == FL("打开一次"))
        #expect(FlayerExternalOpenService.Labels.openAndRemember == FL("打开并记住此来源"))
        #expect(FlayerExternalOpenService.Labels.rememberedSources == FL("已记住的链接来源"))
        #expect(FlayerExternalOpenService.Labels.clearRemembered == FL("清除已记住的来源"))
    }

    private func link(to address: String) -> URL {
        var components = URLComponents(string: "flayer://open")!
        components.queryItems = [URLQueryItem(name: "url", value: address)]
        return components.url!
    }
}
