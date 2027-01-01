import Contract
import Foundation

/// Persists `AppSettings` to `$SAYLESS_HOME/app/settings.json`.
/// Never reads or writes `config.json`.
public final class SettingsStore: ObservableObject {
    @Published public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            persist()
            onChange?(settings)
        }
    }

    public let url: URL
    public var onChange: ((AppSettings) -> Void)?

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(url: URL = SaylessAppPaths.settingsURL) {
        self.url = url

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()

        self.settings = Self.loadFromDisk(url: url, decoder: decoder) ?? AppSettings()
    }

    /// Reloads settings from disk, falling back to defaults if missing or unreadable.
    public func reload() {
        let loaded = Self.loadFromDisk(url: url, decoder: decoder) ?? AppSettings()
        if loaded != settings {
            settings = loaded
        }
    }

    /// Mutates settings in a single save transaction.
    public func update(_ mutate: (inout AppSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        settings = copy
    }

    /// Writes current settings to disk immediately.
    public func save() {
        persist()
    }

    private func persist() {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(settings)
            try data.write(to: url, options: .atomic)
        } catch {
            // Keep in-memory settings intact if disk write fails.
        }
    }

    private static func loadFromDisk(url: URL, decoder: JSONDecoder) -> AppSettings? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        return try? decoder.decode(AppSettings.self, from: data)
    }
}
