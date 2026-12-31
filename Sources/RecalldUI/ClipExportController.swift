import AppKit

@MainActor
final class ClipExportController {
    private(set) var task: Task<Void, Never>?
    private(set) var presenting = false
    var choose: @MainActor (ClipExportReview, NSWindow) async -> ClipExport? = { review, panel in
        await review.choose(in: panel)
    }

    func start(archive: ClipArchive, model: HUDViewModel, panel: NSWindow) {
        guard task == nil, panel.attachedSheet == nil, case .custom = model.timeRange,
            let selection = model.timeRangeBounds
        else { return }
        guard let range = try? ClipArchive.interval(selection, now: model.now()) else {
            return model.showToast("Choose a range in the past.")
        }
        model.stopScreenPlayback()
        model.playback?.pause()
        let preferred = model.meeting?.id
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.presenting = false
                self.task = nil
            }
            do {
                let choices = try await archive.choices(in: range, preferredMeeting: preferred)
                guard !Task.isCancelled, model.timeRangeBounds == selection else { return }
                let review = ClipExportReview(choices: choices, selection: range, archiveHome: archive.store.paths.home)
                self.presenting = true
                guard let request = await self.choose(review, panel),
                    !Task.isCancelled, model.timeRangeBounds == selection, choices.contains(request.choice)
                else { return }

                let progress = ClipProgress()
                if panel.isVisible {
                    progress.show(in: panel) { [weak self] in self?.task?.cancel() }
                }
                defer { progress.finish(in: panel) }
                let result = try await request.save(from: archive) { value in
                    Task { @MainActor in progress.update(value) }
                }
                switch result {
                case .movie: model.showToast("MP4 saved", succeeded: true)
                case .movieAndTranscript: model.showToast("MP4 and transcript saved", succeeded: true)
                case .movieSavedTranscriptFailed: model.showToast("MP4 saved. Couldn’t save the transcript.")
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                model.showToast(
                    (error as? ClipArchive.Failure)?.errorDescription
                        ?? "Couldn’t save the clip. Check the recording and destination.")
            }
        }
    }

    func cancel(in panel: NSWindow) {
        guard task != nil else { return }
        task?.cancel()
        guard presenting, let sheet = panel.attachedSheet else { return }
        if let save = sheet as? NSSavePanel {
            save.cancel(nil)
        } else {
            panel.endSheet(sheet, returnCode: .cancel)
        }
    }
}

@MainActor
private final class ClipProgress {
    private let alert = NSAlert()
    private let bar = NSProgressIndicator(frame: CGRect(x: 0, y: 0, width: 320, height: 18))
    private var finished = false

    func show(in panel: NSWindow, cancel: @escaping @MainActor () -> Void) {
        alert.messageText = "Exporting clip…"
        alert.informativeText = "You can cancel without changing the recording."
        bar.minValue = 0
        bar.maxValue = 1
        bar.isIndeterminate = false
        bar.setAccessibilityLabel("Export progress")
        alert.accessoryView = bar
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: panel) { [weak self] _ in
            if self?.finished == false { cancel() }
        }
    }

    func update(_ value: Double) {
        guard !finished, value.isFinite else { return }
        bar.doubleValue = min(1, max(bar.doubleValue, value))
    }

    func finish(in panel: NSWindow) {
        finished = true
        if panel.attachedSheet === alert.window {
            panel.endSheet(alert.window, returnCode: .OK)
        }
    }
}
