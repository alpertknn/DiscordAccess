import Dispatch
import Foundation

/// One DiscordAccess session (design 7.1-7.3; Windows `Controller`). A controller connects once; connecting again takes
/// a new one. Connecting takes these steps, and undoes what it did if one fails:
/// 1. Discord.app is found and verified, and must be closed; changes an earlier session left are undone.
/// 2. Discord's data folder must be readable (Full Disk Access).
/// 3. The hook and the engine image are verified, engines a crashed session left are stopped, and the DNS candidate is
///    selected (`DnsSelection`); its gate admits Discord's executables started from now on.
/// 4. The update bridge starts in front of the gate.
/// 5. Discord must still be closed; the profile gets the session wrapper and its update settings point at the bridge.
///
/// An engine that exits, or a gate or bridge that closes itself, ends the session as disconnecting does. Discord.app is
/// watched meanwhile, and so is the host version its launcher starts next: Discord's self-update reopens Discord without
/// the session, and the session follows it (`followUpdate`). Disconnecting undoes the profile changes if Discord is
/// closed (within a second); otherwise their journal stays for the next start or `--restore` (SES-E01). Operations run
/// one at a time; disconnecting first ends a check or download under way.
public final class SessionController {
    public struct Settings {
        /// The engine (`sing-box`) and the attachment download hook both platforms share.
        public var engine: String
        public var hook: String
        public var dns: DnsOptions
        public var discordPath: String?
        public var profile: String
        public var state: String
        public var downloads: String

        public init(engine: String, hook: String, dns: DnsOptions = .automatic, discordPath: String? = nil, profile: String = DiscordProfile.standardRoot,
                    state: String = StateStore.standardRoot, downloads: String = AttachmentDownloader.standardRoot) {
            self.engine = engine
            self.hook = hook
            self.dns = dns
            self.discordPath = discordPath
            self.profile = profile
            self.state = state
            self.downloads = downloads
        }
    }

    /// What the session asks of the system about Discord; tests stand in for Discord here.
    struct System {
        var locate: (String?) throws -> DiscordInstallation = { try DiscordInstallation.locate(path: $0) }
        var running: (DiscordInstallation) throws -> Bool = { try !$0.runningProcesses().isEmpty }
        var launch: (DiscordInstallation, [String]) throws -> Void = { installation, arguments in
            guard Launcher.open(["-a", installation.bundle, "--args"] + arguments) else { throw KitError.discordLaunchFailed() }
        }
        /// Whether any Discord runs, before an installation is known.
        var anyRunning: () throws -> Bool = { try !DiscordInstallation.runningProcesses(bundle: nil).isEmpty }
        /// This user's main processes of `installation` (its host's `Contents/MacOS/Discord`): the Discord that reopened
        /// after an update, not a helper still exiting or another Discord.app.
        var mainProcesses: (DiscordInstallation) throws -> [pid_t] = { try System.mainProcesses(of: $0) }
        /// Asks Discord to quit: SIGTERM to its main processes, which Electron takes as Quit (Cmd+Q).
        var quit: (DiscordInstallation) throws -> Void = { installation in
            for pid in try System.mainProcesses(of: installation) { kill(pid, SIGTERM) }
        }

        static func mainProcesses(of installation: DiscordInstallation) throws -> [pid_t] {
            let main = installation.host + "/Contents/MacOS/Discord"
            return try installation.runningProcesses().filter { ProcessInspector.record(for: $0)?.path == main }
        }
    }

    public static let readyMessage = "Connection ready. Open Discord from its own icon (Dock, Launchpad, Spotlight) or with A + Enter."
    /// How long disconnecting waits for Discord to close before it leaves the profile changes to their journal.
    static let exitWait: TimeInterval = 1
    /// How long following an update waits for the swapped Discord.app to verify, for ShipIt to reopen Discord, and for
    /// that Discord to quit (tests shorten them).
    var updateWaits = (verify: TimeInterval(60), relaunch: TimeInterval(10), quit: TimeInterval(15))

    private let settings: Settings
    private let system: System
    private let log: (String) -> Void
    private let changed: (Bool, String) -> Void
    private let operations = NSLock()
    /// Canceled when the session ends: it ends a connection, check or download under way.
    private let lifetime = Cancellation()
    private var installation: DiscordInstallation?
    private var admission: PeerAdmission?
    private var connection: DnsConnection?
    private var bridge: UpdateBridge?
    private var changes: DiscordProfileChanges?
    /// The wrapper written at connect; an updated Discord gets the same one.
    private var wrapper: SessionWrapper?
    private var engineWatch: DispatchSourceProcess?
    private var updateWatch: UpdateWatch?
    /// The host version the session dealt with last, adopted or left alone: the launcher naming it again is no update.
    private var handledVersion: String?
    /// Whether a follow-up runs; it watches again when it ends.
    private var following = false
    private let flags = NSLock()
    private var activeFlag = false
    private var unreapedFlag = false
    /// Set only under `operations`; read from anywhere through its own lock, so readers never wait for an operation.
    private var active: Bool {
        get {
            flags.lock()
            defer { flags.unlock() }
            return activeFlag
        }
        set {
            flags.lock()
            activeFlag = newValue
            flags.unlock()
        }
    }

    /// `log` gets the session's detailed lines, the gate's and the bridge's diagnostics among them; `changed` whether the
    /// session is active, with a short state message. Both are called from the session's threads, `changed` while an
    /// operation runs: neither may block or call the controller.
    public convenience init(settings: Settings, log: @escaping (String) -> Void, changed: @escaping (Bool, String) -> Void) {
        var system = System()
        system.locate = { try DiscordInstallation.locate(path: $0, profile: settings.profile) }
        self.init(settings: settings, system: system, log: log, changed: changed)
    }

    init(settings: Settings, system: System, log: @escaping (String) -> Void, changed: @escaping (Bool, String) -> Void) {
        self.settings = settings
        self.system = system
        self.log = log
        self.changed = changed
    }

    /// `--restore` (Windows `--restore`): undoes an earlier session's profile changes while Discord is closed; true when
    /// there was something to undo. The caller must hold the `SessionLock`.
    public static func restore(profile: String = DiscordProfile.standardRoot, state: String = StateStore.standardRoot) throws -> Bool {
        try restore(profile: profile, state: state, running: { try !DiscordInstallation.runningProcesses(bundle: nil).isEmpty })
    }

    static func restore(profile: String, state: String, running: () throws -> Bool) throws -> Bool {
        guard try DiscordProfileChanges.hasPendingRecovery(state: state) else { return false }
        guard try !running() else { throw KitError.discordRunningDuringRestore() }
        return try DiscordProfileChanges.recover(state: state, profile: profile)
    }

    public func connect() throws {
        operations.lock()
        defer { operations.unlock() }
        guard !active else { return }
        changed(false, "Connecting")
        log("DiscordAccess: preparing the connection.")
        do {
            try connectCore()
            active = true
            changed(true, "Connection ready; Discord can be opened from its own icon.")
        } catch {
            do {
                try disconnectCore()
            } catch {
                log("Undoing the failed start did not finish; the recovery record was kept.")
            }
            changed(false, "Could not connect")
            throw error
        }
    }

    /// Whether the session is active; it never waits for an operation under way.
    public var isActive: Bool {
        active
    }

    /// Whether an engine of this session could not be reaped (DNS-E03), even if disconnecting reported SES-E01 first: no
    /// other session may start an engine then (Windows `DnsConnection.Dispose`).
    public var hasUnreapedEngine: Bool {
        flags.lock()
        defer { flags.unlock() }
        return unreapedFlag
    }

    /// Whether Discord runs; a process list that cannot be read counts as running, so it never permits an open
    /// (Windows `InstalledClientRunning` for the startup launch).
    public func discordRunning() -> Bool {
        (try? system.anyRunning()) ?? true
    }

    /// Ends a connection, check or download under way, from another thread (an interrupt in the terminal); the session
    /// can then only disconnect.
    public func cancel() {
        lifetime.cancel()
    }

    /// Opens Discord with the session's proxy as arguments ("Open Discord"); Discord's own icon works as well (design 7.2).
    /// Discord's signature is checked again without holding up other operations, as it can take seconds; the session must
    /// still be the same one when Discord is opened.
    public func openDiscord() throws -> String {
        operations.lock()
        guard active, let observed = connection, let installation else {
            operations.unlock()
            throw KitError.sessionNotReady()
        }
        operations.unlock()
        try lifetime.check()
        // Discord may have updated itself since; that version's profile has no wrapper yet.
        guard let current = try? system.locate(installation.bundle) else { throw KitError.discordChanged() }
        operations.lock()
        defer { operations.unlock() }
        // The session may have followed an update meanwhile (`followUpdate`); the version it applies to now counts.
        guard active, connection === observed, let prepared = self.installation else { throw KitError.sessionNotReady() }
        try lifetime.check()
        if try system.running(current) { return "Discord is already open; it was not opened again." }
        if current != prepared {
            // A session that moved during the signature check makes this version stale; another click locates the new one.
            guard prepared == installation else { throw KitError.sessionNotReady() }
            try adopt(current)
            // The host may have moved to a folder that is not watched yet.
            if !following { watchForUpdate() }
        }
        try system.launch(current, proxyArguments(observed))
        return "Sent the request to open the official Discord."
    }

    /// Discord's self-update (ShipIt) replaces Discord.app and reopens Discord without the session: no proxy argument,
    /// and no wrapper in the new version's profile. With a launcher, the new host is installed beside the running one and
    /// starts when that one quits, so the session waits for it to quit. Once the new version verifies, that Discord is
    /// asked to quit, the profile changes move to the new version and Discord is opened as Open Discord does. A Discord
    /// that does not return is only adopted, never opened uninvited; one that does not quit is left alone. The waits run
    /// without `operations`, so disconnecting is not held up; the session is checked again before anything changes.
    private func followUpdate() {
        // Its own thread, as the lifecycle runs its operations: the waits can block for over a minute, too long for a
        // thread of the global pool.
        let thread = Thread { [weak self] in self?.followUpdateCore() }
        thread.name = "DiscordAccess update follow-up"
        thread.start()
    }

    private func followUpdateCore() {
        operations.lock()
        guard active, !following, let observed = connection, let installation else {
            operations.unlock()
            return
        }
        following = true
        operations.unlock()
        // ShipIt is still swapping the bundle when the watch fires; the signature check fails until it is complete.
        guard var current = verified(installation) else { return }
        if current.host != installation.host, (try? system.mainProcesses(installation))?.isEmpty != true {
            log("Discord installed " + current.version + "; the session follows it once the open Discord quits.")
            guard wait(.infinity, every: 1, for: { (try? system.mainProcesses(installation))?.isEmpty == true ? () : nil }) != nil else { return }
            // The launcher may have been swapped, or a newer host installed, since.
            guard let latest = verified(installation) else { return }
            current = latest
        }
        log("Discord was updated to " + current.version + "; the session follows it.")
        // Discord reopens right after the update; that Discord runs without the session.
        // ponytail: fixed relaunch wait; a Discord that reopens later runs without the session until Open Discord.
        var reopen = false
        if wait(updateWaits.relaunch, for: { (try? system.mainProcesses(current))?.isEmpty == false ? () : nil }) != nil {
            // Unless Open Discord moved the session meanwhile: that Discord came through it.
            operations.lock()
            let applied = self.installation == current
            operations.unlock()
            if applied {
                finish("Open Discord already applied the update.")
                return
            }
            do {
                try system.quit(current)
            } catch {
                finish(ConsoleSession.message(error))
                return
            }
            guard wait(updateWaits.quit, for: { (try? system.mainProcesses(current))?.isEmpty == true ? () : nil }) != nil else {
                finish("The updated Discord did not quit; quit it yourself (Cmd+Q), then choose Open Discord.")
                return
            }
            reopen = true
        }
        operations.lock()
        defer { operations.unlock() }
        following = false
        guard active, connection === observed else { return }
        do {
            // Open Discord may have moved the session meanwhile.
            if self.installation != current { try adopt(current) }
            if reopen, try !system.running(current) {
                try system.launch(current, proxyArguments(observed))
                log("Sent the request to open the official Discord.")
            }
        } catch let error as KitError where error == KitError.discordRunning() {
            // A Discord opened meanwhile (its own icon) keeps the profile as it is.
            log("Discord is open without the connection; quit it (Cmd+Q), then choose Open Discord.")
        } catch {
            log(ConsoleSession.message(error))
        }
        if active { watchForUpdate() }
    }

    /// The installation once it verifies as another one than `installation`; otherwise the follow-up is over. Either way
    /// the version found counts as handled, or, when nothing verified, the one the launcher names.
    private func verified(_ installation: DiscordInstallation) -> DiscordInstallation? {
        let found = wait(updateWaits.verify, every: 2, for: { try? system.locate(installation.bundle) })
        let version = found?.version ?? (try? DiscordInstallation.nextVersion(profile: settings.profile))
        operations.lock()
        handledVersion = version ?? handledVersion
        operations.unlock()
        guard let current = found else {
            finish("Discord.app changed but could not be verified; the session keeps version " + installation.version + ".")
            return nil
        }
        guard current != installation else {
            finish("Discord.app changed; the version is still " + current.version + ".")
            return nil
        }
        return current
    }

    /// Ends a follow-up that changed nothing: the watch comes back first, then the reason is logged, so the line means
    /// the watch is back. A canceled session (disconnecting) gets neither; its waits ended early, not by their time.
    private func finish(_ message: String) {
        guard !lifetime.isCanceled else { return }
        rearm()
        log(message)
    }

    /// Watches for an update again once the follow-up is over, unless the session ended meanwhile.
    private func rearm() {
        operations.lock()
        defer { operations.unlock() }
        following = false
        if active { watchForUpdate() }
    }

    /// Polls `probe` every `interval` seconds for `seconds` at most; nil when it never answered, or once the session was
    /// canceled. Each `running` probe reads every process of the user, so the poll is no faster than it needs to be.
    private func wait<Value>(_ seconds: TimeInterval, every interval: TimeInterval = 0.25, for probe: () -> Value?) -> Value? {
        let deadline = Date().addingTimeInterval(seconds)
        while !lifetime.isCanceled {
            if let value = probe() { return value }
            guard Date() < deadline else { return nil }
            usleep(useconds_t(interval * 1_000_000))
        }
        return nil
    }

    private func proxyArguments(_ connection: DnsConnection) -> [String] {
        ["--proxy-server=" + proxy(connection), "--proxy-bypass-list=127.0.0.1;localhost", "--disable-quic"]
    }

    /// Moves the profile changes to the version Discord updated itself to (its old `app-<version>` folder is usually
    /// gone by then). Must be called with `operations` held; Discord must be closed (DSC-E05 otherwise, and nothing
    /// changes). A move that fails ends the session, so a half-moved profile never looks ready; connecting again starts
    /// clean.
    private func adopt(_ updated: DiscordInstallation) throws {
        guard let bridge, let wrapper else { throw KitError.sessionNotReady() }
        guard try !system.running(updated) else { throw KitError.discordRunning() }
        do {
            try changes?.restore()
            changes = nil
            let next = try DiscordProfileChanges.prepare(profile: settings.profile, version: updated.version, state: settings.state, wrapper: wrapper)
            changes = next
            try next.configure(legacy: bridge.legacyEndpoint, modern: bridge.newEndpoint)
            if updated.host != installation?.host {
                do {
                    try admission?.approve(updated.approvedExecutables)
                } catch is PeerAdmission.ConfigurationError {
                    throw KitError.discordUnverified(updated.host)
                }
            }
        } catch {
            do {
                try disconnectCore()
            } catch {
                log(ConsoleSession.message(error))
            }
            changed(false, "Discord was updated, but the connection could not follow it; connect again.")
            throw error
        }
        installation = updated
        handledVersion = updated.version
        log("Discord was updated to " + updated.version + "; the session now applies to that version.")
    }

    /// The HTTPS checks go to the log, the Gateway HELLO check is the result (Windows `DiagnoseAsync`).
    public func diagnose() throws -> String {
        operations.lock()
        defer { operations.unlock() }
        guard active, let connection, connection.engine.isRunning else { return "The connection is not open." }
        log(try ConnectivityProbe.check(proxyPort: connection.gate.port, cancel: lifetime))
        return try GatewayHello.check(proxyPort: connection.gate.port, cancel: lifetime)
    }

    /// Downloads an attachment by its link through the gate and returns the saved file's path; disconnecting ends it.
    public func download(_ link: String) throws -> String {
        operations.lock()
        guard active, let connection else {
            operations.unlock()
            throw AttachmentDownloadFailure(message: "Open the connection with DiscordAccess before downloading a file.")
        }
        let port = connection.gate.port
        operations.unlock()
        return try AttachmentDownloader.download(link, root: settings.downloads, proxyPort: port, cancel: lifetime)
    }

    public func disconnect() throws {
        lifetime.cancel()
        operations.lock()
        defer { operations.unlock() }
        try disconnectCore()
        changed(false, "Disconnected")
    }

    /// The engine's process ID, for tests.
    var enginePID: pid_t? {
        connection?.engine.pid
    }

    /// The executables the gate admits, for tests.
    var approvedPaths: Set<String>? {
        admission?.approvedPaths
    }

    private func connectCore() throws {
        try lifetime.check()
        let installation = try system.locate(settings.discordPath)
        guard try !system.running(installation) else { throw KitError.discordRunning() }
        self.installation = installation
        if try DiscordProfileChanges.recover(state: settings.state, profile: settings.profile) {
            log("Restored the temporary Discord settings of the previous session.")
        }
        switch DiscordProfile.access(root: settings.profile) {
        case .denied: throw KitError.profileAccessDenied()
        case .missing: throw KitError.profileMissingModule()
        case .granted: break
        }
        let hook = try SessionWrapper.loadHook(path: settings.hook)
        let image = try EngineImage.verify(path: settings.engine)
        if !EngineProcess.terminateOrphans(enginePath: image.path).isEmpty { log("Stopped a connection engine left by a previous session.") }
        let admission: PeerAdmission
        do {
            admission = try PeerAdmission(approved: installation.approvedExecutables, readyTime: Date())
        } catch is PeerAdmission.ConfigurationError {
            throw KitError.discordUnverified(installation.host)
        }
        self.admission = admission
        log("DNS: " + settings.dns.description)
        let selected = try DnsSelection.select(settings.dns, open: { [log] provider, cancel in
            try DnsConnection.open(provider: provider, image: image, admission: admission, trace: log, cancel: cancel)
        }, log: log, cancel: lifetime)
        guard let connection = selected as? DnsConnection else {
            try selected.close()
            throw KitError.engineStartFailed()
        }
        self.connection = connection
        // The handlers hold the session weakly; the session holds the gate, the bridge and the watch.
        connection.onGateFault = { [weak self, weak connection] in
            if let connection { self?.backendFailed(connection) }
        }
        watch(connection)
        // A gate that failed before its handler was in place reported it to no one (design 8).
        guard connection.gate.isAccepting else { throw KitError.engineStopped() }
        let bridge = try UpdateBridge(proxyPort: connection.gate.port, admission: admission, log: log, faulted: { [weak self, weak connection] in
            if let connection { self?.backendFailed(connection) }
        })
        self.bridge = bridge
        bridge.start()
        try lifetime.check()
        guard try !system.running(installation) else { throw KitError.discordOpenedDuringPreparation() }
        let wrapper = try SessionWrapper(proxy: proxy(connection), hook: hook, downloadLog: DiscordProfile.downloadLog(root: settings.profile))
        self.wrapper = wrapper
        let changes = try DiscordProfileChanges.prepare(profile: settings.profile, version: installation.version, state: settings.state, wrapper: wrapper)
        self.changes = changes
        try changes.configure(legacy: bridge.legacyEndpoint, modern: bridge.newEndpoint)
        guard connection.engine.isRunning, connection.gate.isAccepting else { throw KitError.engineStopped() }
        handledVersion = installation.version
        watchForUpdate()
    }

    /// Discord's self-update replaces Discord.app (ShipIt), or installs a new host for its launcher, and reopens Discord
    /// without the session. Either is noticed here, once, and `followUpdate` watches again when it is done. Must be called
    /// with `operations` held.
    private func watchForUpdate() {
        updateWatch?.cancel()
        updateWatch = nil
        guard let installation else { return }
        let watch = UpdateWatch { [weak self] in self?.followUpdate() }
        updateWatch = watch
        // A swap renames or deletes the bundle; writes inside it (a Finder .DS_Store) are not an update.
        var watched = watch.add(installation.bundle, events: [.delete, .rename, .revoke]) { true }
        if installation.host != installation.bundle {
            // The updater swaps the state file inside this folder, also without naming another version. It may have done
            // so before the watch began, so the first look is taken at once.
            let namesAnother = { [profile = settings.profile, handledVersion] in
                guard let next = try? DiscordInstallation.nextVersion(profile: profile) else { return false }
                return next != handledVersion
            }
            watched = watch.add(DiscordInstallation.installState(profile: settings.profile), events: .write, isUpdate: namesAnother) && watched
            watch.check(namesAnother)
        }
        if !watched { log("Discord.app cannot be watched; after Discord updates itself, quit it and choose Open Discord.") }
    }

    private func proxy(_ connection: DnsConnection) -> String {
        "http://127.0.0.1:" + String(connection.gate.port)
    }

    /// The engine exiting ends the session (Windows `Engine.Exited`). An engine that exited before the watch began is
    /// reported as well: the process is gone by then, and Dispatch reports a process it cannot find as exited.
    private func watch(_ connection: DnsConnection) {
        let source = DispatchSource.makeProcessSource(identifier: connection.engine.pid, eventMask: .exit, queue: .global())
        source.setEventHandler { [weak self, weak connection] in
            if let connection { self?.backendFailed(connection) }
        }
        engineWatch = source
        source.resume()
    }

    /// Ends the session after its engine exited, or its gate or bridge closed itself (Windows `BackendFailed`): the gate
    /// and the engine stop at once, the rest as disconnecting does once no other operation runs.
    private func backendFailed(_ observed: DnsConnection) {
        DispatchQueue.global().async { [weak self] in
            observed.gate.close()
            observed.engine.stop()
            guard let self else { return }
            self.operations.lock()
            defer { self.operations.unlock() }
            guard self.connection === observed else { return }
            do {
                try self.disconnectCore()
            } catch {
                self.log(ConsoleSession.message(error))
            }
            self.changed(false, "The connection engine stopped; the connection was closed.")
        }
    }

    /// Must be called with `operations` held. The profile changes stay (SES-E01) while Discord runs: one of its processes
    /// the gate admitted, or any process of a Discord.app within `exitWait`, or when the process list cannot be read.
    private func disconnectCore() throws {
        active = false
        lifetime.cancel()
        engineWatch?.cancel()
        engineWatch = nil
        updateWatch?.cancel()
        updateWatch = nil
        var deferred = false
        if let changes, let installation {
            if admission?.anyAdmittedRunning == true || !waitForExit(installation) {
                deferred = true
            } else {
                do {
                    try changes.restore()
                    self.changes = nil
                } catch {
                    deferred = true
                    log("Discord's settings could not be restored; the recovery record was kept.")
                }
            }
        }
        // A journal also stays when an earlier session's could not be undone (Windows `HasPendingRecovery`).
        if (try? DiscordProfileChanges.hasPendingRecovery(state: settings.state)) != false { deferred = true }
        bridge?.close()
        bridge = nil
        var failure: Error?
        if let connection {
            do {
                try connection.close()
            } catch {
                failure = error
                flags.lock()
                unreapedFlag = true
                flags.unlock()
            }
        }
        connection = nil
        admission?.close()
        admission = nil
        if deferred {
            if let failure { log(ConsoleSession.message(failure)) }
            throw KitError.sessionRestoreDeferred()
        }
        if let failure { throw failure }
    }

    /// Whether Discord is closed, or closes within `exitWait`; a process list that cannot be read counts as open.
    private func waitForExit(_ installation: DiscordInstallation) -> Bool {
        let deadline = Date().addingTimeInterval(Self.exitWait)
        while true {
            if (try? system.running(installation)) == false { return true }
            guard Date() < deadline else { return false }
            usleep(50_000)
        }
    }
}

/// Watches files for an update of Discord and reports it once. The sources share a serial queue, so that two of them
/// changing together still report one update.
private final class UpdateWatch {
    private let queue = DispatchQueue(label: "DiscordAccess update watch")
    private let changed: () -> Void
    /// Read and written on `queue`.
    private var sources: [DispatchSourceFileSystemObject] = []
    private var ended = false

    init(changed: @escaping () -> Void) {
        self.changed = changed
    }

    /// Reports an event at `path` that `isUpdate` confirms; false when the path cannot be opened.
    func add(_ path: String, events: DispatchSource.FileSystemEvent, isUpdate: @escaping () -> Bool) -> Bool {
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in self?.report(if: isUpdate) }
        source.setCancelHandler { close(descriptor) }
        queue.sync { sources.append(source) }
        source.resume()
        return true
    }

    /// Reports an update that `isUpdate` already finds, without an event.
    func check(_ isUpdate: @escaping () -> Bool) {
        queue.async { [weak self] in self?.report(if: isUpdate) }
    }

    func cancel() {
        queue.async { self.end() }
    }

    private func report(if isUpdate: () -> Bool) {
        guard !ended, isUpdate() else { return }
        end()
        changed()
    }

    private func end() {
        ended = true
        sources.forEach { $0.cancel() }
        sources = []
    }
}
