import AppKit
import UniformTypeIdentifiers

/// The privacy choice is made before the Save panel. It is deliberately reset
/// for each export, independent of the visual source last used for playback.
@MainActor
final class ClipExportReview: NSObject, NSOpenSavePanelDelegate {
    let alert = NSAlert()
    let source = NSPopUpButton(frame: .zero, pullsDown: false)
    let sound = NSButton(checkboxWithTitle: "Include meeting audio", target: nil, action: nil)
    let transcript = NSButton(checkboxWithTitle: "Save transcript beside the video (.txt)", target: nil, action: nil)
    let details = NSTextField(labelWithString: "")
    let coverage = NSTextField(labelWithString: "")
    let notice = NSTextField(wrappingLabelWithString: "")
    let choices: [ClipChoice]
    let selection: Range<Int64>
    private let archiveHome: URL
    private var lastChoice: ClipChoice?

    init(choices: [ClipChoice], selection: Range<Int64>, archiveHome: URL) {
        self.choices = choices
        self.selection = selection
        self.archiveHome = archiveHome
        super.init()
        alert.alertStyle = .informational
        alert.messageText = "Export selected clip"
        alert.informativeText = "Save an MP4 locally. The original stays in Recalld."
        alert.addButton(withTitle: "Choose Location…").keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let accessory = NSView(frame: CGRect(x: 0, y: 0, width: 410, height: 210))
        let label = NSTextField(labelWithString: "Video source")
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.frame = CGRect(x: 0, y: 193, width: 400, height: 17)
        source.frame = CGRect(x: -3, y: 157, width: 415, height: 32)
        source.autoenablesItems = false
        source.setAccessibilityLabel("Video source")
        for option in choices {
            let title = Self.title(for: option)
            // Add menu items directly. A pair of meetings may have the same title.
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = option.frameCount > 0
            source.menu?.addItem(item)
        }
        source.selectItem(at: 0)
        source.target = self
        source.action = #selector(changed)
        details.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        details.frame = CGRect(x: 0, y: 135, width: 410, height: 19)
        coverage.font = .systemFont(ofSize: 12)
        coverage.frame = CGRect(x: 0, y: 113, width: 410, height: 19)
        sound.frame = CGRect(x: -1, y: 83, width: 410, height: 22)
        transcript.frame = CGRect(x: -1, y: 57, width: 410, height: 22)
        transcript.toolTip =
            "Clip-relative timestamps and saved speaker labels. Cut sentences include only fully timed words."
        notice.font = .systemFont(ofSize: 12)
        notice.frame = CGRect(x: 0, y: 0, width: 410, height: 48)
        for view: NSView in [label, source, details, coverage, sound, transcript, notice] { accessory.addSubview(view) }
        alert.accessoryView = accessory
        changed()
    }

    private static func title(for option: ClipChoice) -> String {
        guard let call = option.meeting else { return "Desktop only · full selection · silent" }
        let view = option.window ? "Meeting window" : "Desktop"
        let time = TimeRangeFilter.formatISO(call.start)
        let title = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? "Call \(call.id)" : HUDTheme.isolate(title)
        return "\(view) · \(time) · \(name)"
    }

    var current: ClipChoice? {
        guard choices.indices.contains(source.indexOfSelectedItem) else { return nil }
        return choices[source.indexOfSelectedItem]
    }

    @objc func changed() {
        guard let option = current else {
            alert.buttons.first?.isEnabled = false
            return
        }
        let available = option.frameCount > 0
        alert.buttons.first?.isEnabled = available
        let duration = TimeRangeFilter.formatDuration(option.range.upperBound - option.range.lowerBound)
        let start = TimeRangeFilter.formatISO(option.range.lowerBound)
        let end = TimeRangeFilter.formatISO(option.range.upperBound - 1)
        let last = start.prefix(10) == end.prefix(10) ? String(end.dropFirst(11)) : end
        details.stringValue = "\(start) – \(last)  ·  \(duration)"
        details.toolTip = "\(start) – \(end)"
        let frames = option.frameCount == 1 ? "1 saved frame" : "\(option.frameCount) saved frames"
        let gaps = TimeRangeFilter.formatDuration(option.blackoutMS)
        let showGap = available && option.blackoutMS > 0
        coverage.stringValue = showGap ? "\(frames)  ·  \(gaps) without video will appear black" : frames
        coverage.textColor = showGap ? .labelColor : .secondaryLabelColor
        let audioAvailable = available && !option.channels.isEmpty
        sound.isEnabled = audioAvailable
        sound.title =
            option.channels.isEmpty
            ? "Silent video · no meeting audio"
            : "Include meeting audio (\(option.channels.map { $0 == "mic" ? "microphone" : "system" }.joined(separator: " + ")))"
        transcript.isEnabled = available && option.hasTranscript
        transcript.title =
            option.hasTranscript
            ? "Save transcript beside the video (.txt)"
            : "No complete transcript words in this range"
        sound.isHidden = option.meeting == nil
        transcript.isHidden = option.meeting == nil
        if lastChoice?.meeting?.id != option.meeting?.id || lastChoice?.frameCount == 0 {
            sound.state = audioAvailable ? .on : .off
            transcript.state = .off
        }
        if !sound.isEnabled { sound.state = .off }
        if !transcript.isEnabled { transcript.state = .off }
        lastChoice = option
        let scope =
            option.meeting?.ongoing == true
            ? "Meeting in progress. Only saved media is included. "
            : (option.range == selection ? "" : "Trimmed to this meeting. ")
        if !available {
            notice.textColor = .labelColor
            notice.stringValue =
                option.window
                ? "No saved meeting window in this range. Choose Desktop only if you want to include other apps and notifications."
                : "There are no saved desktop frames for this part of the meeting. Adjust the selection."
        } else if option.window {
            notice.textColor = .secondaryLabelColor
            notice.stringValue =
                scope
                + "Only the meeting window is included. Anything visible inside it, including shared screens and chat, will appear."
        } else {
            notice.textColor = .labelColor
            notice.stringValue =
                scope + "The desktop includes all visible apps and notifications, even when search filters are on."
        }
        // Keep a stable sheet height when switching between a call and the
        // silent full selection. Collapse both rows for a work-only clip.
        if choices.count == 1, option.meeting == nil, let view = alert.accessoryView, view.frame.height == 210 {
            for child in view.subviews where child !== notice { child.frame.origin.y -= 54 }
            view.setFrameSize(NSSize(width: 410, height: 156))
        }
    }

    func request(destination: URL) -> ClipExport? {
        guard let option = current, option.frameCount > 0 else { return nil }
        return ClipExport(
            choice: option, sound: sound.isEnabled && sound.state == .on,
            transcript: transcript.isEnabled && transcript.state == .on, destination: destination)
    }

    /// Keep the user in the panel to correct the filename, including when
    /// only the matching transcript exists. The writer checks again at commit.
    func panel(_ sender: Any, validate url: URL) throws {
        guard let export = request(destination: url) else { throw ClipArchive.Failure.unavailable }
        _ = try export.destinations(outside: archiveHome)
    }

    func choose(in panel: NSWindow) async -> ClipExport? {
        guard panel.isVisible, panel.attachedSheet == nil,
            await alert.beginSheetModal(for: panel) == .alertFirstButtonReturn,
            !Task.isCancelled, panel.isVisible, let option = current, option.frameCount > 0
        else { return nil }
        let save = NSSavePanel()
        save.delegate = self
        save.allowedContentTypes = [.mpeg4Movie]
        save.canCreateDirectories = true
        save.showsTagField = false
        save.prompt = "Export"
        save.message =
            transcript.state == .on
            ? "Choose a new name for the MP4 and matching .txt transcript."
            : "Choose a new name for the MP4."
        let stamp = TimeRangeFilter.formatISO(option.range.lowerBound).replacingOccurrences(of: ":", with: "-")
        let view = option.window ? "Meeting" : "Desktop"
        save.nameFieldStringValue = "Recalld \(view) \(stamp).mp4"
        guard await save.beginSheetModal(for: panel) == .OK, !Task.isCancelled,
            let destination = save.url
        else { return nil }
        return request(destination: destination)
    }
}
