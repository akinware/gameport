import Foundation

/// The program Play starts in a profile that has no Steam game: a Windows game the player added by hand, from
/// its installer or its own `.exe`.
public struct WindowsProgram: Codable, Sendable, Equatable {
    /// The `.exe`, relative to the prefix's `drive_c` ("GOG Games/Hollow Knight/hollow_knight.exe"), or relative to
    /// `folder` when that is set.
    public var path: String
    /// A Mac folder outside the profile that holds the game. The game is played where it is, through drive Y:.
    public var folder: String?
    public var arguments: [String]

    public init(path: String, folder: String? = nil, arguments: [String] = []) {
        self.path = path; self.folder = folder; self.arguments = arguments
    }

    /// The program's file on this Mac.
    public func file(prefix: URL) -> URL {
        if let folder { return URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(path) }
        return prefix.appendingPathComponent("drive_c", isDirectory: true).appendingPathComponent(path)
    }
}

/// What a file the player picked is, and a name for the game it belongs to.
public enum WindowsProgramFile {
    /// Files a Windows game can be added from.
    public static let extensions: Set<String> = ["exe", "msi"]

    /// True for an `.msi`, and for an `.exe` named like an installer (`setup.exe`, GOG's `setup_<game>_<version>.exe`,
    /// `<game>_installer.exe`). Only a guess: the player confirms it.
    public static func looksLikeInstaller(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        if ext == "msi" { return true }
        guard ext == "exe" else { return false }
        let name = file.deletingPathExtension().lastPathComponent.lowercased()
        return name.hasPrefix("setup") || name.hasPrefix("install") || name.hasSuffix("setup")
            || name.hasSuffix("installer") || name.contains("_setup") || name.contains("-setup")
    }

    /// Folder names that say nothing about the game, skipped when a title is taken from the folders around a program.
    static let genericFolders: Set<String> = ["bin", "bin32", "bin64", "binaries", "win32", "win64", "x86", "x64",
                                              "x86_64", "amd64", "game", "release", "retail", "shipping", "client",
                                              "program files", "program files (x86)", "gog games", "games", "drive_c",
                                              "steamapps", "common", "downloads", "desktop", "applications"]

    /// A title for the game: for an installer its cleaned-up name ("setup_hollow_knight_1.5.78_(64bit).exe" →
    /// "Hollow Knight"); for a game's program the nearest folder with a telling name, else the program's name.
    public static func suggestedTitle(for file: URL) -> String {
        if looksLikeInstaller(file), let title = installerTitle(file.deletingPathExtension().lastPathComponent) {
            return title
        }
        // Never the user's own folder or a drive: only folders inside them say which game this is.
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var folder = file.deletingLastPathComponent().standardizedFileURL
        for _ in 0..<4 {
            let name = folder.lastPathComponent
            if folder.path == home || folder.pathComponents.count <= 3 || name.lowercased() == "users" { break }
            if !genericFolders.contains(name.lowercased()) { return name }
            folder = folder.deletingLastPathComponent()
        }
        return readable(file.deletingPathExtension().lastPathComponent)
    }

    static func installerTitle(_ stem: String) -> String? {
        var words: [String] = []
        for word in stem.split(whereSeparator: { "_- .".contains($0) }) {
            let lower = word.lowercased()
            if ["setup", "install", "installer", "gog", "win", "windows", "x64", "x86"].contains(lower) { continue }
            // A version or a build number ends the name: "1.5.78", "v2", "(64bit)", "(12345)".
            if word.first == "(" || word.first?.isNumber == true
                || (lower.first == "v" && lower.dropFirst().first?.isNumber == true) { break }
            words.append(String(word))
        }
        let title = readable(words.joined(separator: " "))
        return title.isEmpty ? nil : title
    }

    /// Underscores to spaces, and all-lowercase names capitalised word by word.
    static func readable(_ name: String) -> String {
        let spaced = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        return spaced == spaced.lowercased() ? spaced.capitalized : spaced
    }
}

extension GamePort {
    /// A new, empty Windows environment for a game added by hand (no recipe, no Windows Steam).
    @discardableResult
    public func createProgramProfile(title: String, engineID: String? = nil, progress: ProgressHandler? = nil) throws -> Profile {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw GamePortError.invalid("game title cannot be empty") }
        let engine = try selectedEngine(engineID)
        try engine.checkHost()
        try engine.checkFiles()
        try paths.ensure(paths.profiles)
        let id = programProfileID(for: name)
        try validateID(id, what: "profile id")
        let directory = profiles.directory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let profile = Profile(id: id, title: name, recipeID: nil, engineID: engine.id)
        let runner = WineRunner(paths: paths, engine: engine, profile: profile, recipe: nil)
        do {
            progress?("Preparing the Windows environment (1-2 minutes the first time)…")
            try runner.boot()
            try profiles.save(profile)
        } catch {
            try? runner.killAll()
            _ = try? runner.waitForServer(timeout: 5)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return profile
    }

    /// `win-<title>`, numbered when that profile already exists.
    func programProfileID(for title: String) -> String {
        let slug = String(title.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            .split(separator: "-").joined(separator: "-")
        let base = "win-" + String((slug.isEmpty ? "game" : slug).prefix(60))
        var id = base
        var number = 2
        while FileManager.default.fileExists(atPath: profiles.directory(id).path) {
            id = "\(base)-\(number)"
            number += 1
        }
        return id
    }

    /// Adds a Windows game that needs no installing: a new profile that plays its `.exe` where it is.
    @discardableResult
    public func addWindowsGame(executable: URL, title: String? = nil, engineID: String? = nil,
                               progress: ProgressHandler? = nil) throws -> Profile {
        guard executable.pathExtension.lowercased() == "exe",
              FileManager.default.fileExists(atPath: executable.path) else {
            throw GamePortError.invalid("\(executable.lastPathComponent) is not a Windows program (.exe)")
        }
        let profile = try createProgramProfile(title: title ?? WindowsProgramFile.suggestedTitle(for: executable),
                                               engineID: engineID, progress: progress)
        return try setProgram(profile.id, executable: executable)
    }

    /// Installs a Windows game from its installer in a new profile. Returns the profile and the programs the
    /// installer added, likeliest game first; the first one becomes the program Play starts.
    public func installWindowsGame(installer: URL, title: String? = nil, engineID: String? = nil,
                                   progress: ProgressHandler? = nil) throws -> (profile: Profile, programs: [URL]) {
        guard WindowsProgramFile.extensions.contains(installer.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: installer.path) else {
            throw GamePortError.invalid("\(installer.lastPathComponent) is not a Windows installer (.exe or .msi)")
        }
        var profile = try createProgramProfile(title: title ?? WindowsProgramFile.suggestedTitle(for: installer),
                                               engineID: engineID, progress: progress)
        let programs = try runInstaller(profile.id, installer: installer, progress: progress)
        if let first = programs.first {
            profile = try setProgram(profile.id, executable: first, retitle: title == nil)
        }
        return (profile, programs)
    }

    /// Runs an installer in the profile and waits until every program it started has closed. The installer is
    /// read where it is (its folder becomes drive Y: meanwhile, so the files next to it are found). Returns the
    /// programs it added to the C: drive, likeliest game first.
    @discardableResult
    public func runInstaller(_ profileID: String, installer: URL, progress: ProgressHandler? = nil) throws -> [URL] {
        let runner = try runner(for: profileID)
        let driveC = runner.prefix.appendingPathComponent("drive_c", isDirectory: true)
        let before = Self.programFiles(in: driveC)
        guard let windowsPath = try runner.mapGameDrive(installer.deletingLastPathComponent(), executable: installer) else {
            throw GamePortError.missing(installer.path)
        }
        let command = installer.pathExtension.lowercased() == "msi" ? ["msiexec", "/i", windowsPath] : [windowsPath]
        progress?("Running \(installer.lastPathComponent). Finish it in its window; the game is added when it closes.")
        let process = try runner.spawn(command, sync: SyncMode.none, logName: "installer.log",
                                       currentDirectory: installer.deletingLastPathComponent())
        process.waitUntilExit()
        try runner.waitForServer()
        let added = Self.programFiles(in: driveC).subtracting(before)
        return Self.rankedGamePrograms(added.map { driveC.appendingPathComponent($0) })
    }

    /// The `.exe` files on a C: drive, relative to it. Wine's own `windows` folder and temporary folders are left out.
    static func programFiles(in driveC: URL) -> Set<String> {
        let root = driveC.standardizedFileURL.resolvingSymlinksInPath().path
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: root, isDirectory: true),
                                                          includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files = Set<String>()
        for case let url as URL in walker {
            let name = url.lastPathComponent.lowercased()
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if (walker.level == 1 && name == "windows") || name == "temp" || name == "tmp" { walker.skipDescendants() }
                continue
            }
            guard name.hasSuffix(".exe") else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(root + "/") else { continue }
            files.insert(String(path.dropFirst(root.count + 1)))
        }
        return files
    }

    /// Names of programs that come with a game but are not it: uninstallers, setups, runtimes, crash reporters.
    static let helperNames = ["unins", "setup", "install", "redist", "vcredist", "vc_redist", "dxsetup", "dxwebsetup",
                              "directx", "dotnet", "ndp4", "oalinst", "physx", "crash", "report", "launcherhelper",
                              "update", "patch", "cef", "webhelper", "qtwebengine", "easyanticheat", "battleye"]

    /// Games first (any program whose name is not a helper's), bigger first; helpers last.
    static func rankedGamePrograms(_ files: [URL]) -> [URL] {
        func isHelper(_ url: URL) -> Bool {
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return helperNames.contains { name.contains($0) }
        }
        func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
        return files.sorted { a, b in
            let (ha, hb) = (isHelper(a), isHelper(b))
            if ha != hb { return !ha }
            let (sa, sb) = (size(a), size(b))
            return sa != sb ? sa > sb : a.path < b.path
        }
    }

    /// Sets the program Play starts. A file on the profile's C: drive is kept by its path there; any other is
    /// played where it is, its folder becoming the game's drive Y:. With `retitle` the profile takes the name of
    /// the folder around the program.
    @discardableResult
    public func setProgram(_ profileID: String, executable: URL, arguments: [String] = [], retitle: Bool = false) throws -> Profile {
        var profile = try profiles.load(profileID)
        guard executable.pathExtension.lowercased() == "exe", FileManager.default.fileExists(atPath: executable.path) else {
            throw GamePortError.invalid("\(executable.lastPathComponent) is not a Windows program (.exe)")
        }
        let driveC = profiles.prefix(profileID).appendingPathComponent("drive_c", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
        let file = executable.standardizedFileURL.resolvingSymlinksInPath()
        if file.path.hasPrefix(driveC + "/") {
            profile.program = WindowsProgram(path: String(file.path.dropFirst(driveC.count + 1)), arguments: arguments)
        } else {
            profile.program = WindowsProgram(path: file.lastPathComponent, folder: file.deletingLastPathComponent().path,
                                             arguments: arguments)
        }
        if retitle { profile.title = WindowsProgramFile.suggestedTitle(for: file) }
        try profiles.save(profile)
        return profile
    }

    /// Starts a profile's own program, in its folder (so the game finds the files next to it).
    func playProgram(_ program: WindowsProgram, runner: WineRunner) throws -> Process {
        let file = program.file(prefix: runner.prefix)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw GamePortError.missing("\(file.path) (moved, deleted, or on a drive that is not connected)")
        }
        let windowsPath: String
        if let folder = program.folder {
            guard let path = try runner.mapGameDrive(URL(fileURLWithPath: folder, isDirectory: true), executable: file) else {
                throw GamePortError.invalid("\(program.path) is not inside \(folder)")
            }
            windowsPath = path
        } else {
            windowsPath = WineRunner.windowsPath(cDriveRelative: program.path)
        }
        try runner.killAll()
        return try runner.spawn([windowsPath] + program.arguments, logName: "game.log",
                                currentDirectory: file.deletingLastPathComponent())
    }
}
