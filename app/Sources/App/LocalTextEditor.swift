import Contract
import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

public struct LocalEditOutcome: Equatable, Sendable {
    public var text: String
    public var changed: [TextChangeRange]

    public init(text: String, changed: [TextChangeRange]) {
        self.text = text
        self.changed = changed
    }
}

/// On-device typed-edit engine using Apple's FoundationModels framework on macOS 26+ when available,
/// with strict output validation and exact changed-word range diffing.
public final class LocalTextEditor: @unchecked Sendable {
    private static let instructions = """
    Rewrite <message> by applying <instruction>.
    If <instruction> is a correction like "X, not Y", replace Y with X inside <message>.
    Keep every unmentioned word of <message> unchanged.
    Output ONLY the rewritten full message with no tags, quotes, labels, or explanations.
    """

    public init() {}

    /// True if Apple's on-device FoundationModels is ready to use on this Mac right now.
    public var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    /// Applies an edit instruction to `draft` locally. Returns `nil` if unavailable or output fails validation.
    public func apply(draft: String, instruction: String) async -> LocalEditOutcome? {
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstr = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDraft.isEmpty, !trimmedInstr.isEmpty else { return nil }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = SystemLanguageModel.default.availability {
            do {
                let session = LanguageModelSession(instructions: Self.instructions)
                let prompt = "<message>\(trimmedDraft)</message>\n<instruction>\(trimmedInstr)</instruction>"
                let response = try await session.respond(to: prompt)
                let candidate = Self.cleanCandidate(response.content)
                guard Self.isAcceptable(candidate: candidate, original: trimmedDraft) else {
                    return nil
                }
                let ranges = Self.computeChangedRanges(old: trimmedDraft, new: candidate)
                return LocalEditOutcome(text: candidate, changed: ranges)
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    /// Strips accidental surrounding quotes or single-line prefixes if any, refusing multi-line chatter.
    public static func cleanCandidate(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasPrefix("“") && s.hasSuffix("”") && s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    /// Rejects empty, no-op, chatty, or runaway outputs (per `docs/BUILD-PLAN.md` §5).
    public static func isAcceptable(candidate: String, original: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != original.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        if trimmed.contains("\n\n") { return false }
        let lower = trimmed.lowercased()
        let chattyPrefixes = [
            "sure", "here is", "here's", "here’s", "certainly", "i can", "i cannot",
            "i can't", "i'm sorry", "as an ai", "revised:", "draft:", "updated:",
        ]
        for p in chattyPrefixes {
            if lower.hasPrefix(p) && !original.lowercased().hasPrefix(p) {
                return false
            }
        }
        let maxAllowed = max(original.count * 3 + 60, 240)
        if trimmed.count > maxAllowed {
            return false
        }
        return true
    }

    /// Computes character ranges in `new` that differ from `old` at word granularity,
    /// so the HUD highlights only the newly added or changed words.
    public static func computeChangedRanges(old: String, new: String) -> [TextChangeRange] {
        guard old != new, !new.isEmpty else { return [] }

        struct TokenSpan {
            let word: String
            let start: Int
            let end: Int
        }

        func tokenize(_ text: String) -> [TokenSpan] {
            var spans: [TokenSpan] = []
            let chars = Array(text)
            var i = 0
            while i < chars.count {
                while i < chars.count && chars[i].isWhitespace { i += 1 }
                let start = i
                while i < chars.count && !chars[i].isWhitespace { i += 1 }
                if i > start {
                    // Trim trailing sentence punctuation from highlight span so `?`/`.` stay clean
                    var end = i
                    while end > start && ".?!,;:\"'”’)".contains(chars[end - 1]) {
                        end -= 1
                    }
                    let effectiveEnd = end > start ? end : i
                    let word = String(chars[start..<effectiveEnd])
                    spans.append(TokenSpan(word: word, start: start, end: effectiveEnd))
                }
            }
            return spans
        }

        let oldTokens = tokenize(old)
        let newTokens = tokenize(new)
        let n = oldTokens.count
        let m = newTokens.count
        guard m > 0 else { return [] }

        // LCS DP over word tokens
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if oldTokens[i].word == newTokens[j].word {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var matchedNew = Array(repeating: false, count: m)
        var i = 0, j = 0
        while i < n && j < m {
            if oldTokens[i].word == newTokens[j].word {
                matchedNew[j] = true
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        var ranges: [TextChangeRange] = []
        var idx = 0
        while idx < m {
            if !matchedNew[idx] {
                let start = newTokens[idx].start
                var end = newTokens[idx].end
                while idx + 1 < m && !matchedNew[idx + 1] {
                    idx += 1
                    end = newTokens[idx].end
                }
                ranges.append(TextChangeRange(start: start, end: end))
            }
            idx += 1
        }
        return ranges
    }
}
