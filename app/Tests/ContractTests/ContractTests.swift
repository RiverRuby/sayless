import Contract
import Look
import XCTest

final class ContractTests: XCTestCase {
    func testAppToEngineEncodingRoundTrip() throws {
        let messages: [AppToEngine] = [
            .hello(protocolVersion: 1),
            .load(profile: "lora_fast", visual: "visual-95.pt", adapter: "lora.pt"),
            .camera(on: true, device: "builtin"),
            .preview(on: true),
            .holdStart(hold: "h1", purpose: .dictate),
            .holdStart(hold: "h2", purpose: .read, sentence: "The last train leaves.", sentenceID: "s1", split: .train),
            .holdEnd(hold: "h1"),
            .holdCancel(hold: "h1"),
            .edit(draft: "d1", text: "Sync Thursday?", instruction: "make it Friday"),
            .sentences(forSplit: .test, count: 20),
            .takeRedo(take: "t1"),
            .takeSkip(sentence: "s1"),
            .trainingStatus,
            .use(run: "run-1"),
            .goBack,
            .resultSeen(run: "run-1"),
            .quit,
        ]
        for msg in messages {
            let line = try msg.encodeLine()
            XCTAssertFalse(line.contains("\n"))
            let data = try XCTUnwrap(line.data(using: .utf8))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNotNil(obj["type"] as? String)
        }
    }

    func testEngineToAppDecoding() throws {
        let samples: [(String, EngineToApp)] = [
            (
                #"{"type":"ready","profile":"lora_fast","visual":"visual-95.pt","adapter":"lora.pt"}"#,
                .ready(profile: "lora_fast", visual: "visual-95.pt", adapter: "lora.pt")
            ),
            (
                #"{"type":"face","seen":true,"open":0.72,"steady":true,"distance":"ok","light":"ok"}"#,
                .face(FaceSignal(seen: true, open: 0.72, steady: true, distance: .ok, light: .ok))
            ),
            (
                #"{"type":"draft","hold":"h1","sentences":["Hello world."],"ms":112.5}"#,
                .draft(hold: "h1", sentences: ["Hello world."], ms: 112.5)
            ),
            (
                #"{"type":"nothing","hold":"h1","why":"no_face"}"#,
                .nothing(hold: "h1", why: .noFace)
            ),
            (
                #"{"type":"edited","draft":"d1","text":"Friday?","changed":[{"start":0,"end":6}]}"#,
                .edited(draft: "d1", text: "Friday?", changed: [TextChangeRange(start: 0, end: 6)])
            ),
            (
                #"{"type":"sentences","for":"test","items":[{"id":"t1","text":"Test line."}],"have":5,"need":15}"#,
                .sentences(forSplit: .test, items: [ReaderSentence(id: "t1", text: "Test line.")], have: 5, need: 15)
            ),
        ]
        for (line, expected) in samples {
            let decoded = try EngineToApp.decodeLine(line)
            XCTAssertEqual(decoded, expected)
        }
    }

    func testTrainerMessagesDecoding() throws {
        let s = try TrainerToApp.decodeLine(#"{"type":"stage","stage":"train","recordings":145}"#)
        XCTAssertEqual(s, .stage(stage: .train, recordings: 145))

        let p = try TrainerToApp.decodeLine(#"{"type":"progress","round":2,"rounds":3,"done":4,"of":10,"seconds_left":null}"#)
        XCTAssertEqual(p, .progress(round: 2, rounds: 3, done: 4, of: 10, secondsLeft: nil))

        let r = try TrainerToApp.decodeLine(#"{"type":"result","run":"r1","verdict":"better","sentences":40,"words":278,"wrong_now":113,"wrong_new":70,"perfect_now":10,"perfect_new":16}"#)
        XCTAssertEqual(
            r,
            .result(TrainingResult(run: "r1", verdict: .better, sentences: 40, words: 278, wrongNow: 113, wrongNew: 70, perfectNow: 10, perfectNew: 16))
        )
    }

    func testStatusIconTemplateAndNeedsYou() {
        let ready = SaylessStatusIcon.image(.ready, darkMenuBar: false)
        XCTAssertTrue(ready.isTemplate)

        let needsLight = SaylessStatusIcon.image(.needsYou, darkMenuBar: false)
        XCTAssertFalse(needsLight.isTemplate)

        let needsDark = SaylessStatusIcon.image(.needsYou, darkMenuBar: true)
        XCTAssertFalse(needsDark.isTemplate)
    }

    func testArchivoFontRegisters() {
        let font = Archivo.nsFont(size: 19, weight: 500, width: 100)
        XCTAssertEqual(font.pointSize, 19, accuracy: 0.01)
    }
}
