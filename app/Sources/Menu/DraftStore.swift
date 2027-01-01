import AppKit
import Contract
import Foundation

/// Persists dictated drafts to `$SAYLESS_HOME/app/drafts.jsonl`, newest first.
public final class DraftStore: ObservableObject {
    @Published public private(set) var drafts: [DraftEntry] = []

    public let url: URL
    private let now: () -> Date
    private let copyHandler: (String) -> Void
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        url: URL = SaylessAppPaths.draftsURL,
        now: @escaping () -> Date = Date.init,
        copyHandler: @escaping (String) -> Void = DraftStore.defaultCopyToPasteboard
    ) {
        self.url = url
        self.now = now
        self.copyHandler = copyHandler

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Self.encodeISO8601(date))
        }
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let parsed = Self.decodeISO8601(string) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date: \(string)"
            )
        }
        self.decoder = dec

        load()
    }

    public static func defaultCopyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Loads drafts from disk, newest first.
    public func load() {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8)
        else {
            drafts = []
            return
        }

        var loaded: [DraftEntry] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(DraftEntry.self, from: data) {
                loaded.append(entry)
            }
        }
        drafts = loaded
    }

    /// Prepends a new draft (newest first) and persists to disk.
    @discardableResult
    public func add(text: String, id: String = UUID().uuidString, at date: Date? = nil) -> DraftEntry {
        let entry = DraftEntry(id: id, text: text, createdAt: date ?? now())
        drafts.insert(entry, at: 0)
        persist()
        return entry
    }

    /// Updates the most recent draft's text (and timestamp) and persists to disk.
    /// Returns `nil` if there are no drafts.
    @discardableResult
    public func updateLatest(text: String, at date: Date? = nil) -> DraftEntry? {
        guard !drafts.isEmpty else { return nil }
        drafts[0].text = text
        drafts[0].createdAt = date ?? now()
        persist()
        return drafts[0]
    }

    /// Case-insensitive substring search across all drafts (newest first).
    public func search(_ query: String) -> [DraftEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return drafts }
        return drafts.filter { $0.text.localizedCaseInsensitiveContains(trimmed) }
    }

    /// Copies the matching draft's text via the configured clipboard handler and returns the text.
    @discardableResult
    public func copy(id: String) -> String? {
        guard let entry = drafts.first(where: { $0.id == id }) else { return nil }
        copyHandler(entry.text)
        return entry.text
    }

    /// Removes all drafts and writes an empty file.
    public func clearAll() {
        drafts = []
        persist()
    }

    /// Footer count label ("6 drafts, kept on this Mac" / "1 draft, kept on this Mac").
    public var countLabel: String {
        Self.countLabel(for: drafts.count)
    }

    public static func countLabel(for count: Int) -> String {
        if count == 1 {
            return "1 draft, kept on this Mac"
        }
        return "\(count) drafts, kept on this Mac"
    }

    /// Formats a draft timestamp:
    /// - `< 60s`: `"Just now"`
    /// - `1...59 min`: `"2 min ago"`
    /// - Earlier today: `"11:52 AM"`
    /// - Previous days: `"Apr 12"` (or `"Apr 12, 2025"` if a different year)
    public static func formatTimestamp(
        _ date: Date,
        relativeTo reference: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = Locale(identifier: "en_US_POSIX"),
        timeZone: TimeZone = .current
    ) -> String {
        let elapsed = reference.timeIntervalSince(date)
        if elapsed < 60 {
            return "Just now"
        }
        let minutes = Int(elapsed / 60)
        if minutes < 60 {
            return "\(minutes) min ago"
        }

        var cal = calendar
        cal.timeZone = timeZone

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone

        if cal.isDate(date, inSameDayAs: reference) {
            formatter.dateFormat = "h:mm a"
            return formatter.string(from: date)
        }

        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: reference)
        formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        return formatter.string(from: date)
    }

    // MARK: - Persistence Helpers

    private func persist() {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let lines: [String] = try drafts.map { entry in
                let data = try encoder.encode(entry)
                return String(data: data, encoding: .utf8) ?? ""
            }
            let payload = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
            try payload.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            // Keep in-memory state intact if disk write fails.
        }
    }

    private static func encodeISO8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private static func decodeISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) {
            return d
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
