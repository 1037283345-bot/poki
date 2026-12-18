import Foundation

/// A copy of the owner's settings in the Keychain, so they survive an update, a reinstall or a
/// sideloading tool that re-signs the app with a fresh container (UserDefaults lives in the container;
/// Keychain items outlive it). At launch, any setting missing from UserDefaults is put back from the
/// copy; while Poki runs, every change to a setting rewrites the copy. Development switches (`poki…`
/// launch arguments) are never kept.
enum SettingsVault {
    private static let account = "settings.v1"
    private static let containerRestoredKey = "settingsVault.containerRestored"
    /// The settings kept: exact keys and prefixes.
    private static let keys: Set<String> = ["setup", "relayAddress", "relayEnabled", "voiceBridge", "wantsOn", "automationPath", "chatEngine", "appearance", AppLocalization.key, AppInterfaceSize.defaultsKey, WhatsNew.seenVersionKey, ComposerSettingsView.modelKey, FieldDictation.buttonKey, FieldDictation.buttonSettledKey]
    private static let prefixes = ["chat.", "voice.", "models.", "idleStopSeconds"]

    private static func kept(_ key: String) -> Bool { key == ActivityController.capturePermissionKey || keys.contains(key) || prefixes.contains { key.hasPrefix($0) } }

    /// Fast launch entry: restores synchronously only on a fresh container (first install or re-sign),
    /// and syncs backups asynchronously on subsequent launches to keep Keychain XPC off the main thread.
    /// If reading or decoding the Keychain backup fails, the container stays unmarked so local settings
    /// and the existing backup are preserved and later launches retry restoration.
    static func restoreAtLaunch(
        defaults: UserDefaults = .standard,
        read: @escaping @Sendable () throws -> Data? = { try Keychain.read(account) },
        write: @escaping @Sendable (Data) throws -> Void = { try Keychain.write($0, account: account) }
    ) {
        if !defaults.bool(forKey: containerRestoredKey) {
            if restore(defaults: defaults, read: read, write: write) {
                defaults.set(true, forKey: containerRestoredKey)
            }
        } else {
            nonisolated(unsafe) let targetDefaults = defaults
            ioQueue.async {
                save(defaults: targetDefaults, read: read, write: write)
            }
        }
    }

    /// Restores missing settings, then backs up any values that exist only on this installation.
    @discardableResult
    static func restore() -> Bool {
        restore(defaults: .standard, read: { try Keychain.read(account) },
                write: { try Keychain.write($0, account: account) })
    }

    @discardableResult
    static func restore(defaults: UserDefaults, read: () throws -> Data?, write: ((Data) throws -> Void)? = nil) -> Bool {
        let data: Data?
        do { data = try read() } catch { return false }
        guard let saved = decodeSettings(in: data) else { return false }
        var restored = 0
        for (key, value) in saved where kept(key) && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
            restored += 1
        }
        if let write { save(ifChangedFrom: saved, defaults: defaults, write: write) }
        if restored > 0 { NSLog("Poki: restored %d settings from the Keychain", restored) }
        return true
    }

    /// The current kept settings, written to the Keychain.
    static func save() {
        save(defaults: .standard, read: { try Keychain.read(account) },
             write: { try Keychain.write($0, account: account) })
    }

    static func save(defaults: UserDefaults, read: () throws -> Data?, write: (Data) throws -> Void) {
        let data: Data?
        do { data = try read() } catch { return }
        guard let saved = decodeSettings(in: data) else { return }
        save(ifChangedFrom: saved, defaults: defaults, write: write)
    }

    /// Returns `[:]` when no backup exists yet, the decoded dictionary for valid plist bytes, or
    /// `nil` if non-empty backup bytes cannot be decoded (so callers never overwrite unreadable data).
    private static func decodeSettings(in data: Data?) -> [String: Any]? {
        guard let data else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    private static func save(ifChangedFrom saved: [String: Any], defaults: UserDefaults, write: (Data) throws -> Void) {
        let settings = defaults.dictionaryRepresentation().filter { kept($0.key) }
        guard !settings.isEmpty, !NSDictionary(dictionary: saved).isEqual(to: settings),
              let data = try? PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0) else { return }
        try? write(data)
    }

    private static let ioQueue = DispatchQueue(label: "nz.zheha.poki.settings-vault", qos: .utility)
    nonisolated(unsafe) private static var observer: NSObjectProtocol?
    nonisolated(unsafe) private static var pending: DispatchWorkItem?

    /// Saves a second after the last change to UserDefaults on a serial background queue.
    /// If launch restoration has not yet succeeded, retries `restore` before mirroring so partial
    /// local defaults never overwrite an unrestored Keychain backup.
    static func watch() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
            ioQueue.async {
                pending?.cancel()
                let work = DispatchWorkItem {
                    if !UserDefaults.standard.bool(forKey: containerRestoredKey) {
                        if restore() {
                            UserDefaults.standard.set(true, forKey: containerRestoredKey)
                        }
                    } else {
                        save()
                    }
                }
                pending = work
                ioQueue.asyncAfter(deadline: .now() + 1, execute: work)
            }
        }
    }
}
