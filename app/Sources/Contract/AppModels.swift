import Foundation

// MARK: - Core Enums & Settings

public enum HudPlacement: String, Codable, CaseIterable, Sendable, Equatable {
    case left
    case bottom
    case right

    public var label: String {
        switch self {
        case .left: return "Left"
        case .bottom: return "Bottom"
        case .right: return "Right"
        }
    }
}

public enum AfterReleaseMode: String, Codable, CaseIterable, Sendable, Equatable {
    case review = "review"
    case insert = "insert"

    public var label: String {
        switch self {
        case .review: return "Let me check"
        case .insert: return "Just type it"
        }
    }
}

public enum ModelProfile: String, Codable, CaseIterable, Sendable, Equatable {
    case faster = "lora_fast"
    case moreAccurate = "lora_accurate"

    public var label: String {
        switch self {
        case .faster: return "Faster"
        case .moreAccurate: return "More accurate"
        }
    }
}

public enum DictationKey: String, Codable, CaseIterable, Sendable, Equatable {
    case rightShift = "right_shift"
    case rightOption = "right_option"
    case rightCommand = "right_command"

    public var keyCode: UInt16 {
        switch self {
        case .rightShift: return 0x3C
        case .rightOption: return 0x3D
        case .rightCommand: return 0x36
        }
    }

    public var symbol: String {
        switch self {
        case .rightShift: return "⇧"
        case .rightOption: return "⌥"
        case .rightCommand: return "⌘"
        }
    }

    public var shortName: String {
        switch self {
        case .rightShift: return "shift"
        case .rightOption: return "option"
        case .rightCommand: return "command"
        }
    }

    public var lowerDisplayName: String {
        "right \(shortName)"
    }

    public var menuDisplayName: String {
        "Right \(shortName) \(symbol)"
    }

    public var badgeText: String {
        "R \(symbol)"
    }

    public func next() -> DictationKey {
        let all = DictationKey.allCases
        guard let idx = all.firstIndex(of: self) else { return .rightShift }
        return all[(idx + 1) % all.count]
    }
}

/// Persisted by the Swift app in `$SAYLESS_HOME/app/settings.json`.
/// Never written by Python.
public struct AppSettings: Codable, Equatable, Sendable {
    public var placement: HudPlacement
    public var afterRelease: AfterReleaseMode
    public var profile: ModelProfile
    public var key: DictationKey
    public var cameraID: String?
    public var openAtLogin: Bool
    public var onboardingComplete: Bool

    public init(
        placement: HudPlacement = .right,
        afterRelease: AfterReleaseMode = .review,
        profile: ModelProfile = .faster,
        key: DictationKey = .rightShift,
        cameraID: String? = nil,
        openAtLogin: Bool = true,
        onboardingComplete: Bool = false
    ) {
        self.placement = placement
        self.afterRelease = afterRelease
        self.profile = profile
        self.key = key
        self.cameraID = cameraID
        self.openAtLogin = openAtLogin
        self.onboardingComplete = onboardingComplete
    }
}

/// One draft entry stored in `$SAYLESS_HOME/app/drafts.jsonl`.
public struct DraftEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

// MARK: - Protocol Supporting Types

public enum CameraState: String, Codable, Equatable, Sendable {
    case on
    case off
    case refused
    case missing
    case busy
}

public enum FaceDistance: String, Codable, Equatable, Sendable {
    case ok
    case near
    case far
}

public enum FaceLight: String, Codable, Equatable, Sendable {
    case ok
    case dark
}

public struct CameraDeviceInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var index: Int

    public init(id: String, name: String, index: Int) {
        self.id = id
        self.name = name
        self.index = index
    }
}

public struct FaceSignal: Codable, Equatable, Sendable {
    public var seen: Bool
    public var open: Double
    public var steady: Bool
    public var distance: FaceDistance
    public var light: FaceLight

    public init(seen: Bool, open: Double, steady: Bool, distance: FaceDistance, light: FaceLight) {
        self.seen = seen
        self.open = open
        self.steady = steady
        self.distance = distance
        self.light = light
    }
}

public struct TextChangeRange: Codable, Equatable, Sendable {
    public var start: Int
    public var end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

public enum HoldPurpose: String, Codable, Equatable, Sendable {
    case dictate
    case read
}

public enum SentenceSplit: String, Codable, Equatable, Sendable {
    case train
    case test
}

public enum NothingReason: String, Codable, Equatable, Sendable {
    case short
    case still
    case noFace = "no_face"
}

public struct ReaderSentence: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public enum TrainingVerdict: String, Codable, Equatable, Sendable {
    case better
    case tooClose = "too_close"
    case notBetter = "not_better"
    case untested
}

public struct TrainingResult: Codable, Equatable, Sendable {
    public var run: String
    public var verdict: TrainingVerdict
    public var sentences: Int
    public var words: Int
    public var wrongNow: Int
    public var wrongNew: Int
    public var perfectNow: Int
    public var perfectNew: Int

    enum CodingKeys: String, CodingKey {
        case run, verdict, sentences, words
        case wrongNow = "wrong_now"
        case wrongNew = "wrong_new"
        case perfectNow = "perfect_now"
        case perfectNew = "perfect_new"
    }

    public init(
        run: String,
        verdict: TrainingVerdict,
        sentences: Int,
        words: Int,
        wrongNow: Int,
        wrongNew: Int,
        perfectNow: Int,
        perfectNew: Int
    ) {
        self.run = run
        self.verdict = verdict
        self.sentences = sentences
        self.words = words
        self.wrongNow = wrongNow
        self.wrongNew = wrongNew
        self.perfectNow = perfectNow
        self.perfectNew = perfectNew
    }
}

public struct TrainingStatus: Codable, Equatable, Sendable {
    public var trainCount: Int
    public var testCount: Int
    public var testNeeded: Int
    public var place: Int
    public var unfinished: String?
    public var unfinishedRoundsDone: Int?
    public var unfinishedRounds: Int?
    public var unfinishedWhy: String?
    public var unseen: String?
    public var unseenResult: TrainingResult?
    public var trainedOn: String?
    public var canGoBack: Bool

    enum CodingKeys: String, CodingKey {
        case trainCount = "train_count"
        case testCount = "test_count"
        case testNeeded = "test_needed"
        case place
        case unfinished
        case unfinishedRoundsDone = "unfinished_rounds_done"
        case unfinishedRounds = "unfinished_rounds"
        case unfinishedWhy = "unfinished_why"
        case unseen
        case unseenResult = "unseen_result"
        case trainedOn = "trained_on"
        case canGoBack = "can_go_back"
    }

    public init(
        trainCount: Int = 0,
        testCount: Int = 0,
        testNeeded: Int = 20,
        place: Int = 0,
        unfinished: String? = nil,
        unfinishedRoundsDone: Int? = nil,
        unfinishedRounds: Int? = nil,
        unfinishedWhy: String? = nil,
        unseen: String? = nil,
        unseenResult: TrainingResult? = nil,
        trainedOn: String? = nil,
        canGoBack: Bool = false
    ) {
        self.trainCount = trainCount
        self.testCount = testCount
        self.testNeeded = testNeeded
        self.place = place
        self.unfinished = unfinished
        self.unfinishedRoundsDone = unfinishedRoundsDone
        self.unfinishedRounds = unfinishedRounds
        self.unfinishedWhy = unfinishedWhy
        self.unseen = unseen
        self.unseenResult = unseenResult
        self.trainedOn = trainedOn
        self.canGoBack = canGoBack
    }
}

public enum TrainerStageKind: String, Codable, Equatable, Sendable {
    case check
    case train
    case test
}

public enum TrainerAction: String, Codable, Equatable, Sendable {
    case new
    case `continue`
    case score
}

public struct PermissionStatus: Equatable, Sendable {
    public var camera: Bool
    public var inputMonitoring: Bool
    public var accessibility: Bool

    public var allAllowed: Bool { camera && inputMonitoring && accessibility }

    public var missingSummary: String {
        var missing: [String] = []
        if !camera { missing.append("Camera") }
        if !inputMonitoring { missing.append("Input Monitoring") }
        if !accessibility { missing.append("Accessibility") }
        return missing.isEmpty ? "All allowed" : missing.joined(separator: ", ")
    }

    public init(camera: Bool = true, inputMonitoring: Bool = true, accessibility: Bool = true) {
        self.camera = camera
        self.inputMonitoring = inputMonitoring
        self.accessibility = accessibility
    }
}
