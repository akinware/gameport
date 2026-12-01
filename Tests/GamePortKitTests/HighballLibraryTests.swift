import XCTest
@testable import GamePortKit

final class HighballLibraryTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let program = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let launcher = UUID(uuidString: "AAAAAAAA-2222-3333-4444-555555555555")!
    private let missing = UUID(uuidString: "BBBBBBBB-2222-3333-4444-555555555555")!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("highball-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func manifest(_ appID: Int, _ name: String, _ dir: String, flags: Int = 4) -> String {
        """
        "AppState"
        {
            "appid"        "\(appID)"
            "name"        "\(name)"
            "installdir"        "\(dir)"
            "StateFlags"        "\(flags)"
            "SizeOnDisk"        "1000"
        }
        """
    }

    private func settings(pins: [(UUID, String, String)]) -> String {
        let list = pins.map { #"{"id":"\#($0.0.uuidString)","name":"\#($0.1)","path":"\#($0.2)","arguments":[]}"# }
        return #"{"name":"x","engineID":"e","pins":[\#(list.joined(separator: ","))]}"#
    }

    /// Two environments: "Games" with Windows Steam games and added programs, "Old" from an older Highball.
    private func makeHome() throws -> URL {
        let home = root.appendingPathComponent("Highball", isDirectory: true)
        let steam = "Highball/bottles/Games/drive_c/Program Files (x86)/Steam/steamapps"
        try write(manifest(620, "Portal 2", "Portal 2"), "\(steam)/appmanifest_620.acf")
        try write("", "\(steam)/common/Portal 2/portal2.exe")
        try write(manifest(400, "Portal", "Portal", flags: 1026), "\(steam)/appmanifest_400.acf")
        try write(manifest(228980, "Steamworks Common Redistributables", "Steamworks Shared"), "\(steam)/appmanifest_228980.acf")
        try write(manifest(70, "Half-Life", "Half-Life"), "Highball/bottles/Games/drive_c/Games/steamapps/appmanifest_70.acf")
        try write(#""libraryfolders" { "0" { "path" "C:\\Program Files (x86)\\Steam" } "1" { "path" "C:\\Games" } "2" { "path" "D:\\Lib" } }"#,
                  "\(steam)/libraryfolders.vdf")
        try write("", "Highball/bottles/Games/drive_c/GOG Games/Witcher/witcher.exe")
        try write(settings(pins: [(program, "The Witcher", "GOG Games/Witcher/witcher.exe"),
                                  (launcher, "Steam", "Program Files (x86)/Steam/steam.exe"),
                                  (missing, "Gone", "Games/gone.exe")]),
                  "Highball/bottles/Games/bottle.json")
        let old = "Highball/bottles/Old/drive_c/Program Files (x86)/Steam/steamapps"
        try write(manifest(620, "Portal 2", "Portal 2"), "\(old)/appmanifest_620.acf")
        try write(manifest(220, "Half-Life 2", "Half-Life 2"), "\(old)/appmanifest_220.acf")
        try write(settings(pins: []), "Highball/bottles/Old/gin.json")
        try write("", "Highball/bottles/NoSettings/drive_c/x")
        return home
    }

    func testFindsInstalledSteamGamesAndAddedProgramsButNotLaunchersOrMissingFiles() throws {
        let games = HighballLibrary.scan(home: try makeHome())
        XCTAssertEqual(games.map(\.id), ["steam:620", "steam:70", "pin:Games:\(program.uuidString)", "steam:220"])
        let portal = try XCTUnwrap(games.first)
        XCTAssertEqual(portal.title, "Portal 2")
        XCTAssertEqual(portal.environment, "Games")
        XCTAssertEqual(portal.sizeOnDisk, 1000)
        XCTAssertEqual(portal.folder?.lastPathComponent, "Portal 2")
        let witcher = try XCTUnwrap(games.first { $0.steamAppID == nil })
        XCTAssertEqual(witcher.title, "The Witcher")
        XCTAssertEqual(witcher.executable?.lastPathComponent, "witcher.exe")
        XCTAssertEqual(HighballLibrary.markers(for: witcher), ["witcher.exe"])
        XCTAssertEqual(games.first { $0.steamAppID == 220 }?.environment, "Old", "older environments keep gin.json")
    }

    func testGamesHiddenInHighballStayHidden() throws {
        let home = try makeHome()
        try write(#"{"formatVersion":1,"items":{},"hidden":["steam:70","pin:Games:\#(program.uuidString)"]}"#, "Highball/library.json")
        XCTAssertEqual(HighballLibrary.scan(home: home).map(\.id), ["steam:620", "steam:220"])
    }

    func testNamesGivenInHighballAreShownWhileTheGamesOwnNamesStay() throws {
        let home = try makeHome()
        // The Witcher was renamed when its environment was still called "Before"; a blank name is no name.
        try write(#"{"steam:620":"Portal Two","pin:Before:\#(program.uuidString)":"Witcher 1","steam:220":"  "}"#,
                  "Highball/names.json")
        let games = HighballLibrary.scan(home: home)
        let portal = try XCTUnwrap(games.first { $0.steamAppID == 620 })
        XCTAssertEqual(portal.displayTitle, "Portal Two")
        XCTAssertEqual(portal.title, "Portal 2", "files and artwork are still found by the game's own name")
        XCTAssertEqual(portal.id, "steam:620", "the library id never changes with the name")
        let witcher = try XCTUnwrap(games.first { $0.steamAppID == nil })
        XCTAssertEqual(witcher.displayTitle, "Witcher 1")
        XCTAssertEqual(HighballLibrary.markers(for: witcher), ["witcher.exe"])
        XCTAssertEqual(games.first { $0.steamAppID == 220 }?.displayTitle, "Half-Life 2")
        XCTAssertEqual(games.first { $0.steamAppID == 70 }?.customName, nil)

        try write("not json", "Highball/names.json")
        XCTAssertEqual(HighballLibrary.scan(home: home).map(\.displayTitle), ["Portal 2", "Half-Life", "The Witcher", "Half-Life 2"])
    }

    func testChosenDataFolderIsFollowedOnlyWhenItIsThere() throws {
        let defaultHome = root.appendingPathComponent("Default", isDirectory: true)
        let moved = root.appendingPathComponent("External/Highball", isDirectory: true)
        try fm.createDirectory(at: moved, withIntermediateDirectories: true)
        try write(#"{"home":"\#(moved.path)"}"#, "Default/config.json")
        XCTAssertEqual(HighballLibrary.home(defaultHome: defaultHome).standardizedFileURL.path, moved.standardizedFileURL.path)
        try write(#"{"home":"/Volumes/Ejected/Highball"}"#, "Default/config.json")
        XCTAssertEqual(HighballLibrary.home(defaultHome: defaultHome), defaultHome)
    }

    func testPlayLinksNameTheGameAndCarryTheTokenOnlyWhenHighballMadeOne() throws {
        let home = root.appendingPathComponent("Highball", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let steam = HighballGame(kind: .steam(appID: 620), title: "Portal 2", environment: "Games")
        XCTAssertEqual(HighballLibrary.playURL(for: steam, home: home)?.absoluteString, "highball://play/steam/620")
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("launch-token").path), "never writes a token")
        try write("abc123def\n", "Highball/launch-token")
        let added = HighballGame(kind: .program(id: program), title: "The Witcher", environment: "My Games")
        XCTAssertEqual(HighballLibrary.playURL(for: added, home: home)?.absoluteString,
                       "highball://play/pin/My%20Games/\(program.uuidString)?t=abc123def")
        try write("bad token&x=1", "Highball/launch-token")
        XCTAssertEqual(HighballLibrary.playURL(for: steam, home: home)?.absoluteString, "highball://play/steam/620")
    }

    func testNothingIsListedWithoutAHighballFolder() {
        XCTAssertEqual(HighballLibrary.scan(home: root.appendingPathComponent("none")), [])
    }
}
