import AppKit
import Contract
import Foundation
import Look

@MainActor
private final class PreviewWindowDelegate: NSObject, NSApplicationDelegate {
    let showState: SnapshotTarget

    init(showState: SnapshotTarget) {
        self.showState = showState
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Archivo.registerIfNeeded()
        NSApp.setActivationPolicy(.regular)
        SnapshotRunner.showWindow(target: showState)
    }
}

private func printUsage() {
    let names = SnapshotTarget.allNames.joined(separator: ", ")
    let msg = """
    Usage:
      sayless                           Launch the menu-bar app (real Python engine)
      sayless --fake-helper             Launch the menu-bar app backed by scripts/fake_helper.py
      sayless --onboarding              Open the onboarding flow on launch
      sayless --show <state>            Show a single HUD, menu, setup, or training state
      sayless --snapshot <state> <file> Render a 2x PNG snapshot to <file> and exit
      sayless --list-states             Print all supported state names

    States: \(names)
    """
    FileHandle.standardError.write(Data((msg + "\n").utf8))
}

@MainActor
func runMain() {
    let args = Array(CommandLine.arguments.dropFirst())

    if args.contains("--help") || args.contains("-h") {
        printUsage()
        return
    }

    if args.contains("--list-states") {
        for name in SnapshotTarget.allNames {
            print(name)
        }
        return
    }

    if let idx = args.firstIndex(of: "--proof-status"), idx + 1 < args.count {
        Phase1Proofs.writePermissionStatus(to: args[idx + 1])
        exit(0)
    }

    if let idx = args.firstIndex(of: "--proof-camera"), idx + 1 < args.count {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let req = args.contains("--request")
        DispatchQueue.main.async {
            Phase1Proofs.runCameraProof(to: args[idx + 1], requestIfNeeded: req)
        }
        app.run()
        return
    }

    if let idx = args.firstIndex(of: "--proof-keys"), idx + 1 < args.count {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.async {
            Phase1Proofs.runKeysProof(to: args[idx + 1])
        }
        app.run()
        return
    }

    if let idx = args.firstIndex(of: "--snapshot") {
        guard idx + 2 < args.count else {
            printUsage()
            exit(2)
        }
        let stateName = args[idx + 1]
        let outPath = args[idx + 2]
        guard let target = SnapshotTarget.parse(stateName) else {
            FileHandle.standardError.write(Data("Unknown state: \(stateName)\n".utf8))
            printUsage()
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        do {
            try SnapshotRunner.renderPNG(target: target, outputPath: outPath)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Snapshot failed: \(error)\n".utf8))
            exit(1)
        }
    }

    if let idx = args.firstIndex(of: "--show") {
        guard idx + 1 < args.count, let target = SnapshotTarget.parse(args[idx + 1]) else {
            printUsage()
            exit(2)
        }
        let app = NSApplication.shared
        let delegate = PreviewWindowDelegate(showState: target)
        app.delegate = delegate
        app.run()
        return
    }

    let useFake = args.contains("--fake-helper")
    let forceOnboarding = args.contains("--onboarding")
    var fakeScriptURL: URL?
    if let idx = args.firstIndex(of: "--fake-script"), idx + 1 < args.count {
        fakeScriptURL = URL(fileURLWithPath: args[idx + 1])
    }

    let app = NSApplication.shared
    let coordinator = AppCoordinator(
        useFakeHelper: useFake,
        forceOnboarding: forceOnboarding,
        fakeHelperScriptURL: fakeScriptURL
    )
    app.delegate = coordinator
    app.run()
}

MainActor.assumeIsolated {
    runMain()
}
