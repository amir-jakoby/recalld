import Foundation
import RecalldCore
import RecalldReplay

public enum Fixtures {
    public static func load(_ name: String) throws -> [CaptureEvent] {
        let file: URL
        if name.contains("/") || name.hasSuffix(".json") {
            file = URL(filePath: name)
        } else {
            guard let bundled = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
            else { throw ArchiveError.missing }
            file = bundled
        }
        return try JSONDecoder().decode([CaptureEvent].self, from: Data(contentsOf: file))
    }

    public static func sample(
        _ text: String, at ms: Int64 = 1_700_000_000_000, app: String = "Terminal",
        source: TextSource = .axLite, window: Int = 1, still: String? = nil
    ) -> [CaptureEvent] {
        let display = Display(uuid: "test", width: 1280, height: 720, scale: 2)
        return [
            .frame(
                frame: Frame(
                    timeMS: ms, monotonicNS: 1, display: display,
                    bundle: "test." + app, app: app, window: window, still: still)),
            .observation(frame: 0, value: Observation(source, text)),
        ]
    }
}
