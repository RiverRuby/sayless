import AppKit
import Combine
import Contract
import Look
import SwiftUI

/// Visual mode of the floating HUD.
public enum HUDMode: String, Equatable, Sendable {
    case idle
    case listening
    case talking
    case finishing
    case draft
    case editing
    case toast
}

/// A single styled run inside a rendered HUD paragraph.
public struct HUDTextRun: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case locked
        case guess
        case changed
    }

    public var text: String
    public var kind: Kind

    public init(text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }
}

/// One paragraph of styled runs (each locked sentence or live guess).
public struct HUDTextParagraph: Equatable, Sendable {
    public var runs: [HUDTextRun]

    public init(runs: [HUDTextRun]) {
        self.runs = runs
    }
}

/// Observable state and actions driving the native sayless HUD.
@MainActor
public final class HUDViewModel: ObservableObject {
    @Published public var placement: HudPlacement
    @Published public var mode: HUDMode
    @Published public var lockedSentences: [String]
    @Published public var liveGuess: String
    @Published public var changedRanges: [TextChangeRange]
    @Published public var highlightOpacity: Double
    @Published public var elapsedSeconds: Int
    /// Real-time reading activity driven by lip opening in `0.36...1.0`.
    @Published public var lipOpening: Double
    /// Whether the user is actively speaking (false during an inter-sentence pause).
    @Published public var isSpeaking: Bool
    /// 0...1 progress of the logo's bottom line while finishing/writing.
    @Published public var finishProgress: CGFloat
    @Published public var editText: String
    @Published public var editFailed: Bool
    @Published public var editFailedRevision: Int
    @Published public var toastMessage: String
    @Published public var toastIsBad: Bool
    @Published public var toastIsNeedsYou: Bool
    @Published public var dictationKey: DictationKey
    /// Optional override used by tests and snapshots; falls back to system Reduce Motion.
    @Published public var reduceMotionOverride: Bool?

    public var onInsert: (() -> Void)?
    public var onEdit: (() -> Void)?
    public var onCopy: (() -> Void)?
    public var onBack: (() -> Void)?
    public var onSubmitEdit: ((String) -> Void)?

    private var highlightTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    public init(
        placement: HudPlacement = .right,
        mode: HUDMode = .idle,
        lockedSentences: [String] = [],
        liveGuess: String = "",
        changedRanges: [TextChangeRange] = [],
        highlightOpacity: Double = 0,
        elapsedSeconds: Int = 0,
        lipOpening: Double = 1.0,
        isSpeaking: Bool = true,
        finishProgress: CGFloat = 0,
        editText: String = "",
        editFailed: Bool = false,
        toastMessage: String = "",
        toastIsBad: Bool = false,
        toastIsNeedsYou: Bool = false,
        dictationKey: DictationKey = .rightShift,
        reduceMotionOverride: Bool? = nil
    ) {
        self.placement = placement
        self.mode = mode
        self.lockedSentences = lockedSentences
        self.liveGuess = liveGuess
        self.changedRanges = changedRanges
        self.highlightOpacity = highlightOpacity
        self.elapsedSeconds = elapsedSeconds
        self.lipOpening = lipOpening
        self.isSpeaking = isSpeaking
        self.finishProgress = finishProgress
        self.editText = editText
        self.editFailed = editFailed
        self.editFailedRevision = 0
        self.toastMessage = toastMessage
        self.toastIsBad = toastIsBad
        self.toastIsNeedsYou = toastIsNeedsYou
        self.dictationKey = dictationKey
        self.reduceMotionOverride = reduceMotionOverride
    }

    deinit {
        highlightTask?.cancel()
        toastTask?.cancel()
    }

    // MARK: - Derived Properties

    public var effectiveReduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    public var resizeAnimationDuration: Double {
        effectiveReduceMotion ? 0 : Sayless.Time.hudResize
    }

    public var isVisible: Bool {
        mode != .idle
    }

    public var isRecording: Bool {
        mode == .listening || mode == .talking || mode == .finishing
    }

    public var isShowingCardOrBar: Bool {
        switch mode {
        case .draft, .editing:
            return true
        case .talking, .finishing:
            return !lockedSentences.isEmpty || !liveGuess.isEmpty
        case .idle, .listening, .toast:
            return false
        }
    }

    public var draftText: String {
        lockedSentences.joined(separator: " ")
    }

    public var formattedTimer: String {
        let clamped = max(0, elapsedSeconds)
        let mins = clamped / 60
        let secs = clamped % 60
        return "\(mins):\(String(format: "%02d", secs))"
    }

    /// Top-of-logo opacity according to `SPEC.md` and `AppLive.dc.html`.
    public var logoTopOpacity: Double {
        switch mode {
        case .listening, .talking:
            if effectiveReduceMotion {
                return 1.0
            }
            if !isSpeaking {
                return 0.3
            }
            return max(0.36, min(1.0, lipOpening))
        case .finishing:
            return 0.3
        case .idle, .draft, .editing, .toast:
            return 1.0
        }
    }

    /// Bottom-line fill fraction (`0...1`) of the logo.
    public var logoLineFill: CGFloat {
        switch mode {
        case .listening, .talking:
            return 0
        case .finishing:
            return max(0, min(1, finishProgress))
        case .idle, .draft, .editing, .toast:
            return 1.0
        }
    }

    public var logoAccessibilityLabel: String {
        switch mode {
        case .listening, .talking:
            return "Reading you"
        case .finishing:
            return "Finishing"
        case .editing:
            return "Editing the draft"
        case .draft:
            return "Draft ready"
        case .toast:
            return toastMessage
        case .idle:
            return "sayless"
        }
    }

    /// Computes structured paragraphs of runs for the current sentences, live guess, and active highlight ranges.
    public func buildParagraphs() -> [HUDTextParagraph] {
        var result: [HUDTextParagraph] = []
        let activeHighlights = (mode == .draft && highlightOpacity > 0.001) ? changedRanges : []

        if activeHighlights.isEmpty {
            for sentence in lockedSentences where !sentence.isEmpty {
                result.append(HUDTextParagraph(runs: [HUDTextRun(text: sentence, kind: .locked)]))
            }
        } else {
            var cursor = 0
            for (index, sentence) in lockedSentences.enumerated() {
                if index > 0 {
                    cursor += 1 // space between joined sentences
                }
                let len = sentence.count
                if len > 0 {
                    let runs = Self.splitSentence(sentence, globalOffset: cursor, changedRanges: activeHighlights)
                    result.append(HUDTextParagraph(runs: runs))
                }
                cursor += len
            }
        }

        if (mode == .talking || mode == .finishing), !liveGuess.isEmpty {
            result.append(HUDTextParagraph(runs: [HUDTextRun(text: liveGuess, kind: .guess)]))
        }

        return result
    }

    /// Splits a single sentence into `.locked` and `.changed` runs using character offsets in the joined draft string.
    public static func splitSentence(
        _ sentence: String,
        globalOffset: Int,
        changedRanges: [TextChangeRange]
    ) -> [HUDTextRun] {
        let sentenceLen = sentence.count
        guard sentenceLen > 0 else { return [] }

        let localRanges: [(Int, Int)] = changedRanges
            .compactMap { range -> (Int, Int)? in
                let localStart = max(0, range.start - globalOffset)
                let localEnd = min(sentenceLen, range.end - globalOffset)
                return localStart < localEnd ? (localStart, localEnd) : nil
            }
            .sorted { $0.0 < $1.0 }

        guard !localRanges.isEmpty else {
            return [HUDTextRun(text: sentence, kind: .locked)]
        }

        // Merge overlapping or adjacent ranges.
        var merged: [(Int, Int)] = []
        for r in localRanges {
            if let last = merged.last, r.0 <= last.1 {
                merged[merged.count - 1] = (last.0, max(last.1, r.1))
            } else {
                merged.append(r)
            }
        }

        var runs: [HUDTextRun] = []
        var pos = 0
        for (start, end) in merged {
            if start > pos {
                let sIdx = sentence.index(sentence.startIndex, offsetBy: pos)
                let eIdx = sentence.index(sentence.startIndex, offsetBy: start)
                runs.append(HUDTextRun(text: String(sentence[sIdx..<eIdx]), kind: .locked))
            }
            let sIdx = sentence.index(sentence.startIndex, offsetBy: start)
            let eIdx = sentence.index(sentence.startIndex, offsetBy: end)
            runs.append(HUDTextRun(text: String(sentence[sIdx..<eIdx]), kind: .changed))
            pos = end
        }
        if pos < sentenceLen {
            let sIdx = sentence.index(sentence.startIndex, offsetBy: pos)
            runs.append(HUDTextRun(text: String(sentence[sIdx...]), kind: .locked))
        }
        return runs
    }

    // MARK: - State Transitions & Timers

    public func applyChangedHighlight(ranges: [TextChangeRange], autoFade: Bool = true) {
        highlightTask?.cancel()
        changedRanges = ranges
        highlightOpacity = ranges.isEmpty ? 0 : 1.0

        guard autoFade, !ranges.isEmpty else { return }
        let holdNs = UInt64(Sayless.Time.changeHighlight * 1_000_000_000)
        let fadeSec = Sayless.Time.changeHighlightFade
        highlightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: holdNs)
            guard !Task.isCancelled, let self else { return }
            if self.effectiveReduceMotion {
                self.highlightOpacity = 0
                self.changedRanges = []
                return
            }
            let steps = 18
            let stepNs = UInt64((fadeSec / Double(steps)) * 1_000_000_000)
            for i in 1...steps {
                try? await Task.sleep(nanoseconds: stepNs)
                guard !Task.isCancelled else { return }
                let t = Double(i) / Double(steps)
                let eased = 1.0 - pow(1.0 - t, 2) // ease-out
                self.highlightOpacity = max(0, 1.0 - eased)
            }
            self.highlightOpacity = 0
            self.changedRanges = []
        }
    }

    public func showToast(
        _ message: String,
        isBad: Bool = false,
        isNeedsYou: Bool = false,
        autoDismiss: Bool = true
    ) {
        highlightTask?.cancel()
        toastTask?.cancel()
        changedRanges = []
        highlightOpacity = 0
        toastMessage = message
        toastIsBad = isBad
        toastIsNeedsYou = isNeedsYou
        mode = .toast

        guard autoDismiss else { return }
        let ns = UInt64(Sayless.Time.toast * 1_000_000_000)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            if self.mode == .toast {
                self.mode = .idle
                self.lockedSentences = []
                self.liveGuess = ""
            }
        }
    }

    public func markEditFailed() {
        editFailed = true
        editFailedRevision &+= 1
    }

    public func cancelTimers() {
        highlightTask?.cancel()
        highlightTask = nil
        toastTask?.cancel()
        toastTask = nil
    }

    public func reset() {
        cancelTimers()
        mode = .idle
        lockedSentences = []
        liveGuess = ""
        changedRanges = []
        highlightOpacity = 0
        elapsedSeconds = 0
        finishProgress = 0
        editText = ""
        editFailed = false
        toastMessage = ""
        toastIsBad = false
        toastIsNeedsYou = false
    }

    // MARK: - Snapshot Presets (exact prototype copy matching design/pieces/*@2x.png)

    public static func snapshotModel(for state: HUDSnapshotState) -> HUDViewModel {
        switch state {
        case .tileListening:
            return HUDViewModel(
                placement: .right,
                mode: .listening,
                lipOpening: 1.0,
                isSpeaking: true,
                reduceMotionOverride: true
            )

        case .cardRightTalking:
            return HUDViewModel(
                placement: .right,
                mode: .talking,
                lockedSentences: ["Can we move the sync to Thursday?"],
                liveGuess: "i want to finish",
                elapsedSeconds: 4,
                lipOpening: 1.0,
                isSpeaking: true,
                reduceMotionOverride: true
            )

        case .cardRightDraft:
            return HUDViewModel(
                placement: .right,
                mode: .draft,
                lockedSentences: [
                    "Can we move the sync to Thursday?",
                    "I want to finish the eval first.",
                ],
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .cardRightEdit:
            return HUDViewModel(
                placement: .right,
                mode: .editing,
                lockedSentences: [
                    "Can we move the sync to Thursday?",
                    "I want to finish the eval first.",
                ],
                editText: "make it Friday",
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .cardRightChanged:
            // Matches design/pieces/card-right-changed@2x.png (576x426 -> 288x213 pt):
            // "Can we move the sync to Friday?" with "Friday" highlighted (indices 24..<30).
            return HUDViewModel(
                placement: .right,
                mode: .draft,
                lockedSentences: ["Can we move the sync to Friday?"],
                changedRanges: [TextChangeRange(start: 24, end: 30)],
                highlightOpacity: 1.0,
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .cardLeftDraft:
            return HUDViewModel(
                placement: .left,
                mode: .draft,
                lockedSentences: [
                    "Can we move the sync to Thursday?",
                    "I want to finish the eval first.",
                ],
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .barDraft:
            return HUDViewModel(
                placement: .bottom,
                mode: .draft,
                lockedSentences: [
                    "Can we move the sync to Thursday?",
                    "I want to finish the eval first.",
                ],
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .barEdit:
            return HUDViewModel(
                placement: .bottom,
                mode: .editing,
                lockedSentences: [
                    "Can we move the sync to Thursday?",
                    "I want to finish the eval first.",
                ],
                editText: "make it Friday",
                dictationKey: .rightShift,
                reduceMotionOverride: true
            )

        case .toastInserted:
            return HUDViewModel(
                placement: .right,
                mode: .toast,
                toastMessage: "Inserted",
                toastIsBad: false,
                toastIsNeedsYou: false,
                reduceMotionOverride: true
            )

        case .toastCantSeeYou:
            return HUDViewModel(
                placement: .right,
                mode: .toast,
                toastMessage: "Can’t see your face",
                toastIsBad: false,
                toastIsNeedsYou: true,
                reduceMotionOverride: true
            )
        }
    }
}
