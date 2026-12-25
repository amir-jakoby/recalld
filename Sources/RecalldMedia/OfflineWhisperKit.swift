import Foundation
import WhisperKit

/// WhisperKit 1.2 falls through to remote resolution even if a *present*
/// tokenizer is malformed. Override that step entirely. The local-folder
/// overload parses files and propagates errors without a repository fallback.
final class OfflineWhisperKit: WhisperKit {
    override func loadTokenizerIfNeeded() async throws {
        guard tokenizer == nil else { return }
        guard let tokenizerFolder, tokenizerFolder.isFileURL,
            textDecoder.logitsSize == 51866, audioEncoder.embedSize == 1280
        else { throw ModelError.invalidTokenizer }
        tokenizer = try await LocalWhisperTokenizer.load(from: tokenizerFolder)
        textDecoder.isModelMultilingual = true
    }
}

/// The framework's WhisperTokenizerWrapper initializer is internal. Implement
/// the public protocol over Argmax's file-only tokenizer for EN and HE.
struct LocalWhisperTokenizer: WhisperTokenizer, Sendable {
    let base: TokenizerWrapper
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    static func load(from directory: URL) async throws -> Self {
        guard directory.isFileURL else { throw ModelError.invalidTokenizer }
        do {
            let base = try await AutoTokenizerWrapper.from(modelFolder: directory)
            func token(_ name: String) throws -> Int {
                let key = "<|\(name)|>"
                guard let id = base.convertTokenToId(key), base.convertIdToToken(id) == key else {
                    throw ModelError.invalidTokenizer
                }
                return id
            }
            let special = try SpecialTokens(
                endToken: token("endoftext"), englishToken: token("en"), noSpeechToken: token("nospeech"),
                noTimestampsToken: token("notimestamps"), specialTokenBegin: token("endoftext"),
                startOfPreviousToken: token("startofprev"), startOfTranscriptToken: token("startoftranscript"),
                timeTokenBegin: token("0.00"), transcribeToken: token("transcribe"), translateToken: token("translate"),
                whitespaceToken: 220)
            let languages = Set(Constants.languages.values.compactMap { try? token($0) })
            guard languages.contains(special.englishToken), try languages.contains(token("he")) else {
                throw ModelError.invalidTokenizer
            }
            return Self(base: base, specialTokens: special, allLanguageTokens: languages)
        } catch {
            throw ModelError.invalidTokenizer
        }
    }

    func encode(text: String) -> [Int] { base.encode(text: text) }
    func decode(tokens: [Int]) -> String { base.decode(tokens: tokens) }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        var words: [String] = []
        var tokens: [[Int]] = []
        var partial: [Int] = []
        for (index, id) in tokenIds.enumerated() {
            partial.append(id)
            let piece = decode(tokens: partial)
            // A single Hebrew scalar can span multiple byte-pair tokens.
            if piece.hasSuffix("\u{fffd}"), index + 1 < tokenIds.count,
                tokenIds[index + 1] < specialTokens.specialTokenBegin
            {
                continue
            }
            let punctuation =
                piece.unicodeScalars.count == 1
                && piece.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains)
            if words.isEmpty || id >= specialTokens.specialTokenBegin || piece.first?.isWhitespace == true
                || punctuation
            {
                words.append(piece)
                tokens.append(partial)
            } else {
                words[words.count - 1].append(piece)
                tokens[tokens.count - 1].append(contentsOf: partial)
            }
            partial.removeAll(keepingCapacity: true)
        }
        return (words, tokens)
    }
}
