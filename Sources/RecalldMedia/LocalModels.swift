import Foundation
import RecalldCore

public enum ModelError: Error, Equatable, Sendable {
    case notProvisioned(String)
    case invalidTokenizer
    case invalidAudio
    case inferenceFailed
}

/// Mirrors scripts/fetch-models.sh. No path here is a repository identifier.
public struct LocalModels: Sendable {
    public let root: URL
    // Only app-managed packs get a persistent cache. A caller supplying
    // its own model directory never needs to grant write access.
    let liveCTCCache: URL?
    public var rivok: URL { root.appending(path: "rivok-paddleocr-hebrew") }
    public var whisper: URL { root.appending(path: "whisper") }
    public var english: URL { whisper.appending(path: "openai_whisper-large-v3-v20240930") }
    public var hebrew: URL { whisper.appending(path: "ivrit-ai-whisper-large-v3-turbo-coreml") }
    public var tokenizer: URL { whisper.appending(path: "tokenizer-openai-whisper-large-v3") }
    public var speakerDiarization: URL { root.appending(path: "speakerkit-coreml") }

    public init(paths: RecalldPaths) {
        root = paths.home.appending(path: "models")
        liveCTCCache = root.appending(path: "rivok-paddleocr-hebrew/server-svtrv2")
            .appending(path: LiveCTCGraph.cacheName)
    }

    public init(root: URL) {
        self.root = root
        liveCTCCache = nil
    }

    private func present(_ directory: URL, _ names: [String]) -> Bool {
        guard directory.isFileURL else { return false }
        return names.allSatisfy { name in
            let file = directory.appending(path: name)
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true, (values.fileSize ?? 0) > 0
            else { return false }
            return FileManager.default.isReadableFile(atPath: file.path)
        }
    }

    private static let rivokFiles = [
        "charset_v2f.txt", "word-det/det.onnx", "server-svtrv2/ctc.int8.onnx",
        "server-svtrv2/nrtr-encoder.onnx", "server-svtrv2/nrtr-decstep.onnx",
    ]

    public var rivokReady: Bool { present(rivok, Self.rivokFiles) }

    /// Used only at model load and on a proven exact return to a live bilingual frame.
    var rivokRevisions: [LiveCTCModels.Revision]? {
        let revisions = Self.rivokFiles.compactMap { LiveCTCModels.Revision(path: rivok.appending(path: $0).path) }
        return revisions.count == Self.rivokFiles.count ? revisions : nil
    }

    private func weights(_ directory: URL) -> Bool {
        present(
            directory,
            ["AudioEncoder", "TextDecoder", "MelSpectrogram"].flatMap {
                ["\($0).mlmodelc/coremldata.bin", "\($0).mlmodelc/weights/weight.bin"]
            })
    }

    public var englishReady: Bool { weights(english) }
    public var hebrewReady: Bool { weights(hebrew) && present(hebrew, ["tokenizer.json", "tokenizer_config.json"]) }
    public var tokenizerReady: Bool { present(tokenizer, ["tokenizer.json", "tokenizer_config.json"]) }
    public var speakerDiarizationReady: Bool {
        present(
            speakerDiarization,
            [
                "speaker_segmenter/pyannote-v3/W8A16/SpeakerSegmenter.mlmodelc/weights/weight.bin",
                "speaker_embedder/pyannote-v3/W8A16/SpeakerEmbedder.mlmodelc/weights/weight.bin",
                "speaker_embedder/pyannote-v3/W8A16/SpeakerEmbedderPreprocessor.mlmodelc/weights/weight.bin",
                "speaker_clusterer/pyannote-v4/W32A32/PldaProjector.mlmodelc/weights/weight.bin",
            ])
    }

    public struct Folder: Sendable, Equatable, Identifiable {
        public let name: String
        public let ready: Bool
        public var id: String { name }
    }

    /// The five folders scripts/fetch-models.sh provisions.
    public var folders: [Folder] {
        [
            (rivok, rivokReady), (hebrew, hebrewReady), (english, englishReady), (tokenizer, tokenizerReady),
            (speakerDiarization, speakerDiarizationReady),
        ]
        .map { Folder(name: $0.lastPathComponent, ready: $1) }
    }

    func requireWhisper() throws {
        guard tokenizerReady else { throw ModelError.notProvisioned(tokenizer.lastPathComponent) }
        guard englishReady else { throw ModelError.notProvisioned(english.lastPathComponent) }
        guard hebrewReady else { throw ModelError.notProvisioned(hebrew.lastPathComponent) }
    }
}
