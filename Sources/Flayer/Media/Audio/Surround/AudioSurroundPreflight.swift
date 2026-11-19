import Foundation

/// A dry run of a surround graph before it is written to mpv. mpv accepts a runtime change of `af` without looking inside the graph: a graph that
/// cannot be built (a corrupt or unreadable data file, a layout the filter refuses) is silently not applied while a file plays, and then the persisted
/// `af` ends the audio of the next file that is opened (measured on libmpv: the open fails with "no audio or video data played"). So the graph is first
/// run on a fraction of a second of silent audio of the right layout by the ffmpeg helper, which is built from the same libavfilter: the same
/// graph text, the same data file, the same filters. Only a graph that ran is written; a run that could not be done at all (helper missing, timeout)
/// proves nothing against the graph and is not held against it.
public enum AudioSurroundPreflight {
    /// The channel layout of silent input for a channel count; nil for a count the surround does not serve.
    static func layoutName(channels: Int) -> String? {
        switch channels {
        case 6: return "5.1"
        case 8: return "7.1"
        default: return nil
        }
    }

    /// The ffmpeg arguments: 0.25 s of silence in, the graph as the audio filter, nothing out.
    public static func arguments(graph: String, channels: Int, sampleRate: Int) -> [String]? {
        guard let layout = layoutName(channels: channels), !graph.isEmpty else { return nil }
        return ["-hide_banner", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                "anullsrc=r=\(sampleRate > 0 ? sampleRate : 48000):cl=\(layout):d=0.25", "-af", graph, "-f", "null", "-"]
    }

    /// What a dry run proved. `couldNotRun` proves nothing about the graph: the helper is missing or could not be started, or the run
    /// timed out or was cancelled. Only `failed` means the graph itself was refused.
    public enum Outcome: Equatable, Sendable { case passed, failed, couldNotRun }

    /// Runs the graph once. A graph the surround does not serve (no layout name) never runs and counts as failed.
    public static func outcome(graph: String, channels: Int, sampleRate: Int) async -> Outcome {
        guard let arguments = arguments(graph: graph, channels: channels, sampleRate: sampleRate) else { return .failed }
        guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { return .couldNotRun }
        do {
            let result = try await BackendProcess.run(executable: ffmpeg, arguments: arguments, timeout: 30, outputLimit: 64 * 1024, discardStdout: true)
            return result.status == 0 ? .passed : .failed
        } catch BackendProcess.Failure.outputLimit {
            return .failed          // a graph that fills the error output has failed
        } catch {
            return .couldNotRun     // missing helper, spawn failure, timeout, cancellation
        }
    }

    /// Whether the graph ran to the end.
    public static func run(graph: String, channels: Int, sampleRate: Int) async -> Bool {
        await outcome(graph: graph, channels: channels, sampleRate: sampleRate) == .passed
    }
}
