import Foundation

public enum TranscriptionQuality: String, CaseIterable, Codable, Sendable {
    case fast, balanced, precise

    static var title: String { FL("识别质量") }

    var label: String {
        switch self {
        case .fast: return FL("快速")
        case .balanced: return FL("均衡")
        case .precise: return FL("精确")
        }
    }

    var explanation: String {
        switch self {
        case .fast: return FL("优先速度，关闭疑似幻听过滤。")
        case .balanced: return FL("兼顾速度与准确度，减少非语音符号和疑似幻听。")
        case .precise: return FL("每段独立识别，减少前文引起的重复。")
        }
    }
}

enum TranscriptionPrompt {
    static let maximumCharacters = 200
    static var label: String { FL("初始提示词（可选）") }
    static var explanation: String { FL("可填写姓名或术语，最多 200 个字符。") }

    static func limited(_ text: String) -> String {
        let plain = text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return " "
            default: return String(scalar)
            }
        }.joined()
        return String(plain.prefix(maximumCharacters))
    }

    static func normalized(_ text: String) -> String {
        limited(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func digest(_ text: String) -> String? {
        let prompt = normalized(text)
        return prompt.isEmpty ? nil : transcriptDigest(Data(prompt.utf8))
    }
}

extension WhisperRunSummary {
    var vadText: String {
        if vadRan {
            if let speechSegments { return FL("语音检测已运行，共 \(speechSegments) 段语音") }
            return FL("语音检测已运行")
        }
        return vadRequested && !vadRetriedWithoutModel ? FL("已请求语音检测，运行未确认") : FL("语音检测未启用")
    }

    var coarseTimingText: String { FL("\(coarseTimingCues) 条字幕使用片段时间") }
    var removedCuesText: String { FL("已移除 \(removedCues) 条疑似幻听") }
}

extension TranscriptionProgressDetail {
    var receivedText: String? {
        guard bytesReceived > 0 || totalBytes != nil else { return nil }
        let received = Self.formattedBytes(bytesReceived)
        if let totalBytes { return FL("已读取 \(verbatim: received) / \(verbatim: Self.formattedBytes(totalBytes))") }
        return FL("已读取 \(verbatim: received)")
    }

    var speedText: String? {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0, bytesPerSecond < Double(Int64.max) else { return nil }
        return FL("\(verbatim: Self.formattedBytes(Int64(bytesPerSecond.rounded(.down))))/秒")
    }

    var remainingText: String? {
        guard let estimatedSecondsRemaining, estimatedSecondsRemaining.isFinite, estimatedSecondsRemaining >= 0 else { return nil }
        let formatted = Duration.seconds(estimatedSecondsRemaining.rounded(.up)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2).locale(FlayerL10n.locale)
        )
        let time = formatted.replacingOccurrences(of: #"(\d) "#, with: "$1\u{00A0}", options: .regularExpression)
        return FL("剩余约 \(verbatim: time)")
    }

    private static func formattedBytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file).locale(FlayerL10n.locale))
    }
}
