import Foundation

/// The operations the app and the CLI share. Everything a button does goes through here.
public struct GamePort: Sendable {
    public let paths: Paths
    public init(paths: Paths = .default()) { self.paths = paths }

    public var engines: EngineStore { EngineStore(paths: paths) }
    public var profiles: ProfileStore { ProfileStore(paths: paths) }
    public var licenses: LicenseStore { LicenseStore(paths: paths) }
    public var telemetry: TelemetryStore { TelemetryStore(paths: paths) }
    public var aarchx: AArchXStore { AArchXStore(paths: paths) }
    public var x87sidecar: X87SidecarStore { X87SidecarStore(paths: paths) }
    public var steamBridge: SteamBridge { SteamBridge(paths: paths) }
    public var steamDepot: SteamDepotManager { SteamDepotManager(paths: paths) }
    public var steamQRDownloader: SteamQRDownloader { SteamQRDownloader(paths: paths) }
    public var epic: EpicStorefront { EpicStorefront(paths: paths) }
    public var gog: GOGStorefront { GOGStorefront(paths: paths) }
    public var catalog: RecipeCatalog { RecipeCatalog.load(paths: paths) }

    /// The engine new profiles use: the first bundled manifest.
    public var defaultManifest: EngineManifest? { EngineStore.bundledManifests().first }

    public struct Check: Sendable {
        public var name: String
        public var ok: Bool
        public var detail: String
    }

    /// What must be true before anything can run.
    public func doctor() -> [Check] {
        var checks: [Check] = []
        #if os(macOS)
        let v = Shell.macOSVersion
        checks.append(Check(name: "macOS", ok: v.majorVersion >= 14, detail: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion) (14 or later required)"))
        checks.append(Check(name: "Apple Silicon", ok: Shell.isAppleSilicon, detail: Shell.isAppleSilicon ? "yes" : "Intel Macs are not supported"))
        let native = engines.installed().contains { engine in
            engine.manifest.arch == .fex && (try? engine.checkFiles()) != nil && (try? engine.checkHost()) != nil
        }
        if !native {
            let rosetta = Shell.rosettaInstalled
            checks.append(Check(name: "Rosetta 2", ok: rosetta, detail: rosetta ? "installed" : "needed for the x86_64 engine"))
        }
        #else
        checks.append(Check(name: "macOS", ok: false, detail: "\(Brand.displayName) runs games on macOS only"))
        #endif
        let installed = engines.installed()
        checks.append(Check(name: "Engine", ok: !installed.isEmpty, detail: installed.isEmpty ? "not installed: \(Brand.cliName) engine install" : installed.map(\.id).joined(separator: ", ")))
        return checks
    }

    public func installDefaultEngine(progress: ProgressHandler? = nil) async throws -> InstalledEngine {
        guard let manifest = defaultManifest else { throw GamePortError.missing("bundled engine manifest") }
        return try await engines.install(manifest, progress: progress)
    }

    /// One-click guided setup: installs the default engine (if none installed) and builds the Steam base (if not ready).
    @discardableResult
    public func guidedSetup(progress: ProgressHandler? = nil) async throws -> String {
        if engines.installed().isEmpty {
            progress?("Step 1/2: Installing engine…")
            _ = try await installDefaultEngine(progress: progress)
        } else {
            progress?("Step 1/2: Engine already installed")
        }
        let base = try steamBase()
        if !base.isReady {
            progress?("Step 2/2: Preparing shared Steam base (first-time download & update)…")
            try await base.build(progress: progress)
        } else {
            progress?("Step 2/2: Steam base already ready")
        }
        return "GamePort is ready — pick any game to play!"
    }

    /// Unified catalog of bundled engines + any installed custom/community engines.
    public func engineCatalog() -> [EngineCatalogEntry] {
        let bundled = EngineStore.bundledManifests()
        let bundledIDs = Set(bundled.map(\.id))
        let installed = Dictionary(uniqueKeysWithValues: engines.installed().map { ($0.id, $0) })
        let activeDefault = engines.defaultEngineID()
            ?? (defaultManifest.flatMap { installed[$0.id] != nil ? $0.id : nil })
            ?? installed.keys.sorted().first
        var usage: [String: Int] = [:]
        for p in profiles.all() { usage[p.engineID, default: 0] += 1 }

        var seen = Set<String>()
        var rows: [EngineCatalogEntry] = []
        for m in bundled {
            seen.insert(m.id)
            let inst = installed[m.id]
            rows.append(EngineCatalogEntry(
                manifest: inst?.manifest ?? m,
                isBundled: true,
                isInstalled: inst != nil,
                isDefault: inst != nil && m.id == activeDefault,
                kosmicKrispInstalled: inst?.kosmicKrispShim != nil,
                profilesUsingCount: usage[m.id] ?? 0
            ))
        }
        for id in installed.keys.sorted() where !seen.contains(id) {
            guard let inst = installed[id] else { continue }
            rows.append(EngineCatalogEntry(
                manifest: inst.manifest,
                isBundled: bundledIDs.contains(id),
                isInstalled: true,
                isDefault: id == activeDefault,
                kosmicKrispInstalled: inst.kosmicKrispShim != nil,
                profilesUsingCount: usage[id] ?? 0
            ))
        }
        return rows
    }

    /// Removes an installed engine only when no game profile still depends on it.
    public func removeEngine(_ id: String) throws {
        _ = try engines.engine(id)
        let using = profiles.all().filter { $0.engineID == id }.map(\.id)
        if !using.isEmpty {
            throw GamePortError.invalid("engine \(id) is still used by \(using.joined(separator: ", "))")
        }
        try engines.remove(id)
    }

    func selectedEngine(_ id: String?) throws -> InstalledEngine {
        if let id { return try engines.engine(id) }
        let all = engines.installed()
        let preferredID = engines.defaultEngineID() ?? defaultManifest?.id
        let ordered = all.filter { $0.id == preferredID } + all.filter { $0.id != preferredID }
        guard let first = ordered.first else { throw GamePortError.missing("no engine installed") }
        return ordered.first { (try? $0.checkHost()) != nil && (try? $0.checkFiles()) != nil } ?? first
    }

    /// Creates an isolated environment for a recipe. With a Steam base for the engine the prefix is an
    /// APFS clone of it (seconds, Steam already updated); otherwise a fresh prefix is booted.
    @discardableResult
    public func createProfile(recipeID: String, profileID: String? = nil, engineID: String? = nil, progress: ProgressHandler? = nil) throws -> Profile {
        guard let recipe = catalog[recipeID] else { throw GamePortError.missing("recipe \(recipeID)") }
        let engine = try selectedEngine(engineID)
        try engine.checkHost()
        try engine.checkFiles()
        let id = profileID ?? recipe.id
        try validateID(id, what: "profile id")
        try paths.ensure(paths.profiles)
        // Reserve the ID before booting. Never initialize an existing or partially prepared prefix.
        let directory = profiles.directory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var profile = Profile(id: id, title: recipe.title, recipeID: recipe.id, engineID: engine.id)
        if (engine.manifest.arch == .fex || engine.manifest.effectiveOverlayMode == .prefix) && recipe.renderer == .d3dmetal {
            profile.renderer = engine.rendererDirectory("dxmt") == nil ? .wined3d : .dxmt
        }
        // The prefix itself does not need a licence-gated renderer: set it up with wined3d, keep the choice.
        var setupProfile = profile
        if let license = (profile.renderer ?? recipe.renderer).gatingLicense(in: engine.manifest), !licenses.isAccepted(license) {
            progress?("Note: the game cannot start until the \(license) licence is accepted.")
            setupProfile.renderer = .wined3d
        }
        let runner = WineRunner(paths: paths, engine: engine, profile: setupProfile, recipe: recipe)
        let base = SteamBase(paths: paths, engine: engine)
        do {
            if recipe.launch != .battlenet && base.isReady {
                progress?("Cloning the Steam base…")
                try base.clone(to: runner.prefix)
                try runner.settle()
            } else {
                progress?("Preparing the Windows environment (1-2 minutes the first time)…")
                try runner.boot()
            }
            try profiles.save(profile)
        } catch {
            try? runner.killAll()
            _ = try? runner.waitForServer(timeout: 5)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return profile
    }

    public func steamBase(engineID: String? = nil) throws -> SteamBase {
        let engine = try selectedEngine(engineID)
        return SteamBase(paths: paths, engine: engine)
    }

    /// Stops the profile (so Wine has flushed its registry) and snapshots its prefix.
    @discardableResult
    public func snapshot(_ profileID: String, name: String? = nil, allowCopy: Bool = true) throws -> Snapshot {
        try runner(for: profileID).killAll()
        try runner(for: profileID).waitForServer()
        return try profiles.createSnapshot(profileID, name: name, allowCopy: allowCopy)
    }

    /// Steam updates itself and its games whenever it starts, so once a day, before it does, the profile
    /// gets an automatic snapshot (the newest two are kept). Returns nil when none was due or it failed:
    /// a missing snapshot must never stop the player from starting Steam. Only instant APFS clones: on a
    /// drive that cannot clone (exFAT, Mac OS Extended) a snapshot would copy the whole game every day.
    @discardableResult
    public func autoSnapshot(_ profileID: String, now: Date = Date()) -> Snapshot? {
        guard let profile = try? profiles.load(profileID), profile.autoSnapshots ?? true,
              FileManager.default.fileExists(atPath: profiles.prefix(profileID).path),
              profiles.autoSnapshotDue(profileID, now: now) else { return nil }
        let snapshot = try? snapshot(profileID, name: ProfileStore.autoPrefix + ProfileStore.snapshotName(now), allowCopy: false)
        try? profiles.pruneAutoSnapshots(profileID, keep: 2)
        return snapshot
    }

    public func openSteam(_ profileID: String, progress: ProgressHandler? = nil) throws -> Process {
        if let s = autoSnapshot(profileID) { progress?("Automatic snapshot: \(s.name)") }
        let process = try steam(for: profileID).openClient()
        recordLaunch(requested: profileID, actual: profileID)
        return process
    }

    public func battleNet(for profileID: String) throws -> BattleNetClient {
        BattleNetClient(runner: try runner(for: profileID))
    }

    public func openBattleNet(_ profileID: String, progress: ProgressHandler? = nil) throws -> Process {
        if let s = autoSnapshot(profileID) { progress?("Automatic snapshot: \(s.name)") }
        let bn = try battleNet(for: profileID)
        let process = try bn.openClient(productCode: bn.runner.recipe?.battleNetProduct)
        recordLaunch(requested: profileID, actual: profileID)
        return process
    }

    public func play(_ profileID: String, progress: ProgressHandler? = nil) throws -> Process {
        let baseRunner = try playbackRunner(profileID, progress: progress)
        let actual = baseRunner.profile.id
        let (runner, fpsLog) = withFPSProbe(baseRunner)
        let steam = SteamClient(runner: runner)
        if let id = runner.recipe?.steamAppID, !steam.isGameInstalled(appID: id) {
            progress?("Steam does not yet report the game as installed (appmanifest_\(id)). Trying anyway.")
        }
        if let s = autoSnapshot(actual) { progress?("Automatic snapshot: \(s.name)") }
        if let program = runner.profile.program {
            progress?("Launching \(program.path) on \(runner.engine.id). Log: \(runner.logs.appendingPathComponent("game.log").path)")
            let process = try playProgram(program, runner: runner)
            recordLaunch(requested: profileID, actual: actual)
            return process
        }
        guard runner.recipe != nil else {
            throw GamePortError.missing("the game's program: choose it with `\(Brand.cliName) program set \(actual) <file.exe>`")
        }
        func fileSize(_ file: URL) -> UInt64 { (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0 }
        let cefOffset = fileSize(steam.logs.appendingPathComponent("cef_log.txt"))
        let bootstrapOffset = fileSize(steam.logs.appendingPathComponent("bootstrap_log.txt"))
        progress?("Launching \(actual) on \(runner.engine.id) (\(runner.engine.manifest.arch.label)). Log: \(runner.logs.appendingPathComponent("game.log").path)")
        let process = try steam.play()
        recordLaunch(requested: profileID, actual: actual)
        if let appID = runner.recipe?.steamAppID {
            telemetry.monitorPlaySession(runner: runner, steamAppID: appID, cefLogOffset: cefOffset, bootstrapLogOffset: bootstrapOffset, fpsLog: fpsLog)
        }
        return process
    }

    private func recordLaunch(requested: String, actual: String) {
        let marker = profiles.directory(requested).appendingPathComponent("last-play-profile")
        try? Data(actual.utf8).write(to: marker, options: .atomic)
    }

    public func stop(_ id: String) throws {
        let profile = try profiles.load(id)
        let marker = profiles.directory(id).appendingPathComponent("last-play-profile")
        if let last = try? String(contentsOf: marker, encoding: .utf8), last != id,
           let other = try? enginePair(profile, otherID: last) {
            try runner(for: other).killAll()
        } else {
            try runner(for: profile).killAll()
        }
        try? FileManager.default.removeItem(at: marker)
    }

    /// Starts a tiny watchdog (`/bin/sh`) that stops the profile's Wine session (`wineserver -k`) as soon
    /// as process `ownerPID` (the app that pressed Play) is gone — even when that app is force quit
    /// and can run no cleanup of its own. Terminate the returned process when the session ends normally.
    public func startOwnerExitGuard(_ profileID: String, ownerPID: Int32 = getpid()) throws -> Process {
        let profile = try profiles.load(profileID)
        let marker = profiles.directory(profileID).appendingPathComponent("last-play-profile")
        var target = profile
        if let last = try? String(contentsOf: marker, encoding: .utf8), last != profileID,
           let other = try? enginePair(profile, otherID: last) {
            target = other
        }
        let runner = try runner(for: target)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 2; done; exec "$2" -k"#,
            "gameport-guard", String(ownerPID), runner.engine.wineServer.path,
        ]
        process.environment = try runner.environment(sync: SyncMode.none)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Stops every Windows program GamePort (or CrossOver) is running, in every profile and bottle,
    /// including programs left behind by earlier sessions whose Wine server is already gone (those
    /// hang instead of exiting). Wine rewrites process names to Windows paths, so processes are
    /// matched by their real executable path. Wine servers go first, then every remaining Wine
    /// process; anything still alive after `timeout` is killed. Returns how many processes were stopped.
    @discardableResult
    public func stopAllWindowsProcesses(timeout: TimeInterval = 4) -> Int {
        let ps = (try? Shell.run("/bin/ps", ["-axo", "pid="], check: false).output) ?? ""
        let me = getpid()
        var servers: [Int32] = []
        var clients: [Int32] = []
        for token in ps.split(whereSeparator: { $0 == "\n" || $0 == " " }) {
            guard let pid = Int32(token), pid != me, let path = Self.executablePath(of: pid),
                  Self.isWineExecutable(path, enginesRoot: paths.engines.path) else { continue }
            if (path as NSString).lastPathComponent == "wineserver" { servers.append(pid) } else { clients.append(pid) }
        }
        let all = servers + clients
        guard !all.isEmpty else { return 0 }
        servers.forEach { kill($0, SIGTERM) }
        usleep(500_000)
        clients.forEach { kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, all.contains(where: { kill($0, 0) == 0 }) { usleep(100_000) }
        all.filter { kill($0, 0) == 0 }.forEach { kill($0, SIGKILL) }
        return all.count
    }

    /// True for Wine's own binaries (loader, preloader, server) inside GamePort's engines or CrossOver.app.
    static func isWineExecutable(_ path: String, enginesRoot: String) -> Bool {
        guard path.hasPrefix(enginesRoot.hasSuffix("/") ? enginesRoot : enginesRoot + "/") || path.contains("/CrossOver.app/") else { return false }
        let name = (path as NSString).lastPathComponent
        return ["wine", "wine64", "wineserver", "wine-preloader", "wine64-preloader", "wineloader"].contains(name)
    }

    static func executablePath(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return n > 0 ? String(cString: buffer) : nil
    }

    func enginePair(_ profile: Profile, otherID: String) throws -> Profile {
        let other = try profiles.load(otherID)
        guard let recipe = profile.recipeID, recipe == other.recipeID, profile.engineID != other.engineID else {
            throw GamePortError.invalid("choose a profile for the same game on a different engine")
        }
        return other
    }

    public func setFallback(_ id: String, to otherID: String?) throws {
        var profile = try profiles.load(id)
        if let otherID { _ = try enginePair(profile, otherID: otherID) }
        profile.fallbackProfileID = otherID
        try profiles.save(profile)
    }

    /// Fall back only during engine preflight. Once Steam has been launched it must never be launched twice.
    func playbackRunner(_ id: String, progress: ProgressHandler? = nil,
                        checkHost: (InstalledEngine) throws -> Void = { try $0.checkHost() }) throws -> WineRunner {
        let profile = try profiles.load(id)
        func available(_ candidate: Profile) throws -> WineRunner {
            let runner = try self.runner(for: candidate)
            try checkHost(runner.engine)
            try runner.engine.checkFiles()
            _ = try runner.environment()
            return runner
        }
        do { return try available(profile) }
        catch GamePortError.licenseNotAccepted(let licence) { throw GamePortError.licenseNotAccepted(licence) }
        catch {
            guard let otherID = profile.fallbackProfileID else { throw error }
            let primaryError = error
            do {
                let runner = try available(enginePair(profile, otherID: otherID))
                let steam = SteamClient(runner: runner)
                guard let appID = runner.recipe?.steamAppID, steam.isInstalled, steam.isGameInstalled(appID: appID) else {
                    throw GamePortError.missing("install the game in fallback profile \(otherID)")
                }
                progress?("Using fallback \(otherID): \(primaryError)")
                return runner
            } catch {
                throw GamePortError.unsupported("\(id): \(primaryError). Fallback \(otherID): \(error)")
            }
        }
    }

    /// Stops the profile and rolls its prefix (and engine choice) back to a snapshot.
    @discardableResult
    public func restore(_ profileID: String, snapshot name: String) throws -> Snapshot {
        if let snapshot = profiles.listSnapshots(profileID).first(where: { $0.name == name }) {
            _ = try engines.engine(snapshot.engineID) // the engine it was taken with must still be installed
        }
        try runner(for: profileID).killAll()
        try runner(for: profileID).waitForServer()
        return try profiles.restoreSnapshot(profileID, name: name)
    }

    public func runner(for profileID: String) throws -> WineRunner {
        try runner(for: profiles.load(profileID))
    }

    func runner(for profile: Profile) throws -> WineRunner {
        let engine = try engines.engine(profile.engineID)
        let recipe = profile.recipeID.flatMap { catalog[$0] }
        return WineRunner(paths: paths, engine: engine, profile: profile, recipe: recipe)
    }

    public func steam(for profileID: String) throws -> SteamClient {
        SteamClient(runner: try runner(for: profileID))
    }

    /// The runner with GamePort's invisible Metal FPS probe loaded into the game, when reporting is on,
    /// and the log it writes (`logs/play-fps.log`). Unchanged when reporting is off or clang is missing.
    func withFPSProbe(_ runner: WineRunner) -> (WineRunner, URL?) {
        guard telemetry.isEffectivelyEnabled(), telemetry.endpoint() != nil,
              let probe = telemetry.fpsProbeLibrary(for: runner.engine.manifest.arch) else { return (runner, nil) }
        try? paths.ensure(runner.logs)
        let log = runner.logs.appendingPathComponent("play-fps.log")
        try? FileManager.default.removeItem(at: log)
        var profile = runner.profile
        let existing = profile.environment["DYLD_INSERT_LIBRARIES"] ?? ""
        profile.environment["DYLD_INSERT_LIBRARIES"] = existing.isEmpty ? probe.path : "\(probe.path):\(existing)"
        profile.environment["GAMEPORT_FPS_LOG"] = log.path
        return (WineRunner(paths: paths, engine: runner.engine, profile: profile, recipe: runner.recipe), log)
    }

    /// Launches a Windows Steam game directly through GamePort's clean-room Steamworks Bridge
    /// (zero Windows Steam running in RAM), forwarding Steamworks calls to untouched native Mac Steam.
    public func launchWithSteamBridge(
        _ profileID: String,
        executable: URL? = nil,
        arguments: [String] = [],
        depotDirectory: URL? = nil,
        allowVACOverride: Bool = false,
        verboseLog: Bool = false,
        prepareMacSteam: Bool = true,
        progress: ProgressHandler? = nil
    ) throws -> Process {
        let plain = try runner(for: profileID)
        guard let appID = plain.recipe?.steamAppID else {
            throw GamePortError.invalid("profile \(profileID) has no Steam AppID recipe")
        }
        let r = withFPSProbe(plain).0
        let ac = r.recipe.flatMap { AntiCheatDB.bundled.entry(for: $0) } ?? AntiCheatDB.bundled.entry(steamAppID: appID)
        let targetExe: URL
        let depotRoot = depotDirectory ?? paths.tools.appendingPathComponent("depots/\(appID)", isDirectory: true)
        if let executable {
            targetExe = executable
        } else {
            let searchRoot = depotRoot
            guard let found = SteamDepotManager.discoverMainExecutable(in: searchRoot, preferredName: r.recipe?.title, knownExecutable: r.recipe?.executable) else {
                throw GamePortError.missing("could not find a Windows .exe in \(searchRoot.path); pass --exe or download the depot first")
            }
            targetExe = found
        }
        if prepareMacSteam {
            try prepareMacSteamForBridge(profileID, progress: progress)
        }
        if let s = autoSnapshot(profileID) { progress?("Automatic snapshot: \(s.name)") }
        progress?("Launching \(targetExe.lastPathComponent) via GamePort Steam Bridge (zero Windows Steam) on \(r.engine.id)…")
        let proc = try steamBridge.launch(
            runner: r,
            executable: targetExe,
            arguments: arguments,
            gameFolder: Self.isInside(targetExe, depotRoot) ? depotRoot : nil,
            appID: appID,
            antiCheat: ac,
            allowVACOverride: allowVACOverride,
            verboseLog: verboseLog
        )
        recordLaunch(requested: profileID, actual: profileID)
        return proc
    }

    /// True when `file` lies inside `folder` (symlinks resolved).
    static func isInside(_ file: URL, _ folder: URL) -> Bool {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return file.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root + "/")
    }

    /// Discovers installed and owned games across Epic (`legendary`), GOG (`gogdl`), and Heroic Games Launcher.
    public func discoverStorefrontGames(includeUninstalledEpic: Bool = true) -> [StorefrontGame] {
        var all: [StorefrontGame] = []
        if let epicGames = try? epic.listGames(includeUninstalled: includeUninstalledEpic) {
            all.append(contentsOf: epicGames)
        }
        all.append(contentsOf: gog.listInstalled())
        all.append(contentsOf: HeroicDiscovery.scan())
        var seenPaths = Set<String>()
        return all.filter { game in
            guard let p = game.installPath?.standardizedFileURL.path else { return true }
            return seenPaths.insert(p).inserted
        }
    }

    /// Launches an Epic, GOG, or Heroic Windows game directly under an isolated GamePort profile
    /// using either CrossOver.app (0 MB) or GamePort PowerKit — with ZERO Epic Launcher or GOG Galaxy in RAM.
    @discardableResult
    public func launchStorefrontGame(
        _ game: StorefrontGame,
        engineID: String? = nil,
        renderer: Renderer = .dxmt,
        progress: ProgressHandler? = nil
    ) throws -> Process {
        let slug = game.appID.lowercased().map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")) ? $0 : "-" }
        let profileID = "store-\(game.store.rawValue)-\(String(slug).prefix(40))"

        let chosenEngineID: String
        if let engineID {
            chosenEngineID = engineID
        } else if let def = engines.defaultEngineID() {
            chosenEngineID = def
        } else if let first = engines.installed().first?.id {
            chosenEngineID = first
        } else {
            throw GamePortError.missing("no engine installed (install a PowerKit engine or CrossOver.app)")
        }

        let profile: Profile
        if let existing = try? profiles.load(profileID) {
            profile = existing
        } else {
            var created = Profile(id: profileID, title: game.title, recipeID: nil, engineID: chosenEngineID)
            created.renderer = renderer
            try profiles.save(created)
            profile = created
        }

        let r = try runner(for: profile)
        let executable: URL
        var args: [String] = []
        var extraEnv: [String: String] = [:]

        if game.store == .epic, epic.isInstalled, epic.isSignedIn,
           let launch = try? epic.launchParameters(appName: game.appID) {
            executable = launch.executable
            args = launch.arguments
            extraEnv = launch.environment
        } else {
            guard let resolved = game.resolvedExecutable() else {
                throw GamePortError.missing("could not find Windows .exe for \(game.title) (download the game first)")
            }
            executable = resolved
        }

        if let s = autoSnapshot(profile.id) { progress?("Automatic snapshot: \(s.name)") }
        progress?("Launching \(game.title) (\(game.store.displayName)) directly on \(r.engine.id) — zero store launcher in RAM…")
        let proc = try r.spawn([executable.path] + args, extra: extraEnv, logName: "storefront-game.log")
        recordLaunch(requested: profile.id, actual: profile.id)
        return proc
    }
}
