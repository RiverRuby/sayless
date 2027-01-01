import AVFoundation
import AppKit
import ApplicationServices
import Contract
import Foundation

@MainActor
enum Phase1Proofs {
    /// Writes TCC status of THIS app bundle (when launched via `open`, attributed to `com.sayless.app.dev`).
    static func writePermissionStatus(to outPath: String) {
        let camRaw = AVCaptureDevice.authorizationStatus(for: .video).rawValue
        let camStr: String = {
            switch camRaw {
            case 0: return "not_determined"
            case 1: return "restricted"
            case 2: return "denied"
            case 3: return "authorized"
            default: return "unknown(\(camRaw))"
            }
        }()
        let payload: [String: Any] = [
            "bundle_id": Bundle.main.bundleIdentifier ?? "none",
            "bundle_path": Bundle.main.bundlePath,
            "camera_status": camStr,
            "camera_raw": camRaw,
            "input_monitoring": CGPreflightListenEventAccess(),
            "post_event": CGPreflightPostEventAccess(),
            "accessibility": AXIsProcessTrusted(),
        ]
        writeJSON(payload, to: outPath)
    }

    /// Proof 1: If camera is authorized (or after Swift requests it on main thread if `request == true`),
    /// spawn the Python venv with `OPENCV_AVFOUNDATION_SKIP_AUTH=1` and capture 5 frames + measure cold start.
    static func runCameraProof(to outPath: String, requestIfNeeded: Bool) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined && requestIfNeeded {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted {
                        Self.spawnPythonCameraProbe(to: outPath)
                    } else {
                        Self.writeJSON(["ok": false, "reason": "camera_denied_after_prompt"], to: outPath)
                        exit(1)
                    }
                }
            }
            return
        }
        guard status == .authorized else {
            writeJSON([
                "ok": false,
                "reason": "camera_not_authorized",
                "camera_raw": status.rawValue,
                "bundle_id": Bundle.main.bundleIdentifier ?? "none",
            ], to: outPath)
            exit(1)
        }
        spawnPythonCameraProbe(to: outPath)
    }

    private static func spawnPythonCameraProbe(to outPath: String) {
        let venvPy = SaylessAppPaths.venvPythonURL
        let pySrc = Bundle.main.resourceURL?.appendingPathComponent("python").path ?? ""
        let script = """
        import json, os, time
        os.environ["OPENCV_AVFOUNDATION_SKIP_AUTH"] = "1"
        t0 = time.perf_counter()
        from sayless.live import resolve_camera_unique_id, _AVFoundationCapture, list_camera_devices
        devs = list_camera_devices()
        uid = resolve_camera_unique_id(None, devs)
        cap = _AVFoundationCapture(uid) if uid else None
        opened_ms = (time.perf_counter() - t0) * 1000.0
        if cap is None or not cap.isOpened():
            print(json.dumps({"ok": False, "reason": "cap_not_opened", "uid": uid, "opened_ms": round(opened_ms, 1)}))
            raise SystemExit(1)
        first_frame_ms = None
        shapes = []
        for _ in range(5):
            ok, frame = cap.read()
            if ok and frame is not None:
                if first_frame_ms is None:
                    first_frame_ms = (time.perf_counter() - t0) * 1000.0
                shapes.append(list(frame.shape))
        dev_name = cap.device_name
        cap.release()
        print(json.dumps({
            "ok": len(shapes) >= 1,
            "device_name": dev_name,
            "uid": uid,
            "frames": len(shapes),
            "shape": shapes[0] if shapes else None,
            "opened_ms": round(opened_ms, 1),
            "first_frame_ms": round(first_frame_ms, 1) if first_frame_ms is not None else None,
        }))
        """
        let proc = Process()
        proc.executableURL = venvPy
        proc.arguments = ["-c", script]
        var env = ProcessInfo.processInfo.environment
        env["OPENCV_AVFOUNDATION_SKIP_AUTH"] = "1"
        env["SAYLESS_HOME"] = SaylessAppPaths.saylessHome.path
        if !pySrc.isEmpty {
            env["PYTHONPATH"] = pySrc
        }
        proc.environment = env
        let pipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let outData = pipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any] {
                var merged = obj
                merged["bundle_id"] = Bundle.main.bundleIdentifier ?? "none"
                merged["exit_code"] = proc.terminationStatus
                if !errStr.isEmpty { merged["stderr"] = String(errStr.prefix(400)) }
                writeJSON(merged, to: outPath)
                exit((obj["ok"] as? Bool == true) ? 0 : 1)
            } else {
                writeJSON([
                    "ok": false,
                    "reason": "non_json_output",
                    "exit_code": proc.terminationStatus,
                    "stdout": String(data: outData, encoding: .utf8) ?? "",
                    "stderr": String(errStr.prefix(400)),
                ], to: outPath)
                exit(1)
            }
        } catch {
            writeJSON(["ok": false, "reason": "spawn_error", "error": "\(error)"], to: outPath)
            exit(1)
        }
    }

    /// Proof 2: Active CGEventTap swallows Return while draftOpen == true and inserts text into TextEdit
    /// without TextEdit ever receiving Return; when draftOpen == false, Return passes through normally.
    /// Uses pure Accessibility (no AppleScript/Automation prompt).
    static func runKeysProof(to outPath: String) {
        guard AXIsProcessTrusted() else {
            writeJSON([
                "ok": false,
                "reason": "accessibility_not_granted",
                "bundle_id": Bundle.main.bundleIdentifier ?? "none",
                "input_monitoring": CGPreflightListenEventAccess(),
                "accessibility": false,
            ], to: outPath)
            exit(1)
        }

        // Open a temporary empty .txt file in TextEdit (no Automation permission needed).
        let tmpDoc = URL(fileURLWithPath: "/tmp/sayless-proof2-doc.txt")
        try? "".write(to: tmpDoc, atomically: true, encoding: .utf8)
        let openProc = Process()
        openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        openProc.arguments = ["-a", "TextEdit", tmpDoc.path]
        try? openProc.run()
        openProc.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.7)

        func readFocusedValue() -> String? {
            let sys = AXUIElementCreateSystemWide()
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let el = focused else { return nil }
            var val: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXValueAttribute as CFString, &val) == .success else { return nil }
            return val as? String
        }

        final class TapBox {
            var draftOpen = true
            var swallowedDown = 0
            var swallowedUp = 0
            var passedDown = 0
            var tap: CFMachPort?
        }
        let box = TapBox()
        let refcon = Unmanaged.passRetained(box).toOpaque()
        let mask = CGEventMask((1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue))
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let b = Unmanaged<TapBox>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = b.tap { CGEvent.tapEnable(tap: t, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
                let flags = event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
                if code == 0x24 && flags.isEmpty {
                    if b.draftOpen {
                        if type == .keyDown {
                            b.swallowedDown += 1
                            let sys = AXUIElementCreateSystemWide()
                            var focused: CFTypeRef?
                            if AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                               let el = focused {
                                AXUIElementSetAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, "Hello from sayless." as CFTypeRef)
                            }
                        } else if type == .keyUp {
                            b.swallowedUp += 1
                        }
                        return nil // Swallow Return!
                    } else if type == .keyDown {
                        b.passedDown += 1
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            Unmanaged<TapBox>.fromOpaque(refcon).release()
            writeJSON(["ok": false, "reason": "tap_create_failed"], to: outPath)
            exit(1)
        }
        box.tap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
            let src = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
            down?.flags = flags
            up?.flags = flags
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }

        // Phase A: draft open -> Return must be swallowed and text inserted (no newline!)
        postKey(0x24)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let textAfterDraftReturn = readFocusedValue() ?? "<unreadable>"

        // Phase B: no draft -> Return must pass through to TextEdit (adds newline!)
        box.draftOpen = false
        postKey(0x24)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let textAfterNormalReturn = readFocusedValue() ?? "<unreadable>"

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        Unmanaged<TapBox>.fromOpaque(refcon).release()

        // Close our temporary TextEdit window cleanly (Cmd+W, then remove temp file)
        postKey(0x0D, flags: .maskCommand) // Cmd+W
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        try? FileManager.default.removeItem(at: tmpDoc)

        let noNewlineInPhaseA = textAfterDraftReturn == "Hello from sayless."
        let newlineInPhaseB = textAfterNormalReturn == "Hello from sayless.\n"
        let ok = noNewlineInPhaseA && newlineInPhaseB && box.swallowedDown == 1 && box.swallowedUp == 1 && box.passedDown == 1

        writeJSON([
            "ok": ok,
            "phase_a_text": textAfterDraftReturn,
            "phase_a_no_newline": noNewlineInPhaseA,
            "phase_b_text": textAfterNormalReturn,
            "phase_b_newline_added": newlineInPhaseB,
            "swallowed_down": box.swallowedDown,
            "swallowed_up": box.swallowedUp,
            "passed_down": box.passedDown,
        ], to: outPath)
        exit(ok ? 0 : 1)
    }

    private static func writeJSON(_ dict: [String: Any], to path: String) {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
