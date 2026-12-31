import Darwin
import Foundation
import RecalldMedia

/// Render privately beside the chosen file, then publish only complete files.
/// A pre-existing movie or transcript, even one created during encoding, always wins.
struct ClipExport: Sendable {
    let choice: ClipChoice
    let sound, transcript: Bool
    let destination: URL

    var sidecar: URL { destination.deletingPathExtension().appendingPathExtension("txt") }

    enum Result: Equatable, Sendable {
        case movie, movieAndTranscript, movieSavedTranscriptFailed
    }

    typealias Progress = @Sendable (Double) -> Void
    typealias Renderer =
        @Sendable (
            [ClipMovie.Frame], [ClipMovie.Audio], Range<Int64>, URL, @escaping Progress
        ) async throws -> Void

    func destinations(outside archiveHome: URL) throws -> (parent: URL, movie: URL, text: URL) {
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let home = archiveHome.standardizedFileURL.resolvingSymlinksInPath()
        let directory = parent.path.lowercased(), root = home.path.lowercased()
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4",
            directory != root, !directory.hasPrefix(root + "/")
        else { throw ClipArchive.Failure.unsafeDestination }
        let fileManager = FileManager.default
        let movie = parent.appending(path: destination.lastPathComponent)
        let text = parent.appending(path: sidecar.lastPathComponent)
        guard !fileManager.fileExists(atPath: movie.path), !transcript || !fileManager.fileExists(atPath: text.path)
        else { throw ClipArchive.Failure.nameInUse }
        return (parent, movie, text)
    }

    @concurrent
    func save(
        from archive: ClipArchive, progress: @escaping Progress,
        render: Renderer = { frames, audio, range, file, report in
            try await ClipMovie.write(frames: frames, audio: audio, range: range, to: file, progress: report)
        },
        publish: @Sendable (URL, URL) throws -> Void = ClipExport.publish
    ) async throws -> Result {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let (parent, movie, text) = try destinations(outside: archive.store.paths.home)
        let input = try await archive.input(for: choice, sound: sound, transcript: transcript)
        var files: [String: URL] = [:]
        let frames = try input.frames.map { frame -> ClipMovie.Frame in
            try Task.checkCancellation()
            let url: URL
            if let cached = files[frame.path] {
                url = cached
            } else {
                url = try archive.store.paths.mediaFile(frame.path)
                files[frame.path] = url
            }
            return ClipMovie.Frame(
                file: url, index: frame.index, ptsNS: frame.pts, timeMS: frame.time, isMeetingWindow: choice.window)
        }
        let audio = try input.audio.map { track in
            ClipMovie.Audio(
                file: try archive.store.paths.mediaFile(track.path, audio: true),
                channel: track.channel, startMS: track.start, endMS: track.end)
        }
        let scratch = parent.appending(path: ".recalld-clip-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: scratch) }
        // Some removable drives and network shares cannot publish without overwriting.
        // Exercise the exact move on an empty file before rendering any private content.
        let probe = scratch.appending(path: "probe")
        try Data().write(to: probe, options: .withoutOverwriting)
        try publish(probe, scratch.appending(path: "checked"))
        try Task.checkCancellation()
        let temporaryMovie = scratch.appending(path: "clip.mp4")
        let temporaryText = scratch.appending(path: "clip.txt")
        try await render(frames, audio, choice.range, temporaryMovie, progress)
        try Task.checkCancellation()
        guard let size = try fileManager.attributesOfItem(atPath: temporaryMovie.path)[.size] as? NSNumber,
            size.int64Value > 0
        else { throw ClipArchive.Failure.unavailable }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryMovie.path)
        if let data = input.transcript {
            try data.write(to: temporaryText, options: .withoutOverwriting)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryText.path)
        }

        // A screen removal, retention pass or transcript revision can land during encoding.
        guard try await archive.input(for: choice, sound: sound, transcript: transcript) == input else {
            throw ClipArchive.Failure.changed
        }
        try Task.checkCancellation()
        if transcript && fileManager.fileExists(atPath: text.path) { throw ClipArchive.Failure.nameInUse }
        try publish(temporaryMovie, movie)
        guard transcript else { return .movie }
        do {
            try publish(temporaryText, text)
            return .movieAndTranscript
        } catch {
            // A second file cannot be renamed atomically with the first. Never
            // remove a visible movie which another process may already have replaced.
            return .movieSavedTranscriptFailed
        }
    }

    private static func publish(_ file: URL, at destination: URL) throws {
        guard renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ClipArchive.Failure.nameInUse }
            if errno == ENOTSUP { throw ClipArchive.Failure.unsupportedVolume }
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
