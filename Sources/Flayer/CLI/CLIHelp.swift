import Foundation

/// Usage/help text for the classic-style command line. English is the canonical
/// translation.
public enum CLIHelp {
    public struct SwitchInfo: Identifiable, Sendable, Hashable {
        public var id: String { name }
        public var name: String
        public var value: String?
        public var description: String

        public init(name: String, value: String? = nil, description: String) {
            self.name = name
            self.value = value
            self.description = description
        }

        public var usage: String {
            if let value { return name + "=" + value }
            return name
        }
    }

    public static let switches: [SwitchInfo] = [
        SwitchInfo(name: "/filedlg", description: "Opens the open file dialog box."),
        SwitchInfo(name: "/urldlg", description: "Opens the open URL dialog box."),
        SwitchInfo(name: "/folderdlg", description: "Opens the open folder dialog box."),
        SwitchInfo(name: "/simple", description: "Opens the file navigator (simple open dialog)."),
        SwitchInfo(name: "/cap", description: "Runs screen capture."),
        SwitchInfo(name: "/cam", description: "Runs webcam / other capture devices."),
        SwitchInfo(name: "/atv", value: "[:ch]", description: "Runs the Analog TV device from the specified channel (unavailable on macOS without hardware)."),
        SwitchInfo(name: "/dtv", value: "[:ch[-idx]]", description: "Runs the Digital TV device from the specified channel (unavailable on macOS without hardware)."),
        SwitchInfo(name: "/dvd", description: "Runs the DVD device (system DVD playback is unavailable on current macOS)."),
        SwitchInfo(name: "/cd", value: "[:drive]", description: "Runs the specified CD drive."),
        SwitchInfo(name: "/add", description: "Appends the specified content(s) into the playlist."),
        SwitchInfo(name: "/insert", description: "Inserts the specified content(s) just below the playing item (or at the end when nothing is playing)."),
        SwitchInfo(name: "/autoplay", description: "Plays the last played item."),
        SwitchInfo(name: "/same", description: "Loads and plays the specified contents as multiple streams."),
        SwitchInfo(name: "/sort", description: "Sorts the specified contents by name before adding them into the playlist."),
        SwitchInfo(name: "/randomize", description: "Sorts the specified contents randomly before adding them into the playlist."),
        SwitchInfo(name: "/new", description: "Plays the specified content(s) within a new instance of the program."),
        SwitchInfo(name: "/current", description: "Plays the specified content(s) within an existing instance of the program."),
        SwitchInfo(name: "/clipboard", description: "Appends content(s) from the clipboard into the playlist and starts playback immediately."),
        SwitchInfo(name: "/seek", value: "time", description: "Starts playback from the specified time point (hh:mm:ss.ms or seconds, e.g. /seek=1800)."),
        SwitchInfo(name: "/sub", value: "subfile", description: "Loads the specified subtitle(s) from the specified paths or URLs."),
        SwitchInfo(name: "/aud", value: "audiofile", description: "Loads the specified audio(s) from the specified paths or URLs."),
        SwitchInfo(name: "/user_agent", value: "ua", description: "Sets the user agent header for HTTP(S) requests."),
        SwitchInfo(name: "/referer", value: "ref", description: "Sets the referer header for HTTP(S) requests."),
        SwitchInfo(name: "/headers", value: "headers", description: "Appends the specified header(s) to HTTP(S) requests."),
        SwitchInfo(name: "/title", value: "title", description: "Uses the specified title."),
        SwitchInfo(name: "/volume", value: "volume", description: "Uses the specified volume (0-100 or 0.0-1.0)."),
        SwitchInfo(name: "config", value: "name", description: "Activates the specified preset (profile)."),
        SwitchInfo(name: "/help", description: "Shows this command line help.")
    ]

    public static let examples: [String] = [
        "Flayer \"~/Movies/movie.mkv\"",
        "Flayer \"~/Movies/movie.mkv\" /add",
        "Flayer /autoplay",
        "Flayer /filedlg",
        "Flayer /seek=00:30:00 \"~/Movies/movie.mkv\"",
        "Flayer \"~/Movies/movie.mkv\" /sub=\"~/Movies/movie.en.srt\"",
        "Flayer \"https://example.com/stream.m3u8\" /user_agent=\"Mozilla/5.0\"",
        "Flayer config=\"HD Pack\""
    ]

    public static func helpText(language: String = "en") -> String {
        if language.lowercased().hasPrefix("ko") { return koreanText }
        var lines: [String] = [
            "Usage: Flayer [\"content\"] [/switch]",
            "",
            "\"content\"\t: You can specify a file, folder or URL as content.",
            "             - Multiple contents can be specified separated by spaces.",
            "             - Wildcards (*, ?) are allowed.",
            "             - A trailing backslash after a URL sets its title: \"http://...\\title\"",
            "             - \"-\" plays streaming media from stdin.",
            "",
            "[Options]"
        ]
        for info in switches {
            let padding = String(repeating: " ", count: max(1, 20 - info.usage.count))
            lines.append("  " + info.usage + padding + ": " + info.description)
        }
        lines.append("")
        lines.append("Examples:")
        for example in examples { lines.append("  " + example) }
        lines.append("")
        lines.append("macOS notes: /atv, /dtv, /dvd and /cd map to documented no-op launch flags")
        lines.append("because the corresponding Windows hardware APIs do not exist on macOS.")
        return lines.joined(separator: "\n")
    }

    private static let koreanText = """
    사용법 : Flayer [\"파일경로\"] [옵션]

    \"파일경로\" : 파일, 폴더 또는 URL 을 지정할 수 있습니다.
                   - 여러 개의 파일을 공백으로 구분하여 지정할 수 있습니다.
                   - 와일드카드(*, ?)를 사용할 수 있습니다.
                   - URL 뒤에 역슬래시(\\)로 제목을 지정할 수 있습니다. (\"http://...\\제목\")
                   - \"-\" 를 지정하면 표준 입력(pipe)으로 스트리밍 재생합니다.

    [옵션]
    /filedlg : 파일 열기 대화 상자
    /urldlg : 주소 열기 대화 상자
    /folderdlg : 폴더 열기 대화 상자
    /simple : 간편 열기 대화 상자
    /cap : 화면 캡쳐
    /cam : 캠이나 기타 장치
    /atv[:ch] : 아날로그 TV (macOS 하드웨어 미지원)
    /dtv[:ch[-순서]] : 디지탈 TV (macOS 하드웨어 미지원)
    /dvd : DVD 기본 장치 (macOS 미지원)
    /cd[:drive] : CD 열기
    /add : 재생 목록 마지막 위치에 추가
    /insert : 재생 목록 재생중인 파일 뒤에 추가
    /autoplay : 자동으로 재생
    /same : 항목을 모두 같이 재생
    /sort : 항목을 이름순 정렬
    /randomize : 항목을 랜덤 정렬
    /new : 새로운 플레이어로 실행
    /current : 현재 실행된 플레이어로 재생
    /clipboard : 클립보드의 항목으로 재생
    /seek=hh:mm:ss.ms : 지정된 시간으로 재생 시작
    /sub=[\"]자막 파일[\"] : 같이 열 자막 파일 지정
    /aud=[\"]오디오 파일[\"] : 같이 열 오디오 파일 지정
    /user_agent=[\"]문자열[\"] : http(s) 열기 시 사용할 user agent
    /referer=[\"]문자열[\"] : http(s) 열기 시 사용할 reference
    /headers=[\"]문자열[\"] : http(s) 열기 시 사용할 추가 정보
    /title=[\"]문자열[\"] : 지정된 제목 사용
    /volume=[\"]숫자[\"] : 지정된 볼륨 사용
    config=\"환경이름\" : 지정된 환경 선택
    """
}
