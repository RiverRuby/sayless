import Foundation

/// Transport protocol for talking to the Python engine (real or fake helper).
public protocol EngineClientProtocol: AnyObject {
    var onMessage: ((EngineToApp) -> Void)? { get set }
    var onExit: ((Int32) -> Void)? { get set }
    func send(_ message: AppToEngine)
    func start() throws
    func stop()
}

/// Transport protocol for talking to the Python trainer process (real or fake helper).
public protocol TrainerClientProtocol: AnyObject {
    var onMessage: ((TrainerToApp) -> Void)? { get set }
    var onExit: ((Int32) -> Void)? { get set }
    func send(_ message: AppToTrainer)
    func start(run: String, mode: ModelProfile, visual: String?, adapter: String?, action: TrainerAction) throws
    func stop()
}

/// Shared paths helper respecting `SAYLESS_HOME` (never hardcodes user-specific home or repo paths).
public enum SaylessAppPaths {
    public static var saylessHome: URL {
        if let env = ProcessInfo.processInfo.environment["SAYLESS_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("local-models", isDirectory: true)
            .appendingPathComponent("sayless-local", isDirectory: true)
    }

    /// Directory owned exclusively by the Swift app (`$SAYLESS_HOME/app`).
    public static var appDir: URL {
        saylessHome.appendingPathComponent("app", isDirectory: true)
    }

    public static var settingsURL: URL {
        appDir.appendingPathComponent("settings.json", isDirectory: false)
    }

    public static var draftsURL: URL {
        appDir.appendingPathComponent("drafts.jsonl", isDirectory: false)
    }

    public static var lockURL: URL {
        saylessHome.appendingPathComponent("app.lock", isDirectory: false)
    }

    public static var trialDir: URL {
        saylessHome.appendingPathComponent("Mac-Trial", isDirectory: true)
    }

    public static var venvPythonURL: URL {
        trialDir
            .appendingPathComponent(".venv", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("python", isDirectory: false)
    }
}
