import Darwin
import Foundation
import Testing
@testable import DiscordAccessKit

/// Finding and verifying Discord.app (Windows `DiscordInstallation`), and the access check of Discord's data folder.
/// Only the installed app's metadata and signature are read; nothing of the user's Discord profile is.
@Suite struct DiscordInstallationTests {
    static let installed = "/Applications/Discord.app"
    static let hasDiscord = FileManager.default.fileExists(atPath: installed)
    /// The installed app, unless its host lies in Discord's data folder and macOS keeps that from the tests.
    static let readable: DiscordInstallation? = {
        do {
            return try DiscordInstallation.verify(bundle: installed)
        } catch let error as KitError where error == KitError.profileAccessDenied() {
            return nil
        } catch {
            Issue.record(error)
            return nil
        }
    }()

    /// A bundle that looks like Discord's but is not signed by Discord.
    static func lookalike(in directory: TemporaryDirectory) throws -> String {
        let bundle = directory.path + "/Discord.app"
        try FileManager.default.createDirectory(atPath: bundle + "/Contents/MacOS", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: bundle + "/Contents/Resources", withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.hnc.Discord", "CFBundleExecutable": "Discord"],
                                                      format: .xml, options: 0)
        try info.write(to: URL(fileURLWithPath: bundle + "/Contents/Info.plist"))
        try SafeFileTests.write(bundle + "/Contents/Resources/build_info.json", "{\"releaseChannel\":\"stable\",\"version\":\"0.0.416\"}")
        try SafeFileTests.write(bundle + "/Contents/MacOS/Discord", "#!/bin/sh\n", mode: 0o755)
        return bundle
    }

    /// A launcher (Discord 0.0.424) and the host it starts, in a stand-in data folder.
    struct Launcher {
        static let version = "0.0.424"
        let directory: TemporaryDirectory
        let bundle: String
        let profile: String
        var host: String { profile + "/app-" + Self.version + "/Discord.app" }
        var state: String { profile + "/install-state/app.toml" }

        init() throws {
            directory = try TemporaryDirectory()
            bundle = try lookalike(in: directory)
            profile = directory.path + "/profile"
            try FileManager.default.removeItem(atPath: bundle + "/Contents/Resources/build_info.json")
            try SafeFileTests.write(bundle + "/Contents/Resources/launcher.conf",
                                    "channel = \"stable\"\nexecutable = \"Discord\"\nrepository = \"https://updates.discord.com/\"\nversion = \"0.1.1\"\n")
            for folder in ["/install-state", "/app-" + Self.version] {
                try FileManager.default.createDirectory(atPath: profile + folder, withIntermediateDirectories: true)
            }
            try FileManager.default.copyItem(atPath: bundle, toPath: host)
            try FileManager.default.removeItem(atPath: host + "/Contents/Resources/launcher.conf")
            try build(version: Self.version)
            try SafeFileTests.write(state, "next = \"" + Self.version + "\"\n")
        }

        func build(version: String, channel: String = "stable") throws {
            try SafeFileTests.write(host + "/Contents/Resources/build_info.json", "{\"releaseChannel\":\"" + channel + "\",\"version\":\"" + version + "\"}")
        }

        /// Verifies with every bundle but those in `unsigned` taken as signed by Discord.
        func verify(unsigned: [String] = []) throws -> DiscordInstallation {
            try DiscordInstallation.verify(bundle: bundle, profile: profile, signed: { !unsigned.contains($0) })
        }
    }

    @Test func findsTheHostALauncherStarts() throws {
        let launcher = try Launcher()
        let installation = try launcher.verify()
        #expect(installation == DiscordInstallation(bundle: launcher.bundle, host: launcher.host, version: Launcher.version))
        #expect(installation.approvedExecutables.count == 5 && installation.approvedExecutables.allSatisfy { $0.path.hasPrefix(launcher.host + "/Contents/") })
        // A bundle that is its own host needs no data folder.
        let directory = try TemporaryDirectory()
        let classic = try Self.lookalike(in: directory)
        let own = try DiscordInstallation.verify(bundle: classic, profile: "/nonexistent", signed: { _ in true })
        #expect(own.host == classic && own.version == "0.0.416")
    }

    @Test func refusesALauncherOrHostThatIsNotDiscords() throws {
        let launcher = try Launcher()
        #expect(throws: KitError.discordUnverified(launcher.bundle)) { try launcher.verify(unsigned: [launcher.bundle]) }
        #expect(throws: KitError.discordUnverified(launcher.host)) { try launcher.verify(unsigned: [launcher.host]) }
        // The host must be the version the launcher starts, of the stable channel.
        try launcher.build(version: "0.0.423")
        #expect(throws: KitError.discordUnverified(launcher.host)) { try launcher.verify() }
        try launcher.build(version: Launcher.version, channel: "canary")
        #expect(throws: KitError.discordUnverified(launcher.host)) { try launcher.verify() }
        try launcher.build(version: Launcher.version)
        try SafeFileTests.write(launcher.bundle + "/Contents/Resources/launcher.conf", "channel = \"canary\"\n")
        #expect(throws: KitError.discordUnverified(launcher.bundle)) { try launcher.verify() }
        // A host behind a link is not followed.
        let linked = try Launcher()
        try FileManager.default.moveItem(atPath: linked.host, toPath: linked.directory.path + "/Elsewhere.app")
        try FileManager.default.createSymbolicLink(atPath: linked.host, withDestinationPath: linked.directory.path + "/Elsewhere.app")
        #expect(throws: KitError.discordUnverified(linked.host)) { try linked.verify() }
    }

    @Test func reportsALauncherWithoutAUsableHost() throws {
        let launcher = try Launcher()
        for text in ["", "next = 424\n", "next = \"../../evil\"\n", "current = \"0.0.424\"\n", "[old]\nnext = \"0.0.424\"\n", "next = \"0.0.424\"\nnext = \"0.0.425\"\n"] {
            try SafeFileTests.write(launcher.state, text)
            #expect(throws: KitError.profileUnsupported(), "\(text)") { try launcher.verify() }
        }
        try SafeFileTests.write(launcher.state, "# state\nnext = \"0.0.425\"\n")
        #expect(throws: KitError.discordSetupIncomplete()) { try launcher.verify() }
        try FileManager.default.removeItem(atPath: launcher.state)
        #expect(throws: KitError.discordSetupIncomplete()) { try launcher.verify() }
    }

    @Test(.enabled(if: DiscordInstallationTests.hasDiscord && DiscordInstallationTests.readable != nil))
    func verifiesTheInstalledDiscord() throws {
        let installation = try #require(Self.readable)
        #expect(installation.bundle == Self.installed && DiscordProfileChanges.validVersion(installation.version))
        #expect(installation.approvedExecutables.map(\.path).first == installation.host + "/Contents/MacOS/Discord" && installation.approvedExecutables.count == 5)
        #expect(try DiscordInstallation.verify(bundle: "/System/Volumes/Data" + Self.installed) == installation)
        #expect(try DiscordInstallation.locate(candidates: [Self.installed, "/nonexistent/Discord.app"]) == installation)
        #expect(throws: KitError.discordAmbiguous()) { try DiscordInstallation.locate(candidates: [Self.installed, Self.installed]) }
    }

    @Test func refusesWhatIsNotTheOfficialDiscord() throws {
        let directory = try TemporaryDirectory()
        let bundle = try Self.lookalike(in: directory)
        #expect(throws: KitError.discordUnverified(bundle)) { try DiscordInstallation.verify(bundle: bundle) }
        try FileManager.default.createSymbolicLink(atPath: directory.path + "/Link.app", withDestinationPath: bundle)
        #expect(throws: KitError.discordUnverified(directory.path + "/Link.app")) { try DiscordInstallation.verify(bundle: directory.path + "/Link.app") }
        #expect(throws: KitError.discordUnverified(directory.path)) { try DiscordInstallation.verify(bundle: directory.path) }
        #expect(throws: KitError.discordUnverified("Discord.app")) { try DiscordInstallation.verify(bundle: "Discord.app") }
        #expect(throws: KitError.discordUnverified(bundle)) { try DiscordInstallation.locate(candidates: [bundle]) }
        #expect(throws: KitError.discordNotFound()) { try DiscordInstallation.locate(candidates: [directory.path + "/Missing.app"]) }
        #expect(try DiscordInstallation(bundle: bundle, version: "0.0.416").runningProcesses().allSatisfy { pid in
            ProcessInspector.record(for: pid)?.path.contains("/Discord.app/Contents/") == true
        })
    }

    /// Every copy of Discord shares the profile, whatever its app is called.
    @Test func recognizesDiscordByWhatRuns() {
        let own = "/Applications/Discord.app"
        for path in ["/Applications/Discord.app/Contents/MacOS/Discord", "/Users/a/Desktop/Discord.app/Contents/Frameworks/x/chrome_crashpad_handler",
                     "/Applications/Discord Old.app/Contents/MacOS/Discord", "/Volumes/D/discord.app/Contents/MacOS/Discord",
                     "/Applications/Old.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Discord Helper (Renderer)"] {
            #expect(DiscordInstallation.isDiscordProcess(path, bundle: nil))
        }
        #expect(DiscordInstallation.isDiscordProcess("/Applications/Chat.app/Contents/Frameworks/ShipIt", bundle: "/Applications/Chat.app"))
        for path in ["/Applications/Discord PTB.app/Contents/MacOS/Discord PTB", "/usr/local/bin/Discord", "/Applications/Chat.app/Contents/MacOS/Chat",
                     "/Applications/DiscordAccess.app/Contents/MacOS/DiscordAccess"] {
            #expect(!DiscordInstallation.isDiscordProcess(path, bundle: own))
        }
    }

    /// The kernel names a process libproc cannot read, and tells a zombie from one that runs.
    @Test func readsTheKernelsViewOfAProcess() throws {
        guard case .running(let name)? = ProcessInspector.kernelState(of: getpid()) else {
            Issue.record("This process was not seen running.")
            return
        }
        #expect(!name.isEmpty && name.utf8.count <= 16 && ProcessInfo.processInfo.processName.hasPrefix(name))
        var pid: pid_t = 0
        let status = withCStringArray(["/usr/bin/true"]) { argv in posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, nil) }
        try #require(status == 0)
        #expect(waitFor { ProcessInspector.kernelState(of: pid) == .zombie ? true : nil } == true)
        var result: Int32 = 0
        while waitpid(pid, &result, 0) == -1 && errno == EINTR {}
        #expect(ProcessInspector.kernelState(of: pid) == .gone)
    }

    @Test func tellsWhetherTheDataFolderCanBeRead() throws {
        let directory = try TemporaryDirectory()
        #expect(DiscordProfile.access(root: directory.path + "/missing") == .missing)
        try SafeFileTests.write(directory.path + "/settings.json", "{}")
        #expect(DiscordProfile.access(root: directory.path) == .granted)
        chmod(directory.path, 0o000)
        defer { chmod(directory.path, 0o755) }
        #expect(DiscordProfile.access(root: directory.path) == .denied)
    }

    @Test func namesItsFolders() {
        #expect(DiscordProfile.standardRoot.hasSuffix("/Library/Application Support/discord") && StateStore.standardRoot.hasSuffix("/Library/Application Support/DiscordAccess"))
        #expect(DiscordProfile.downloadLog(root: "/p") == "/p/DiscordAccess-downloads.log")
        #expect(DiscordProfile.fullDiskAccessSettings.scheme == "x-apple.systempreferences" && DiscordProfile.fullDiskAccessSettings.query == "Privacy_AllFiles")
        #expect(DiscordInstallation.standardLocations.first == "/Applications/Discord.app")
    }
}
