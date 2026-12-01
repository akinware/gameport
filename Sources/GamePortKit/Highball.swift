import Foundation

/// A Windows game in Highball's library (https://github.com/gauthierpiarrette/highball), found by reading
/// Highball's data folder. GamePort never changes Highball's files and never runs its engines: Play asks the
/// Highball app to start the game with its `highball://play/...` link, so the game runs with the environment,
/// graphics mode and fixes the player set up there.
public struct HighballGame: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// Installed by the Windows Steam inside a Highball environment.
        case steam(appID: Int)
        /// A program the player added to an environment (an installer's game, a dropped `.exe`).
        case program(id: UUID)
    }

    public let kind: Kind
    /// The store's or the program's own name, used to find the game's files and artwork.
    public let title: String
    /// The name the player gave the game in Highball (Rename…), shown instead of `title`.
    public var customName: String?
    /// The Highball environment (its bottle folder's name) that holds the game.
    public let environment: String
    /// The game's folder on this Mac, when known.
    public let folder: URL?
    /// What Steam reported; nil for added programs (folders are not measured).
    public let sizeOnDisk: Int64?
    /// The Steam folder name (`steamapps/common/<installDir>`); empty for added programs.
    public let installDir: String
    /// The program's own file, for added programs.
    public let executable: URL?

    public init(kind: Kind, title: String, environment: String, folder: URL? = nil, sizeOnDisk: Int64? = nil,
                installDir: String = "", executable: URL? = nil) {
        self.kind = kind; self.title = title; self.environment = environment; self.folder = folder
        self.sizeOnDisk = sizeOnDisk; self.installDir = installDir; self.executable = executable
    }

    /// Highball's library id: `steam:<appid>` or `pin:<environment>:<uuid>`.
    public var id: String {
        switch kind {
        case .steam(let appID): return "steam:\(appID)"
        case .program(let uuid): return "pin:\(environment):\(uuid.uuidString)"
        }
    }

    /// What the player sees: their own name for the game, else its own.
    public var displayTitle: String { customName ?? title }

    public var steamAppID: Int? {
        if case .steam(let appID) = kind { return appID }
        return nil
    }
}

/// Read-only discovery of Highball's library, and the link that asks Highball to start one of its games.
public enum HighballLibrary {
    public static let bundleID = "app.highball.Highball"
    public static let website = "https://github.com/gauthierpiarrette/highball"

    /// `~/Library/Application Support/Highball`, Highball's data folder unless the player moved it.
    public static func defaultHome(userHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        userHome.appendingPathComponent("Library/Application Support/Highball", isDirectory: true)
    }

    /// Highball's data folder: the one its `config.json` names (`{"home": "/Volumes/Games/Highball"}`) when that
    /// folder is there, else the default one.
    public static func home(defaultHome: URL = defaultHome()) -> URL {
        let config = defaultHome.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["home"] as? String, !path.isEmpty else { return defaultHome }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return defaultHome }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Launchers Highball keeps as programs; they are not games.
    static let launcherNames: Set<String> = ["steam", "epic games", "battle.net", "gog galaxy", "ea app",
                                             "ubisoft connect", "rockstar launcher", "rockstar"]

    /// Every installed game in every environment, the first environment (by name) winning a Steam game installed in
    /// several. Games the player hid in Highball are left out.
    public static func scan(home: URL) -> [HighballGame] {
        let fm = FileManager.default
        let bottles = home.appendingPathComponent("bottles", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: bottles.path) else { return [] }
        let hidden = hiddenIDs(home: home)
        let renamed = customNames(home: home)
        var seenSteam = Set<Int>()
        var games: [HighballGame] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let folder = bottles.appendingPathComponent(name, isDirectory: true)
            for var game in self.games(inEnvironment: folder, name: name) where !hidden.contains(game.id) {
                if let appID = game.steamAppID, !seenSteam.insert(appID).inserted { continue }
                game.customName = customName(for: game, in: renamed)
                games.append(game)
            }
        }
        return games
    }

    /// The games of one environment folder (`bottles/<name>`): its Windows Steam's installed games, then the
    /// programs added to it whose file is there.
    static func games(inEnvironment folder: URL, name: String) -> [HighballGame] {
        guard let settings = settingsData(in: folder) else { return [] }
        let driveC = folder.appendingPathComponent("drive_c", isDirectory: true)
        var games: [HighballGame] = []
        let steamRoot = driveC.appendingPathComponent("Program Files (x86)/Steam", isDirectory: true)
        for library in steamLibraries(steamRoot: steamRoot, driveC: driveC) {
            for game in ExternalDiscovery.scanSteamApps(in: library, inspectFolders: true) where game.fullyInstalled {
                games.append(HighballGame(kind: .steam(appID: game.appID), title: game.name, environment: name,
                                          folder: game.folder, sizeOnDisk: game.sizeOnDisk, installDir: game.installDir))
            }
        }
        for program in programs(inSettings: settings) where !launcherNames.contains(program.name.lowercased()) {
            let file = program.path.hasPrefix("/") ? URL(fileURLWithPath: program.path)
                : driveC.appendingPathComponent(program.path)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            games.append(HighballGame(kind: .program(id: program.id), title: program.name, environment: name,
                                      folder: file.deletingLastPathComponent(), executable: file))
        }
        return games
    }

    /// `bottle.json`, or `gin.json` in environments made by older Highball versions.
    static func settingsData(in folder: URL) -> Data? {
        for file in ["bottle.json", "gin.json"] {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(file)) { return data }
        }
        return nil
    }

    /// The `pins` of an environment's settings: the programs added to it, with their path relative to `drive_c`
    /// (or absolute, for a program outside the environment).
    static func programs(inSettings data: Data) -> [(id: UUID, name: String, path: String)] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pins = object["pins"] as? [[String: Any]] else { return [] }
        return pins.compactMap { pin in
            guard let raw = pin["id"] as? String, let id = UUID(uuidString: raw),
                  let name = (pin["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let path = pin["path"] as? String, !path.isEmpty else { return nil }
            return (id, name, path)
        }
    }

    /// The environment's Steam library folders: Steam's own, and the others its `libraryfolders.vdf` lists on
    /// drive C: (other drive letters point to folders this scan does not follow).
    static func steamLibraries(steamRoot: URL, driveC: URL) -> [URL] {
        let main = steamRoot.appendingPathComponent("steamapps", isDirectory: true)
        guard FileManager.default.fileExists(atPath: main.path) else { return [] }
        var libraries = [main]
        if let text = try? String(contentsOf: main.appendingPathComponent("libraryfolders.vdf"), encoding: .utf8) {
            for path in ExternalDiscovery.parseLibraryFolderPaths(text) {
                let windows = path.replacingOccurrences(of: "\\\\", with: "\\")
                guard windows.lowercased().hasPrefix("c:\\") else { continue }
                let relative = windows.dropFirst(3).replacingOccurrences(of: "\\", with: "/")
                let steamapps = driveC.appendingPathComponent(relative, isDirectory: true)
                    .appendingPathComponent("steamapps", isDirectory: true)
                if !libraries.contains(where: { $0.standardizedFileURL.path == steamapps.standardizedFileURL.path }) {
                    libraries.append(steamapps)
                }
            }
        }
        return libraries
    }

    /// The library ids the player hid in Highball (`library.json`'s `hidden`).
    static func hiddenIDs(home: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("library.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hidden = object["hidden"] as? [String] else { return [] }
        return Set(hidden)
    }

    /// The names the player gave games in Highball (`names.json`: library id → name). Unreadable reads as none.
    static func customNames(home: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("names.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object.compactMapValues { value in
            guard let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }
    }

    /// The player's name for a game: kept under its library id, or, for a program, under the id it had before its
    /// environment was renamed (the program's uuid stays the same; the first such id by name wins).
    static func customName(for game: HighballGame, in names: [String: String]) -> String? {
        if let name = names[game.id] { return name }
        guard case .program(let uuid) = game.kind else { return nil }
        let suffix = ":" + uuid.uuidString.lowercased()
        return names.keys.filter { $0.hasPrefix("pin:") && $0.lowercased().hasSuffix(suffix) }.sorted().first.flatMap { names[$0] }
    }

    /// The link that asks Highball to start the game, as Highball's own Mac shortcuts do. It carries the token
    /// Highball keeps in `launch-token` when there is one, so the game starts without Highball asking first; without
    /// it Highball asks once. GamePort only reads the token, never writes one.
    public static func playURL(for game: HighballGame, home: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "highball"
        components.host = "play"
        switch game.kind {
        case .steam(let appID):
            guard appID > 0 else { return nil }
            components.path = "/steam/\(appID)"
        case .program(let id):
            guard !game.environment.isEmpty, !game.environment.contains("/") else { return nil }
            components.path = "/pin/\(game.environment)/\(id.uuidString)"
        }
        if let token = try? String(contentsOf: home.appendingPathComponent("launch-token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty,
           token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            components.queryItems = [URLQueryItem(name: "t", value: token)]
        }
        return components.url
    }

    /// Lowercased pieces of a command line only the game's own processes have (`MacSteamWindowsLaunch.markers`):
    /// its Steam folder, or the added program's file name.
    public static func markers(for game: HighballGame) -> [String] {
        switch game.kind {
        case .steam:
            let exe = game.folder.flatMap { SteamDepotManager.discoverMainExecutable(in: $0, preferredName: game.title) }
            return MacSteamWindowsLaunch.markers(installDir: game.installDir, executable: exe)
        case .program:
            guard let name = game.executable?.lastPathComponent.lowercased(), name.hasSuffix(".exe") else { return [] }
            return [name]
        }
    }
}
