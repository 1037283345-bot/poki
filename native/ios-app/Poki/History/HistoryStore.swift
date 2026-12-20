import Foundation
import PokiCore
import SQLite3
import os

/// One kept read of the screen: when, which app, the screen's title where the tree gave one, and
/// the screen's text.
struct HistoryEntry: Identifiable, Hashable {
    let id: Int64
    let at: Date
    let app: String
    let title: String
    let text: String
    /// Who did it. nil: the owner, read off the screen. "": Poki, for its own chat. Otherwise the
    /// outside agent Poki worked for (BacktapeActivity).
    var by: String? = nil
    var localSample = false
}

/// One line of the observing record: when reading was on, paused, blocked or left an app out.
struct HistoryRecord: Identifiable, Hashable {
    let id: Int64
    let at: Date
    let kind: String
    let detail: String
}

/// iPhone History's record (issue 356): text in one database in Poki's own container.
///
/// The file is unreadable while the iPhone is locked (complete file protection) and is left out of
/// iCloud and device backups. Nothing in it leaves the phone. Every call runs on one serial queue.
final class HistoryStore: @unchecked Sendable {
    static let shared = HistoryStore()

    private let queue: DispatchQueue
    private var db: OpaquePointer?
    private var generation = UUID()
    private let folder: URL
    private let file: URL
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(folder: base.appendingPathComponent("History", isDirectory: true))
    }

    init(folder: URL, queue: DispatchQueue = DispatchQueue(label: "nz.zheha.poki.history-store", qos: .utility)) {
        self.queue = queue
        self.folder = folder
        file = folder.appendingPathComponent("history.sqlite")
    }

    // MARK: Opening

    /// Opens the database when it is not open. Fails while the phone is locked, and is tried again
    /// at the next call.
    private func open() -> Bool {
        if db != nil { return true }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var marked = folder
        try? marked.setResourceValues(values)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_FILEPROTECTION_COMPLETE
        guard sqlite3_open_v2(file.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        let schema = """
        CREATE TABLE IF NOT EXISTS entries (id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, app TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS entries_at ON entries (at);
        CREATE TABLE IF NOT EXISTS record (id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS record_at ON record (at);
        CREATE TABLE IF NOT EXISTS notes (start REAL PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL);
        """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return false
        }
        // The screen's tree beside its text (the owner, 2026-11-15). Fails once the column is there.
        sqlite3_exec(handle, "ALTER TABLE entries ADD COLUMN tree BLOB", nil, nil, nil)
        sqlite3_exec(handle, "ALTER TABLE entries ADD COLUMN localSample INTEGER NOT NULL DEFAULT 0", nil, nil, nil)
        db = handle
        return true
    }

    /// Closes the file, as when the phone locks: an open file stays readable under file protection.
    func close() {
        queue.async {
            if let db = self.db { sqlite3_close(db) }
            self.db = nil
        }
    }

    // MARK: Statements

    private enum Bound {
        case text(String)
        case real(Double)
        case integer(Int64)
        case blob(Data?)
    }

    @discardableResult
    private func run(_ sql: String, _ values: [Bound] = [], permit: WritePermit? = nil) -> Bool {
        guard open() else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        bind(statement, values)
        if let permit { return permit.commit { sqlite3_step(statement) == SQLITE_DONE } }
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private func bind(_ statement: OpaquePointer?, _ values: [Bound]) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .real(let number): sqlite3_bind_double(statement, index, number)
            case .integer(let number): sqlite3_bind_int64(statement, index, number)
            case .blob(let data):
                if let data, !data.isEmpty {
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), Self.transient) }
                } else {
                    sqlite3_bind_null(statement, index)
                }
            }
        }
    }

    private func rows<Row>(_ sql: String, _ values: [Bound] = [], _ make: (OpaquePointer) -> Row) -> [Row] {
        guard open() else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        bind(statement, values)
        var found: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW { found.append(make(statement)) }
        return found
    }

    private static func string(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private static func entry(_ statement: OpaquePointer) -> HistoryEntry {
        HistoryEntry(id: sqlite3_column_int64(statement, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                     app: string(statement, 2), title: string(statement, 3), text: string(statement, 4),
                     localSample: sqlite3_column_int(statement, 5) != 0)
    }

    // MARK: Writing

    final class WritePermit: Sendable {
        private let valid = OSAllocatedUnfairLock(initialState: true)
        private let deadline: ContinuousClock.Instant
        private let revision: UInt64

        init(deadline: ContinuousClock.Instant, revision: UInt64) {
            self.deadline = deadline
            self.revision = revision
        }

        func revoke() { valid.withLock { $0 = false } }

        fileprivate func commit(_ insert: () -> Bool) -> Bool {
            valid.withLock { allowed in
                allowed && ContinuousClock.now < deadline && revision == HistoryCapture.accessRevision && insert()
            }
        }
    }

    /// `tree` is the launcher's compact tree as JSON; it is kept compressed.
    func add(at: Date, app: String, title: String, text: String, tree: Data? = nil, localSample: Bool = false,
             permit: WritePermit? = nil, completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async {
            let packed = tree.flatMap { try? ($0 as NSData).compressed(using: .zlib) as Data }
            let written = self.run("INSERT INTO entries (at, app, title, text, tree, localSample) VALUES (?, ?, ?, ?, ?, ?)",
                     [.real(at.timeIntervalSince1970), .text(app), .text(title), .text(text), .blob(packed), .integer(localSample ? 1 : 0)],
                     permit: permit)
            completion?(written)
        }
    }

    /// The compact tree of one read, as JSON rows `[depth, role, label, value, x, y, width, height]`.
    func tree(entry id: Int64) async -> Data? {
        await fetch {
            let packed = self.rows("SELECT tree FROM entries WHERE id = ?", [.integer(id)]) { statement -> Data? in
                guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            }.first ?? nil
            return packed.flatMap { try? ($0 as NSData).decompressed(using: .zlib) as Data }
        }
    }

    /// How many reads keep their tree, and the trees' bytes as stored.
    func trees() async -> (count: Int, bytes: Int64) {
        await fetch {
            self.rows("SELECT COUNT(tree), COALESCE(SUM(LENGTH(tree)), 0) FROM entries") {
                (count: Int(sqlite3_column_int64($0, 0)), bytes: sqlite3_column_int64($0, 1))
            }.first ?? (0, 0)
        }
    }

    func note(_ kind: String, _ detail: String = "", at: Date = Date()) {
        queue.async {
            self.run("INSERT INTO record (at, kind, detail) VALUES (?, ?, ?)", [.real(at.timeIntervalSince1970), .text(kind), .text(detail)])
        }
    }

    /// Forgets in layers, oldest first (the owner, 2026-11-15: a time limit and a storage limit,
    /// whichever is reached first; trees go first and the top summaries last).
    ///
    /// Past `days`: a read loses its tree and its screen text and keeps only when, which app and its
    /// title, so the library still shows the time; the 10 minute notes go, the hour, day and week
    /// summaries stay. Past `summaryDays` (never less than `days`) everything goes. Over
    /// `megabytes`: the oldest trees go, then the oldest screen text with its 10 minute notes, then
    /// the oldest reads and summaries whole.
    func prune(days: Int, summaryDays: Int = 0, megabytes: Int = 200, onChange: (@Sendable () -> Void)? = nil) {
        queue.async {
            guard self.open(), let db = self.db else { return }
            let now = Date().timeIntervalSince1970
            let cut = now - Double(days) * 86_400
            let end = now - Double(max(days, summaryDays)) * 86_400
            self.run("DELETE FROM record WHERE at < ?", [.real(now - 30 * 86_400)])
            let before = sqlite3_total_changes64(db)
            defer {
                if sqlite3_total_changes64(db) != before {
                    self.generation = UUID()
                    onChange?()
                }
            }
            self.run("UPDATE entries SET tree = NULL, text = '' WHERE at < ? AND (tree IS NOT NULL OR text != '')", [.real(cut)])
            self.run("DELETE FROM notes WHERE start < ? AND start = CAST(start AS INTEGER)", [.real(cut)])
            self.run("DELETE FROM entries WHERE at < ?", [.real(end)])
            self.run("DELETE FROM notes WHERE start < ?", [.real(end)])
            let limit = Int64(megabytes) * 1_048_576
            var rounds = 0
            while self.bytesNow() > limit, rounds < 40 {
                if self.any("SELECT 1 FROM entries WHERE tree IS NOT NULL LIMIT 1") {
                    self.run("UPDATE entries SET tree = NULL WHERE id IN (SELECT id FROM entries WHERE tree IS NOT NULL ORDER BY at LIMIT 3000)")
                } else if self.any("SELECT 1 FROM entries WHERE text != '' LIMIT 1") {
                    self.run("UPDATE entries SET text = '' WHERE id IN (SELECT id FROM entries WHERE text != '' ORDER BY at LIMIT 3000)")
                    self.run("DELETE FROM notes WHERE start = CAST(start AS INTEGER) AND start < COALESCE((SELECT MIN(at) FROM entries WHERE text != ''), ?)", [.real(now)])
                } else {
                    self.run("DELETE FROM entries WHERE id IN (SELECT id FROM entries ORDER BY at LIMIT 3000)")
                    self.run("DELETE FROM notes WHERE start < COALESCE((SELECT MIN(at) FROM entries), ?) - 8 * 86400", [.real(now)])
                    if !self.any("SELECT 1 FROM entries LIMIT 1") { self.run("DELETE FROM notes") }
                }
                self.run("VACUUM")
                rounds += 1
            }
        }
    }

    /// Every app id that has a read, for `HistoryCapture.tidy`.
    func everyApp() async -> [String] {
        await fetch { self.rows("SELECT DISTINCT app FROM entries") { Self.string($0, 0) } }
    }

    /// Removes the reads of `processes`, kept before they were left out, and gives the reads of a
    /// web page's own process to `browser`, kept before a page was counted as its app.
    func tidy(processes: [String], web: [String], browser: String) {
        guard !processes.isEmpty || !web.isEmpty else { return }
        queue.async {
            self.generation = UUID()
            for app in processes { self.run("DELETE FROM entries WHERE app = ?", [.text(app)]) }
            for app in web { self.run("UPDATE entries SET app = ? WHERE app = ?", [.text(browser), .text(app)]) }
        }
    }

    private func any(_ sql: String) -> Bool {
        !rows(sql) { _ in true }.isEmpty
    }

    func delete(from start: Date, to end: Date) async {
        await perform {
            self.generation = UUID()
            self.run("DELETE FROM entries WHERE at >= ? AND at < ?", [.real(start.timeIntervalSince1970), .real(end.timeIntervalSince1970)])
            self.run("DELETE FROM notes WHERE start >= ? AND start < ?", [.real(start.timeIntervalSince1970 - 600), .real(end.timeIntervalSince1970)])
            // Notes of an hour, a day or a week (kept a fraction of a second off the whole second,
            // see BacktapeZoom.key) that hold any of the forgotten time go too.
            self.run("DELETE FROM notes WHERE start != CAST(start AS INTEGER) AND start >= ? AND start < ?", [.real(start.timeIntervalSince1970 - 8 * 86_400), .real(end.timeIntervalSince1970)])
        }
    }

    /// Reads, summaries and the observing record: nothing is left.
    func deleteEverything() async {
        await perform {
            self.generation = UUID()
            self.run("DELETE FROM entries")
            self.run("DELETE FROM notes")
            self.run("DELETE FROM record")
            self.run("VACUUM")
        }
    }

    // MARK: Notes

    func summaryGeneration() async -> UUID {
        await fetch { self.generation }
    }

    /// Deletion and the generation check share the queue, including when a model ignores cancellation.
    @discardableResult
    func keep(_ note: BacktapeNote, start: Date, generation: UUID) async -> Bool {
        await fetch {
            guard generation == self.generation else { return false }
            return self.run("INSERT OR REPLACE INTO notes (start, title, body) VALUES (?, ?, ?)", [.real(start.timeIntervalSince1970), .text(note.title), .text(note.body)])
        }
    }

    func note(start: Date) async -> BacktapeNote? {
        await fetch {
            self.rows("SELECT title, body FROM notes WHERE start = ?", [.real(start.timeIntervalSince1970)]) {
                BacktapeNote(title: Self.string($0, 0), body: Self.string($0, 1))
            }.first
        }
    }

    /// The kept notes whose blocks start in a span, oldest first, with the key each was kept under.
    func notes(from start: Date, to end: Date) async -> [(start: Double, note: BacktapeNote)] {
        await fetch {
            self.rows("SELECT start, title, body FROM notes WHERE start >= ? AND start < ? ORDER BY start", [.real(start.timeIntervalSince1970), .real(end.timeIntervalSince1970)]) {
                (start: sqlite3_column_double($0, 0), note: BacktapeNote(title: Self.string($0, 1), body: Self.string($0, 2)))
            }
        }
    }

    // MARK: Reading

    /// The newest entries with only the start of their text, for the list of blocks.
    func recent(limit: Int = 60_000) async -> [HistoryEntry] {
        await fetch {
            self.rows("SELECT id, at, app, title, substr(text, 1, 240), localSample FROM entries ORDER BY at DESC LIMIT ?", [.integer(Int64(limit))], Self.entry)
        }
    }

    /// Whole entries of one span, oldest first, for an opened block.
    func entries(from start: Date, to end: Date) async -> [HistoryEntry] {
        await fetch {
            self.rows("SELECT id, at, app, title, text, localSample FROM entries WHERE at >= ? AND at < ? ORDER BY at", [.real(start.timeIntervalSince1970), .real(end.timeIntervalSince1970)], Self.entry)
        }
    }

    /// When each read since `start` was kept and which app it was, nothing else: what Senses counts
    /// habits from (SensesMemories). No screen text or title is read.
    func sightings(since start: Date) async -> [SensesSighting] {
        await fetch {
            self.rows("SELECT at, app FROM entries WHERE at >= ? ORDER BY at", [.real(start.timeIntervalSince1970)]) {
                SensesSighting(at: Date(timeIntervalSince1970: sqlite3_column_double($0, 0)), app: Self.string($0, 1))
            }
        }
    }

    /// Apps with kept reads, the most read first.
    func apps() async -> [String] {
        await fetch {
            self.rows("SELECT app FROM entries GROUP BY app ORDER BY COUNT(*) DESC LIMIT 200") { Self.string($0, 0) }.filter { !$0.isEmpty }
        }
    }

    func records(limit: Int = 500) async -> [HistoryRecord] {
        await fetch {
            self.rows("SELECT id, at, kind, detail FROM record ORDER BY at DESC, id DESC LIMIT ?", [.integer(Int64(limit))]) {
                HistoryRecord(id: sqlite3_column_int64($0, 0), at: Date(timeIntervalSince1970: sqlite3_column_double($0, 1)), kind: Self.string($0, 2), detail: Self.string($0, 3))
            }
        }
    }

    /// Reads kept, file size, and whether clearing can remove reads, summaries or the observing record.
    func size() async -> (entries: Int, bytes: Int64, hasContent: Bool) {
        await fetch {
            let count = self.rows("SELECT COUNT(*) FROM entries") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
            let hasContent = count > 0 || self.any("SELECT 1 FROM notes UNION ALL SELECT 1 FROM record LIMIT 1")
            return (count, self.bytesNow(), hasContent)
        }
    }

    /// Whether Screen History keeps anything: reads or summaries. Nil while the file cannot be read, as
    /// while the phone is locked, or when the question cannot be asked of it.
    func holdsAnything() -> Bool? {
        queue.sync {
            guard open() else { return nil }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT 1 FROM entries UNION ALL SELECT 1 FROM notes LIMIT 1", -1, &statement, nil) == SQLITE_OK,
                  let statement else { return nil }
            defer { sqlite3_finalize(statement) }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: return nil
            }
        }
    }

    private func bytesNow() -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func perform(_ work: @escaping () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                work()
                done.resume()
            }
        }
    }

    private func fetch<Value>(_ work: @escaping () -> Value) async -> Value {
        await withCheckedContinuation { (done: CheckedContinuation<Value, Never>) in
            queue.async { done.resume(returning: work()) }
        }
    }

    static let agentSource = ScreenHistorySource(
        isEnabled: { HistoryCapture.agentQueryAllowed },
        accessRevision: { HistoryCapture.accessRevision },
        unavailableMessage: { HistoryCapture.agentQueryUnavailableMessage },
        entries: { start, end in
            let raw = await HistoryStore.shared.entries(from: start, to: end)
            return await MainActor.run {
                let capture = HistoryCapture.shared
                return raw.compactMap { entry in
                    guard capture.keeps(entry.app),
                          entry.app.caseInsensitiveCompare("com.apple.springboard") != .orderedSame,
                          !HistoryCapture.overlays.contains(where: { $0.caseInsensitiveCompare(entry.app) == .orderedSame }) else {
                        return nil
                    }
                    let known = KnownApps.find(entry.app)
                    let extraAliases = entry.app.caseInsensitiveCompare("com.atebits.Tweetie2") == .orderedSame ? ["Twitter", "推特"] : []
                    let aliases = (known?.names ?? []) + (known?.ids ?? []) + extraAliases
                    return ScreenHistoryEntry(
                        at: entry.at,
                        app: agentAppName(entry.app),
                        bundleID: entry.app,
                        appAliases: aliases,
                        title: entry.title,
                        text: entry.text
                    )
                }
            }
        },
        // Every answer goes through the check on this iPhone first (SensesContext.checkOutside).
        check: { answer, arguments in await SensesContext.checkOutside(answer, arguments: arguments) }
    )

    @MainActor
    private static func agentAppName(_ bundleID: String) -> String {
        if let service = BacktapeApps.service(bundleID) {
            return AppLocalization.bundle.localizedString(forKey: service.name, value: service.name, table: nil)
        }
        if let known = AppIconStore.name(bundleID) {
            return known
        }
        if let installed = installedAppName(bundleID) {
            return installed
        }
        return humanizedBundleName(bundleID)
    }

    private static func installedAppName(_ bundleID: String) -> String? {
        guard let proxyClass = NSClassFromString("LSApplicationProxy") as? NSObject.Type else { return nil }
        let factory = NSSelectorFromString("applicationProxyForIdentifier:")
        let nameSelector = NSSelectorFromString("localizedName")
        guard proxyClass.responds(to: factory),
              let proxy = proxyClass.perform(factory, with: bundleID)?.takeUnretainedValue() as? NSObject,
              proxy.responds(to: nameSelector),
              let raw = proxy.perform(nameSelector)?.takeUnretainedValue() as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare(bundleID) != .orderedSame else { return nil }
        return trimmed
    }

    private static func humanizedBundleName(_ bundleID: String) -> String {
        let generic: Set<String> = ["ios", "iphone", "ipad", "mobile", "app", "client"]
        let segments = bundleID.split(separator: ".").map(String.init)
        guard segments.count >= 2 else { return bundleID }
        let chosen = segments.dropFirst().reversed().first(where: { !generic.contains($0.lowercased()) }) ?? segments.last ?? bundleID
        let spaced = chosen.replacingOccurrences(of: "-", with: " ")
        guard let first = spaced.first else { return bundleID }
        return first.uppercased() + spaced.dropFirst()
    }
}
