import XCTest
@testable import GamePortKit

final class LauncherPlaytimeTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("playtime-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func localConfig(_ apps: [(Int, Int, Int)]) -> String {
        let entries = apps.map { appID, minutes, lastPlayed in
            """
                        "\(appID)"
                        {
                            "LastPlayed"        "\(lastPlayed)"
                            "Playtime"        "\(minutes)"
                        }
            """
        }.joined(separator: "\n")
        return """
        "UserLocalConfigStore"
        {
            "Software"
            {
                "Valve"
                {
                    "Steam"
                    {
                        "apps"
                        {
        \(entries)
                        }
                    }
                }
            }
        }
        """
    }

    /// Two Windows Steam prefixes signed in to one account: each holds Steam's total as of its last sign-in, so
    /// the higher total and the later date are the game's, never their sum.
    func testSteamCountsFromEveryPrefixTakeTheFreshest() throws {
        let first = root.appendingPathComponent("a", isDirectory: true)
        let second = root.appendingPathComponent("b", isDirectory: true)
        try write(localConfig([(1623730, 120, 1_700_000_000), (570, 30, 1_600_000_000)]),
                  "a/drive_c/Program Files (x86)/Steam/userdata/42/config/localconfig.vdf")
        try write(localConfig([(1623730, 95, 1_700_500_000)]),
                  "b/drive_c/Program Files (x86)/Steam/userdata/42/config/localconfig.vdf")

        let counts = LauncherPlaytimes.steam(folders: [first, second].map(LauncherPlaytimes.windowsSteamFolder(prefix:)))

        XCTAssertEqual(counts[1623730]?.minutes, 120)
        XCTAssertEqual(counts[1623730]?.lastPlayed, Date(timeIntervalSince1970: 1_700_500_000))
        XCTAssertEqual(counts[570]?.minutes, 30)
    }

    /// Highball's session log: a Steam game's sessions add up by app id, an added program's by its environment and
    /// either of its names; a line that cannot be read is skipped.
    func testHighballSessionsAddUpPerGame() throws {
        try write("""
        {"title":"Palworld","bottle":"Games","appid":1623730,"started":"2026-12-01T10:00:00Z","ended":"2026-12-01T11:00:00Z","reason":"ended"}
        not json
        {"title":"Palworld","bottle":"Other","appid":1623730,"started":"2026-12-02T10:00:00Z","ended":"2026-12-02T10:30:00Z","reason":"stopped"}
        {"title":"My Shooter","bottle":"Games","started":"2026-12-03T20:00:00Z","ended":"2026-12-03T20:20:00Z","reason":"ended"}
        {"title":"Shooter","bottle":"Elsewhere","started":"2026-12-03T21:00:00Z","ended":"2026-12-03T23:00:00Z","reason":"ended"}
        """, "logs/sessions.jsonl")
        var program = HighballGame(kind: .program(id: UUID()), title: "Shooter", environment: "Games")
        program.customName = "My Shooter"
        let steam = HighballGame(kind: .steam(appID: 1623730), title: "Palworld", environment: "Games")
        let unplayed = HighballGame(kind: .steam(appID: 570), title: "Dota 2", environment: "Games")

        let counts = LauncherPlaytimes.highball(home: root, games: [steam, program, unplayed])

        XCTAssertEqual(counts[steam.id]?.seconds, 5_400)
        XCTAssertEqual(counts[steam.id]?.lastPlayed, ISO8601DateFormatter().date(from: "2026-12-02T10:30:00Z"))
        XCTAssertEqual(counts[program.id]?.seconds, 1_200)
        XCTAssertNil(counts[unplayed.id])
    }

    func testCombinedTakesTheLargerTotalAndTheLaterDate() {
        let steam = LauncherPlaytime(seconds: 600, lastPlayed: Date(timeIntervalSince1970: 100))
        let own = LauncherPlaytime(seconds: 900, lastPlayed: Date(timeIntervalSince1970: 50))
        XCTAssertEqual(steam.combined(with: own), LauncherPlaytime(seconds: 900, lastPlayed: Date(timeIntervalSince1970: 100)))
        XCTAssertEqual(steam.combined(with: nil), steam)
    }
}
