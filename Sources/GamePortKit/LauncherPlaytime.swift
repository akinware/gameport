import Foundation

/// How long a game was played, and when last, as the launcher that runs it counts it itself. Read only: GamePort
/// never writes any launcher's files.
public struct LauncherPlaytime: Sendable, Equatable {
    public var seconds: TimeInterval
    public var lastPlayed: Date?

    public init(seconds: TimeInterval, lastPlayed: Date?) {
        self.seconds = seconds
        self.lastPlayed = lastPlayed
    }

    public var minutes: Int { Int(seconds / 60) }

    /// Two counts of the same play (two copies of Steam's total, or a launcher's and GamePort's own): the larger
    /// total and the later date, never their sum.
    public func combined(with other: LauncherPlaytime?) -> LauncherPlaytime {
        guard let other else { return self }
        return LauncherPlaytime(seconds: max(seconds, other.seconds),
                                lastPlayed: [lastPlayed, other.lastPlayed].compactMap { $0 }.max())
    }

    /// A list of sessions added up: their total, and the latest end.
    static func adding(_ sessions: [(started: Date, seconds: TimeInterval)]) -> LauncherPlaytime? {
        guard !sessions.isEmpty else { return nil }
        return LauncherPlaytime(seconds: sessions.reduce(0) { $0 + max(0, $1.seconds) },
                                lastPlayed: sessions.map { $0.started.addingTimeInterval(max(0, $0.seconds)) }.max())
    }
}

public enum LauncherPlaytimes {
    /// Steam's own count of each game (`Playtime`, `LastPlayed` in `userdata/<account>/config/localconfig.vdf`), from
    /// every Steam folder given: Mac Steam's and the Windows Steam of each Wine prefix. Each copy holds the account's
    /// total as of its last sign-in, and a Windows Steam writes its own games' time at once, so per game the highest
    /// total and the latest date win.
    public static func steam(folders: [URL]) -> [Int: LauncherPlaytime] {
        var byAppID: [Int: LauncherPlaytime] = [:]
        for folder in folders {
            let userdata = folder.appendingPathComponent("userdata", isDirectory: true)
            for game in ExternalDiscovery.scanMacSteamOwnedGames(in: userdata) {
                let count = LauncherPlaytime(seconds: TimeInterval(game.playtimeMinutes * 60), lastPlayed: game.lastPlayed)
                byAppID[game.appID] = count.combined(with: byAppID[game.appID])
            }
        }
        return byAppID
    }

    /// The Windows Steam folder of a Wine prefix (or a bottle, or a Highball environment).
    public static func windowsSteamFolder(prefix: URL) -> URL {
        prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam", isDirectory: true)
    }

    /// One line of Highball's `logs/sessions.jsonl`: a finished session (the fields GamePort reads).
    struct HighballSession: Decodable {
        var title: String
        var bottle: String
        var appid: Int?
        var started: Date
        var ended: Date
    }

    /// Highball's own count of its games: the sessions it logged as they ended (`logs/sessions.jsonl` in its data
    /// folder), per game library id (`HighballGame.id`). A Steam game's sessions count wherever it ran; an added
    /// program's are the ones in its environment under its own name or the one the player gave it.
    public static func highball(home: URL, games: [HighballGame]) -> [String: LauncherPlaytime] {
        let file = home.appendingPathComponent("logs/sessions.jsonl")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var steam: [Int: [(Date, TimeInterval)]] = [:]
        var programs: [String: [(Date, TimeInterval)]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let session = try? decoder.decode(HighballSession.self, from: Data(line.utf8)) else { continue }
            let entry = (session.started, session.ended.timeIntervalSince(session.started))
            if let appID = session.appid, appID > 0 {
                steam[appID, default: []].append(entry)
            } else {
                programs[programKey(environment: session.bottle, name: session.title), default: []].append(entry)
            }
        }
        var result: [String: LauncherPlaytime] = [:]
        for game in games {
            let sessions: [(Date, TimeInterval)]
            switch game.kind {
            case .steam(let appID):
                sessions = steam[appID] ?? []
            case .program:
                let names = Set([game.title, game.customName].compactMap { $0 }.map { programKey(environment: game.environment, name: $0) })
                sessions = names.flatMap { programs[$0] ?? [] }
            }
            if let count = LauncherPlaytime.adding(sessions.map { (started: $0.0, seconds: $0.1) }) { result[game.id] = count }
        }
        return result
    }

    static func programKey(environment: String, name: String) -> String {
        environment + "\u{0}" + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// GamePort's own record of a profile's plays (`profiles/<id>/plays.json`).
    public static func gamePort(_ plays: [PlayRecord]) -> LauncherPlaytime? {
        LauncherPlaytime.adding(plays.map { (started: $0.startedAt, seconds: TimeInterval($0.seconds)) })
    }
}
