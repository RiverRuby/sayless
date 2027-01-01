import Contract
import Foundation
import State

public enum SystemModuleInfo {
    public static let moduleName = "System"
}

/// Shared environment configuration for Python helper and trainer subprocesses.
public enum SubprocessEnvironment {
    public static let requiredPathPrefixes = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
    ]

    /// Builds a clean environment dictionary for spawning the Python engine or trainer.
    /// Ensures Homebrew PATH (for `ffmpeg`), offline HuggingFace flags, MPS fallback,
    /// and `OPENCV_AVFOUNDATION_SKIP_AUTH=1` so OpenCV never prompts on a background thread.
    public static func build(
        base: [String: String] = ProcessInfo.processInfo.environment,
        extra: [String: String] = [:],
        pythonPath: String? = nil,
        saylessHome: URL? = nil
    ) -> [String: String] {
        var env = base

        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let parts = existingPath.split(separator: ":").map(String.init)
        var mergedPath: [String] = []
        for prefix in requiredPathPrefixes where !parts.contains(prefix) {
            mergedPath.append(prefix)
        }
        mergedPath.append(contentsOf: parts)
        env["PATH"] = mergedPath.joined(separator: ":")

        env["OPENCV_AVFOUNDATION_SKIP_AUTH"] = "1"
        env["HF_HUB_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["PYTHONUNBUFFERED"] = "1"

        if let saylessHome {
            env["SAYLESS_HOME"] = saylessHome.path
        } else if env["SAYLESS_HOME"] == nil || env["SAYLESS_HOME"]?.isEmpty == true {
            env["SAYLESS_HOME"] = SaylessAppPaths.saylessHome.path
        }

        if let pythonPath, !pythonPath.isEmpty {
            if let existing = env["PYTHONPATH"], !existing.isEmpty {
                env["PYTHONPATH"] = "\(pythonPath):\(existing)"
            } else {
                env["PYTHONPATH"] = pythonPath
            }
        }

        for (k, v) in extra {
            env[k] = v
        }
        return env
    }
}
