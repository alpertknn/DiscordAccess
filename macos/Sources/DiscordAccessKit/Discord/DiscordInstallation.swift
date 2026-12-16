import Darwin
import Foundation
import Security

/// The official Discord (Stable) app of the session (Windows `DiscordInstallation`; design 8, "Discord installation"): a
/// `Discord.app` on a local volume whose path holds no link, with Discord's bundle identifier and executable, the stable
/// release channel, and a valid signature by Discord's Developer ID (`DiscordApplication.requirement`), its nested code
/// and every architecture included.
///
/// Since Discord 0.0.424 that app is only a launcher. Discord itself, the host, is a second `Discord.app` in the data
/// folder (`app-<version>/Discord.app`); the launcher runs the version `install-state/app.toml` names. The host must pass
/// the same checks. An older Discord.app is its own host.
public struct DiscordInstallation: Equatable, Sendable {
    static let bundleIdentifier = "com.hnc.Discord"
    static let maxMetadataBytes = 1_048_576

    /// The real path, in the form processes report (`/Applications/...`, never `/System/Volumes/Data/...`).
    public let bundle: String
    /// The bundle Discord's processes run from: `bundle` itself, or the one its launcher starts.
    public let host: String
    /// The host version (`build_info.json`), as in the profile's `app-<version>` folder.
    public let version: String

    init(bundle: String, host: String? = nil, version: String) {
        self.bundle = bundle
        self.host = host ?? bundle
        self.version = version
    }

    /// `/Applications/Discord.app` and `~/Applications/Discord.app`.
    public static var standardLocations: [String] {
        ["/Applications/Discord.app", DiscordProfile.home() + "/Applications/Discord.app"]
    }

    /// The installation at `path`, or the one standard location that holds one; more than one is not chosen between.
    /// `profile` is Discord's data folder, where a launcher's host is.
    public static func locate(path: String? = nil, candidates: [String] = standardLocations,
                              profile: String = DiscordProfile.standardRoot) throws -> DiscordInstallation {
        if let path { return try verify(bundle: path, profile: profile) }
        var status = stat()
        let found = try candidates.filter { lstat($0, &status) == 0 }.map { try verify(bundle: $0, profile: profile) }
        guard found.count <= 1 else { throw KitError.discordAmbiguous() }
        guard let installation = found.first else { throw KitError.discordNotFound() }
        return installation
    }

    public static func verify(bundle path: String, profile: String = DiscordProfile.standardRoot) throws -> DiscordInstallation {
        try verify(bundle: path, profile: profile, signed: signed)
    }

    /// Each signature is checked first, so that only Discord's own files are read afterwards. Without access to the data
    /// folder a launcher's host cannot be found (PRF-E04); one that is not there yet is DSC-E09.
    static func verify(bundle path: String, profile: String, signed: (String) -> Bool) throws -> DiscordInstallation {
        let bundle = try processPath(path)
        guard signed(bundle), isDiscord(bundle) else { throw KitError.discordUnverified(path) }
        if let version = hostVersion(bundle) { return DiscordInstallation(bundle: bundle, version: version) }
        guard let launcher = metadata(bundle + "/Contents/Resources/launcher.conf"), tomlString("channel", in: launcher) == "stable" else {
            throw KitError.discordUnverified(path)
        }
        guard let version = try nextVersion(profile: profile) else { throw KitError.discordSetupIncomplete() }
        let host = profile + "/app-" + version + "/Discord.app"
        var status = stat()
        guard lstat(host, &status) == 0 else { throw errno == ENOENT ? KitError.discordSetupIncomplete() : SafeFile.failure(errno) }
        guard try processPath(host) == host, signed(host), isDiscord(host), hostVersion(host) == version else { throw KitError.discordUnverified(host) }
        return DiscordInstallation(bundle: bundle, host: host, version: version)
    }

    /// The folder in which Discord's updater names the host version the launcher starts; it replaces the file in one step.
    static func installState(profile: String) -> String {
        profile + "/install-state"
    }

    /// The host version the launcher starts next, or nil when none is installed. A file DiscordAccess does not
    /// understand is PRF-E02: guessing a version could leave the one that starts without the session.
    static func nextVersion(profile: String) throws -> String? {
        guard let bytes = try SafeFile.read(installState(profile: profile) + "/app.toml", limit: maxMetadataBytes) else { return nil }
        guard let version = tomlString("next", in: Data(bytes)), DiscordProfileChanges.validVersion(version) else { throw KitError.profileUnsupported() }
        return version
    }

    /// The string value of a top-level `key`, as Discord writes it (`key = "value"`); nil for any other form, or when
    /// the key is repeated.
    private static func tomlString(_ key: String, in data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let values = lines.prefix { !$0.hasPrefix("[") }.compactMap { line -> String? in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == key ? parts[1] : nil
        }
        guard values.count == 1, let value = values.first, value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return nil }
        let inner = value.dropFirst().dropLast()
        return inner.contains { $0 == "\"" || $0 == "\\" } ? nil : String(inner)
    }

    /// Whether the bundle's Info.plist is Discord (Stable)'s.
    private static func isDiscord(_ bundle: String) -> Bool {
        guard let info = metadata(bundle + "/Contents/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any] else { return false }
        return plist["CFBundleIdentifier"] as? String == bundleIdentifier && plist["CFBundleExecutable"] as? String == "Discord"
    }

    /// The version of a host bundle of the stable channel; nil for a launcher, another channel or an unreadable file.
    private static func hostVersion(_ bundle: String) -> String? {
        guard let build = metadata(bundle + "/Contents/Resources/build_info.json"),
              let buildInfo = try? JSONSerialization.jsonObject(with: build) as? [String: Any], buildInfo["releaseChannel"] as? String == "stable",
              let version = buildInfo["version"] as? String, DiscordProfileChanges.validVersion(version) else { return nil }
        return version
    }

    /// The executables of this Discord that may use the gate and the update bridge.
    public var approvedExecutables: [ApprovedExecutable] {
        DiscordApplication.approvedExecutables(bundle: host)
    }

    /// This user's processes of Discord (`isDiscordProcess`): every copy shares the profile, which may only change while
    /// there are none. A process list that cannot be read completely is DSC-E04: Discord may be running.
    public func runningProcesses() throws -> [pid_t] {
        try Self.runningProcesses(bundle: bundle)
    }

    /// As `runningProcesses()`, with or without a selected `bundle` (`--restore` needs no installation). A live process
    /// that cannot be read counts when the kernel names it Discord (Windows `InstalledObservationBlocksCleanup`).
    static func runningProcesses(bundle: String?) throws -> [pid_t] {
        guard let processes = ProcessInspector.completeUserProcessIDs(uid: getuid()) else { throw KitError.discordStateUnknown() }
        return try processes.filter { pid in
            if let path = ProcessInspector.record(for: pid)?.path { return isDiscordProcess(path, bundle: bundle) }
            switch ProcessInspector.kernelState(of: pid) {
            case .gone?, .zombie?: return false
            case .running(let name)?: return name.hasPrefix("Discord")
            case nil: throw KitError.discordStateUnknown()
            }
        }
    }

    /// Whether `path` runs from the selected bundle, from any `Discord.app` (a copy elsewhere, or a translocated one), or
    /// is Discord's main or helper executable in an app of another name.
    static func isDiscordProcess(_ path: String, bundle: String?) -> Bool {
        if let bundle, path.hasPrefix(bundle + "/Contents/") { return true }
        if path.contains("/Discord.app/Contents/") { return true }
        let name = (path as NSString).lastPathComponent
        return (name == "Discord" || name.hasPrefix("Discord Helper")) && path.contains(".app/Contents/")
    }

    /// `path` as processes report it: a `/System/Volumes/Data/...` spelling becomes the firmlinked one if it names the
    /// same bundle. It must be an absolute `.app` path without links, its own real path, on a local volume.
    static func processPath(_ path: String) throws -> String {
        let data = "/System/Volumes/Data"
        let bundle = path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path
        var original = stat()
        var mapped = stat()
        var volume = statfs()
        guard bundle.hasSuffix(".app"), (try? SafeFile.requireNoLinks(bundle)) != nil, let real = realpath(bundle, nil) else {
            throw KitError.discordUnverified(path)
        }
        defer { free(real) }
        guard String(cString: real) == bundle, lstat(path, &original) == 0, lstat(bundle, &mapped) == 0, original.st_dev == mapped.st_dev,
              original.st_ino == mapped.st_ino, mapped.st_mode & S_IFMT == S_IFDIR, statfs(bundle, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw KitError.discordUnverified(path) }
        return bundle
    }

    /// A small regular file of the bundle, read without following a link or waiting on a pipe.
    private static func metadata(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= off_t(maxMetadataBytes),
              let data = try? handle.read(upToCount: maxMetadataBytes + 1), data.count <= maxMetadataBytes else { return nil }
        return data
    }

    private static func signed(_ bundle: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: bundle) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(DiscordApplication.requirement(identifier: bundleIdentifier) as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil) == errSecSuccess
    }
}
