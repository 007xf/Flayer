import Foundation
import Network

/// How a loopback fixture ends a response whose body is shorter than its declared length.
///
/// URLSession (CFNetwork) does not reliably hand body bytes to its delegate when the end of the stream is
/// already waiting behind them in the socket: under load it reports the response head and then
/// `NSURLErrorNetworkConnectionLost` with no `didReceive data` at all, so a reader sees "headers, no body,
/// close" for a server that did send bytes (a plain URLSession task with no Flayer code did this in 4 to 9 per cent
/// of runs when 8 to 16 lanes of such servers ran in one process, and never when the end followed 20 ms later;
/// the task metrics still counted every body byte, so the bytes reached CFNetwork and were not handed on).
/// A test whose assertion depends on those bytes having been SEEN must therefore not let the end of the stream
/// arrive together with them. Fixtures that serve the full declared length, or that expect no data at all, do
/// not need this. Fixtures whose test can observe the reader (a raw client, a delivered-bytes callback) should
/// hold the connection until it has done so (see `ScriptedUpstream.holdResponsesOpen` and
/// `LoopbackHTTPServer.releaseTruncated`); this helper is for readers a test cannot observe.
enum ShortBodyStreamEnd {
    /// How long the stream stays open after the last body byte was handed to the socket. A settle of 20 ms
    /// already removed the loss in a 240-round stress run (16 lanes, 20 busy threads); 100 ms leaves five times
    /// that. It is a property of the fixture, not a pause the assertions wait for.
    static let settle: TimeInterval = 0.1

    /// Ends the stream of a connection whose short body was already written, after `settle`.
    static func end(_ connection: NWConnection, on queue: DispatchQueue,
                    settle: TimeInterval = ShortBodyStreamEnd.settle) {
        queue.asyncAfter(deadline: .now() + settle) {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in })
        }
    }
}
