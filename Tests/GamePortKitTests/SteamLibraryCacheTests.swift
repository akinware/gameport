import XCTest
@testable import GamePortKit

final class SteamLibraryCacheTests: XCTestCase {
    /// The Steam library's artwork folders name every item in it: games are kept, by appinfo's name, while DLC,
    /// tools, items appinfo does not know, other folders and the games already found are left out.
    func testTheLibraryCacheListsTheGamesNotFoundYet() throws {
        let fm = FileManager.default
        let steam = fm.temporaryDirectory.appendingPathComponent("steam-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: steam) }
        for name in ["220", "1100", "228980", "999999", "570", "assets", "0"] {
            try fm.createDirectory(at: steam.appendingPathComponent("appcache/librarycache/\(name)"), withIntermediateDirectories: true)
        }
        let info: [Int: SteamAppInfoRecord] = [
            220: SteamAppInfoRecord(appID: 220, name: "Half-Life 2", appType: "Game", osList: ["windows", "macos"]),
            1100: SteamAppInfoRecord(appID: 1100, name: "Some DLC", appType: "DLC", osList: ["windows"]),
            228980: SteamAppInfoRecord(appID: 228980, name: "Steamworks Common Redistributables", appType: "Tool", osList: []),
            570: SteamAppInfoRecord(appID: 570, name: "Dota 2", appType: "game", osList: ["windows"]),
        ]

        let games = ExternalDiscovery.scanMacSteamLibrary(steamRoot: steam, appInfo: info, excluding: [570])

        XCTAssertEqual(games.map(\.appID), [220])
        XCTAssertEqual(games.first?.title, "Half-Life 2")
        XCTAssertEqual(games.first?.playtimeMinutes, 0)
        XCTAssertNil(games.first?.lastPlayed)
        XCTAssertTrue(games.first?.supportsMacOS ?? false)
    }

    func testNoSteamFolderListsNothing() {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        XCTAssertTrue(ExternalDiscovery.scanMacSteamLibrary(steamRoot: missing, appInfo: [:]).isEmpty)
    }
}
