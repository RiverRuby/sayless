import Foundation

// MARK: - App -> Engine

public enum AppToEngine: Equatable, Sendable {
    case hello(protocolVersion: Int = 1)
    case load(profile: String, visual: String?, adapter: String?)
    case camera(on: Bool, device: String?)
    case preview(on: Bool)
    case holdStart(hold: String, purpose: HoldPurpose, sentence: String? = nil, sentenceID: String? = nil, split: SentenceSplit? = nil)
    case holdEnd(hold: String)
    case holdCancel(hold: String)
    case edit(draft: String, text: String, instruction: String)
    case sentences(forSplit: SentenceSplit, count: Int)
    case takeRedo(take: String)
    case takeSkip(sentence: String, forSplit: SentenceSplit? = nil)
    case trainingStatus
    case use(run: String)
    case goBack
    case resultSeen(run: String)
    case quit

    public func encodeLine() throws -> String {
        var dict: [String: Any] = [:]
        switch self {
        case .hello(let v):
            dict = ["type": "hello", "protocol": v]
        case .load(let profile, let visual, let adapter):
            dict = ["type": "load", "profile": profile]
            dict["visual"] = visual ?? NSNull()
            dict["adapter"] = adapter ?? NSNull()
        case .camera(let on, let device):
            dict = ["type": "camera", "on": on]
            if let device { dict["device"] = device }
        case .preview(let on):
            dict = ["type": "preview", "on": on]
        case .holdStart(let hold, let purpose, let sentence, let sentenceID, let split):
            dict = ["type": "hold_start", "hold": hold, "for": purpose.rawValue]
            if let sentence { dict["sentence"] = sentence }
            if let sentenceID { dict["sentence_id"] = sentenceID }
            if let split { dict["split"] = split.rawValue }
        case .holdEnd(let hold):
            dict = ["type": "hold_end", "hold": hold]
        case .holdCancel(let hold):
            dict = ["type": "hold_cancel", "hold": hold]
        case .edit(let draft, let text, let instruction):
            dict = ["type": "edit", "draft": draft, "text": text, "instruction": instruction]
        case .sentences(let forSplit, let count):
            dict = ["type": "sentences", "for": forSplit.rawValue, "count": count]
        case .takeRedo(let take):
            dict = ["type": "take_redo", "take": take]
        case .takeSkip(let sentence, let forSplit):
            dict = ["type": "take_skip", "sentence": sentence]
            if let forSplit { dict["for"] = forSplit.rawValue }
        case .trainingStatus:
            dict = ["type": "training_status"]
        case .use(let run):
            dict = ["type": "use", "run": run]
        case .goBack:
            dict = ["type": "go_back"]
        case .resultSeen(let run):
            dict = ["type": "result_seen", "run": run]
        case .quit:
            dict = ["type": "quit"]
        }
        let data = try JSONSerialization.data(withJSONObject: dict, options: [])
        guard let str = String(data: data, encoding: .utf8) else {
            throw ProtocolCodingError.invalidUTF8
        }
        return str
    }
}

// MARK: - Engine -> App

public enum EngineToApp: Equatable, Sendable {
    case loading(profile: String, visual: String?, adapter: String?)
    case ready(profile: String, visual: String?, adapter: String?)
    case camera(state: CameraState, devices: [CameraDeviceInfo]?)
    case face(FaceSignal)
    case picture(jpegBase64: String)
    case guess(hold: String, index: Int, text: String)
    case sentence(hold: String, index: Int, text: String)
    case draft(hold: String, sentences: [String], ms: Double)
    case nothing(hold: String, why: NothingReason)
    case edited(draft: String, text: String, changed: [TextChangeRange])
    case editFailed(draft: String, why: String?)
    case take(ok: Bool, take: String?, sentence: String, why: String?)
    case sentences(forSplit: SentenceSplit, items: [ReaderSentence], have: Int, need: Int)
    case trainingStatus(TrainingStatus)
    case inUse(visual: String, adapter: String?, since: String?, canGoBack: Bool)
    case error(code: String, message: String, fatal: Bool)

    public static func decodeLine(_ line: String) throws -> EngineToApp {
        guard let data = line.data(using: .utf8) else {
            throw ProtocolCodingError.invalidUTF8
        }
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(TypeEnvelope.self, from: data)
        switch envelope.type {
        case "loading":
            let p = try decoder.decode(ModelStatePayload.self, from: data)
            return .loading(profile: p.profile, visual: p.visual, adapter: p.adapter)
        case "ready":
            let p = try decoder.decode(ModelStatePayload.self, from: data)
            return .ready(profile: p.profile, visual: p.visual, adapter: p.adapter)
        case "camera":
            let p = try decoder.decode(CameraPayload.self, from: data)
            return .camera(state: p.state, devices: p.devices)
        case "face":
            let p = try decoder.decode(FaceSignal.self, from: data)
            return .face(p)
        case "picture":
            let p = try decoder.decode(PicturePayload.self, from: data)
            return .picture(jpegBase64: p.jpeg)
        case "guess":
            let p = try decoder.decode(SegmentPayload.self, from: data)
            return .guess(hold: p.hold, index: p.index, text: p.text)
        case "sentence":
            let p = try decoder.decode(SegmentPayload.self, from: data)
            return .sentence(hold: p.hold, index: p.index, text: p.text)
        case "draft":
            let p = try decoder.decode(DraftPayload.self, from: data)
            return .draft(hold: p.hold, sentences: p.sentences, ms: p.ms)
        case "nothing":
            let p = try decoder.decode(NothingPayload.self, from: data)
            return .nothing(hold: p.hold, why: p.why)
        case "edited":
            let p = try decoder.decode(EditedPayload.self, from: data)
            return .edited(draft: p.draft, text: p.text, changed: p.changed)
        case "edit_failed":
            let p = try decoder.decode(EditFailedPayload.self, from: data)
            return .editFailed(draft: p.draft, why: p.why)
        case "take":
            let p = try decoder.decode(TakePayload.self, from: data)
            return .take(ok: p.ok, take: p.take, sentence: p.sentence, why: p.why)
        case "sentences":
            let p = try decoder.decode(SentencesPayload.self, from: data)
            return .sentences(forSplit: p.forSplit, items: p.items, have: p.have, need: p.need)
        case "training_status":
            let p = try decoder.decode(TrainingStatus.self, from: data)
            return .trainingStatus(p)
        case "in_use":
            let p = try decoder.decode(InUsePayload.self, from: data)
            return .inUse(visual: p.visual, adapter: p.adapter, since: p.since, canGoBack: p.canGoBack)
        case "error":
            let p = try decoder.decode(ErrorPayload.self, from: data)
            return .error(code: p.code, message: p.message, fatal: p.fatal)
        default:
            throw ProtocolCodingError.unknownType(envelope.type)
        }
    }
}

// MARK: - App <-> Trainer

public enum AppToTrainer: String, Equatable, Sendable {
    case pause
    case resume
    case stop

    public func encodeLine() -> String {
        "{\"type\":\"\(rawValue)\"}"
    }
}

public enum TrainerToApp: Equatable, Sendable {
    case stage(stage: TrainerStageKind, recordings: Int)
    case progress(round: Int, rounds: Int, done: Int, of: Int, secondsLeft: Double?)
    case skipped(count: Int, reasons: [String])
    case result(TrainingResult)
    case stopped(run: String, roundsDone: Int, rounds: Int, why: String?)
    case failed(run: String, roundsDone: Int, rounds: Int, why: String)

    public static func decodeLine(_ line: String) throws -> TrainerToApp {
        guard let data = line.data(using: .utf8) else {
            throw ProtocolCodingError.invalidUTF8
        }
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(TypeEnvelope.self, from: data)
        switch envelope.type {
        case "stage":
            let p = try decoder.decode(StagePayload.self, from: data)
            return .stage(stage: p.stage, recordings: p.recordings)
        case "progress":
            let p = try decoder.decode(ProgressPayload.self, from: data)
            return .progress(round: p.round, rounds: p.rounds, done: p.done, of: p.of, secondsLeft: p.secondsLeft)
        case "skipped":
            let p = try decoder.decode(SkippedPayload.self, from: data)
            return .skipped(count: p.count, reasons: p.reasons)
        case "result":
            let p = try decoder.decode(TrainingResult.self, from: data)
            return .result(p)
        case "stopped":
            let p = try decoder.decode(StoppedPayload.self, from: data)
            return .stopped(run: p.run, roundsDone: p.roundsDone, rounds: p.rounds, why: p.why)
        case "failed":
            let p = try decoder.decode(StoppedPayload.self, from: data)
            return .failed(run: p.run, roundsDone: p.roundsDone, rounds: p.rounds, why: p.why ?? "Unknown error")
        default:
            throw ProtocolCodingError.unknownType(envelope.type)
        }
    }
}

public enum ProtocolCodingError: Error, Equatable {
    case invalidUTF8
    case unknownType(String)
}

// MARK: - Private Decodable Payloads

private struct TypeEnvelope: Decodable {
    let type: String
}

private struct ModelStatePayload: Decodable {
    let profile: String
    let visual: String?
    let adapter: String?
}

private struct CameraPayload: Decodable {
    let state: CameraState
    let devices: [CameraDeviceInfo]?
}

private struct PicturePayload: Decodable {
    let jpeg: String
}

private struct SegmentPayload: Decodable {
    let hold: String
    let index: Int
    let text: String
}

private struct DraftPayload: Decodable {
    let hold: String
    let sentences: [String]
    let ms: Double
}

private struct NothingPayload: Decodable {
    let hold: String
    let why: NothingReason
}

private struct EditedPayload: Decodable {
    let draft: String
    let text: String
    let changed: [TextChangeRange]
}

private struct EditFailedPayload: Decodable {
    let draft: String
    let why: String?
}

private struct TakePayload: Decodable {
    let ok: Bool
    let take: String?
    let sentence: String
    let why: String?
}

private struct SentencesPayload: Decodable {
    let forSplit: SentenceSplit
    let items: [ReaderSentence]
    let have: Int
    let need: Int

    enum CodingKeys: String, CodingKey {
        case forSplit = "for"
        case items, have, need
    }
}

private struct InUsePayload: Decodable {
    let visual: String
    let adapter: String?
    let since: String?
    let canGoBack: Bool

    enum CodingKeys: String, CodingKey {
        case visual, adapter, since
        case canGoBack = "can_go_back"
    }
}

private struct ErrorPayload: Decodable {
    let code: String
    let message: String
    let fatal: Bool
}

private struct StagePayload: Decodable {
    let stage: TrainerStageKind
    let recordings: Int
}

private struct ProgressPayload: Decodable {
    let round: Int
    let rounds: Int
    let done: Int
    let of: Int
    let secondsLeft: Double?

    enum CodingKeys: String, CodingKey {
        case round, rounds, done, of
        case secondsLeft = "seconds_left"
    }
}

private struct SkippedPayload: Decodable {
    let count: Int
    let reasons: [String]
}

private struct StoppedPayload: Decodable {
    let run: String
    let roundsDone: Int
    let rounds: Int
    let why: String?

    enum CodingKeys: String, CodingKey {
        case run
        case roundsDone = "rounds_done"
        case rounds, why
    }
}
