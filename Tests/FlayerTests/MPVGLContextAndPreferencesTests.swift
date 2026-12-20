import CFlayerMPV
import Foundation
import OpenGL
import Testing
@testable import Flayer

@Suite("MPV GL context hygiene & CinemaPreferences compatibility")
struct MPVGLContextAndPreferencesTests {

    @Test func cinemaPreferencesDecodeLegacyJSONWithSafeDefaults() throws {
        // Legacy v1 preferences JSON written before CinemaPreferences existed.
        let legacyJSON = """
        {
          "version": 1,
          "resumePlayback": true,
          "persistHistory": true,
          "onlinePosterMatching": true,
          "defaultEngine": "auto"
        }
        """
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.cinema == CinemaPreferences())
        #expect(decoded.cinema.defaultDisplayMode == "shelves")
        #expect(decoded.cinema.showOfflineVolumeTitles == true)
        #expect(decoded.cinema.autoRefreshOnOpen == false)
        #expect(decoded.cinema.preferLocalSourceOverRemote == true)
        #expect(decoded.cinema.showSourceShelves == false)
        #expect(decoded.cinema.onlineEnrichment == true)
    }

    @Test func cinemaPreferencesSanitizeUnknownDisplayModeAndRoundTrip() throws {
        let corruptedJSON = """
        {
          "defaultDisplayMode": "unexpected-mode",
          "showOfflineVolumeTitles": false,
          "autoRefreshOnOpen": true,
          "preferLocalSourceOverRemote": false,
          "showSourceShelves": true,
          "onlineEnrichment": false
        }
        """
        let decoded = try JSONDecoder().decode(CinemaPreferences.self, from: Data(corruptedJSON.utf8))
        #expect(decoded.defaultDisplayMode == "shelves")
        #expect(decoded.showOfflineVolumeTitles == false)
        #expect(decoded.autoRefreshOnOpen == true)
        #expect(decoded.preferLocalSourceOverRemote == false)
        #expect(decoded.showSourceShelves == true)
        #expect(decoded.onlineEnrichment == false)

        let wall = CinemaPreferences(defaultDisplayMode: "posterWall", showOfflineVolumeTitles: false)
        let encoded = try JSONEncoder().encode(wall)
        let roundTripped = try JSONDecoder().decode(CinemaPreferences.self, from: encoded)
        #expect(roundTripped == wall)
    }

    @Test func cinemaPreferencesStayPortableWithoutSecretsOrPaths() throws {
        #expect(!FlayerPreferences.nonportableKeys.contains("cinema"))
        var prefs = FlayerPreferences()
        prefs.cinema.defaultDisplayMode = "posterWall"
        prefs.cinema.showSourceShelves = true
        let data = try JSONEncoder().encode(prefs)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cinema = try #require(object["cinema"] as? [String: Any])
        #expect(cinema["defaultDisplayMode"] as? String == "posterWall")
        #expect(cinema["showSourceShelves"] as? Bool == true)
    }

    @Test func glCallsPreserveLayerForeignAndNilContexts() throws {
        let original = CGLGetCurrentContext()
        defer { CGLSetCurrentContext(original) }
        var opened: OpaquePointer?
        for path in MPVBackend.defaultLibraryCandidates {
            var message = [CChar](repeating: 0, count: 256)
            opened = path.withCString { flayer_mpv_open($0, &message, message.count) }
            if opened != nil { break }
        }
        let handle = try #require(opened)
        defer {
            // Closing is the exception: the retired context must not stay current.
            if let context = flayer_mpv_gl_context(handle) {
                CGLSetCurrentContext(CGLContextObj(OpaquePointer(context)))
                flayer_mpv_close(handle)
                #expect(CGLGetCurrentContext() == nil)
            } else {
                flayer_mpv_close(handle)
            }
        }
        for (key, value) in [("config", "no"), ("load-scripts", "no"), ("vo", "libmpv"), ("ao", "null"), ("audio", "no")] {
            try #require(flayer_mpv_option(handle, key, value) >= 0)
        }
        try #require(flayer_mpv_initialize_gl(handle) >= 0)
        #expect(CGLGetCurrentContext() == original)
        let renderer = MPVRenderer(pointer: handle, mode: .openGL)
        let own = try #require(renderer.context)
        let format = try #require(renderer.pixelFormat)
        var other: CGLContextObj?
        CGLCreateContext(format, nil, &other)
        let foreign = try #require(other)
        defer {
            CGLSetCurrentContext(original)
            CGLReleaseContext(foreign)
        }
        try #require(foreign != own)
        for expected in [own, foreign, nil] {
            // Each operation starts with the exact same precondition, even after a failure.
            func check(_ operation: String, _ body: () throws -> Void) throws {
                CGLSetCurrentContext(expected)
                try #require(CGLGetCurrentContext() == expected)
                defer { #expect(CGLGetCurrentContext() == expected, "CGL context changed by \(operation)") }
                try body()
            }
            try check("needsFrame") { _ = renderer.needsFrame() }
            try check("render") {
                let before = renderer.frameRevision()
                let displayed = renderer.render(fbo: 0, width: 32, height: 24, force: true)
                #expect(!displayed, "A windowless default framebuffer has no drawable")
                #expect(renderer.metrics().renderedFrames == before)
            }
            try check("skip") { renderer.skip() }
            try check("reportSwap") { renderer.reportSwap() }
            try check("readFrame") { _ = try renderer.readFrame(width: 32, height: 24) }
            try check("renderOffscreen") { try renderer.renderOffscreen(width: 32, height: 24) }
            try check("prepareShadeTarget") { try renderer.prepareShadeTarget(width: 32, height: 24) }
            try check("renderToShadeTarget") { try renderer.renderToShadeTarget() }
            try check("readShadeTarget") { _ = try renderer.readShadeTarget(width: 32, height: 24) }
            try check("releaseShadeTarget") { renderer.releaseShadeTarget() }
            try check("shade without a target") { #expect(throws: (any Error).self) { try renderer.renderToShadeTarget() } }
        }
    }

    @Test func mpvGLBeginEndRestoresPreviousThreadContextAndGuardsNullMetrics() throws {
        var handle: OpaquePointer?
        for candidate in MPVBackend.defaultLibraryCandidates {
            var errorBuffer = [CChar](repeating: 0, count: 256)
            if let opened = candidate.withCString({ flayer_mpv_open($0, &errorBuffer, errorBuffer.count) }) {
                handle = opened
                break
            }
        }
        guard let handle else { return }
        defer { flayer_mpv_close(handle) }

        #expect(flayer_mpv_option(handle, "vo", "libmpv") >= 0)
        #expect(flayer_mpv_option(handle, "ao", "null") >= 0)
        #expect(flayer_mpv_option(handle, "audio", "no") >= 0)

        let previousBeforeInit = CGLGetCurrentContext()
        let initResult = flayer_mpv_initialize_gl(handle)
        #expect(initResult >= 0)
        #expect(CGLGetCurrentContext() == previousBeforeInit, "initialize_gl must restore previous thread CGLContext")

        // Repeated GL operations must leave the calling thread's CGLContext cleanly restored (never dangling to mpv's context).
        _ = flayer_mpv_gl_needs_frame(handle)
        #expect(CGLGetCurrentContext() == previousBeforeInit)
        _ = flayer_mpv_gl_skip(handle)
        #expect(CGLGetCurrentContext() == previousBeforeInit)
        flayer_mpv_gl_report_swap(handle)
        #expect(CGLGetCurrentContext() == previousBeforeInit)

        // Metrics API must tolerate optional nil output pointers safely.
        var rendered: Int64 = -1
        flayer_mpv_render_metrics(handle, &rendered, nil, nil, nil)
        #expect(rendered >= 0)
        #expect(flayer_mpv_render_error(handle) >= 0)
    }
}
