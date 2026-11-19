import Foundation
import os

public enum Log {
    private static let subsystem = "app.flayer"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let playback = Logger(subsystem: subsystem, category: "playback")
    public static let media = Logger(subsystem: subsystem, category: "media")
    public static let subtitles = Logger(subsystem: subsystem, category: "subtitles")
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let settings = Logger(subsystem: subsystem, category: "settings")
    public static let library = Logger(subsystem: subsystem, category: "library")
    public static let extensions = Logger(subsystem: subsystem, category: "extensions")
    public static let network = Logger(subsystem: subsystem, category: "network")
}
