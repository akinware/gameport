import XCTest
@testable import GamePortKit

final class WindowsProgramTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("gp-programs-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    @discardableResult
    private func touch(_ path: String, bytes: Int = 0) throws -> URL {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
        return url
    }

    func testInstallersAreToldFromGames() {
        for name in ["setup.exe", "Setup.exe", "setup_hollow_knight_1.5.78_(64bit)_(12345).exe", "game_installer.exe",
                     "MyGame-Setup.exe", "package.msi", "install.exe"] {
            XCTAssertTrue(WindowsProgramFile.looksLikeInstaller(URL(fileURLWithPath: "/x/\(name)")), name)
        }
        for name in ["hollow_knight.exe", "Game.exe", "UpsetEngine.exe", "readme.txt"] {
            XCTAssertFalse(WindowsProgramFile.looksLikeInstaller(URL(fileURLWithPath: "/x/\(name)")), name)
        }
    }

    func testTitlesComeFromTheInstallerOrTheGamesFolder() {
        XCTAssertEqual(WindowsProgramFile.suggestedTitle(for: URL(fileURLWithPath: "/Volumes/G/setup_hollow_knight_1.5.78_(64bit)_(12345).exe")),
                       "Hollow Knight")
        XCTAssertEqual(WindowsProgramFile.suggestedTitle(for: URL(fileURLWithPath: "/Volumes/G/Games/Celeste/Celeste.exe")), "Celeste")
        XCTAssertEqual(WindowsProgramFile.suggestedTitle(for: URL(fileURLWithPath: "/Volumes/G/Ori/Binaries/Win64/ori.exe")), "Ori")
        XCTAssertEqual(WindowsProgramFile.suggestedTitle(for: URL(fileURLWithPath: "/Volumes/G/Old Game/setup.exe")), "Old Game",
                       "a plain setup.exe takes its folder's name")
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(WindowsProgramFile.suggestedTitle(for: home.appendingPathComponent("Downloads/setup.exe")), "Setup",
                       "never the user's own folder name")
    }

    func testProgramsOnTheCDriveSkipWindowsAndTemporaryFolders() throws {
        try touch("c/windows/system32/notepad.exe")
        try touch("c/users/me/Temp/setup.tmp.exe")
        try touch("c/GOG Games/Hollow Knight/hollow_knight.exe")
        try touch("c/GOG Games/Hollow Knight/unins000.exe")
        XCTAssertEqual(GamePort.programFiles(in: root.appendingPathComponent("c")),
                       ["GOG Games/Hollow Knight/hollow_knight.exe", "GOG Games/Hollow Knight/unins000.exe"])
    }

    func testTheGameComesBeforeItsHelpersAndBiggerBeforeSmaller() throws {
        let uninstaller = try touch("g/unins000.exe", bytes: 5000)
        let crash = try touch("g/CrashReporter.exe", bytes: 9000)
        let tool = try touch("g/tool.exe", bytes: 100)
        let game = try touch("g/game.exe", bytes: 2000)
        XCTAssertEqual(GamePort.rankedGamePrograms([uninstaller, tool, crash, game]).map(\.lastPathComponent),
                       ["game.exe", "tool.exe", "CrashReporter.exe", "unins000.exe"])
    }

    func testTheProgramIsKeptByItsPlaceOnCOrPlayedInItsOwnFolder() throws {
        let kit = GamePort(paths: Paths(root: root.appendingPathComponent("home")))
        try kit.paths.ensure(kit.paths.profiles)
        try fm.createDirectory(at: kit.profiles.directory("win-celeste"), withIntermediateDirectories: true)
        try kit.profiles.save(Profile(id: "win-celeste", title: "Celeste", recipeID: nil, engineID: "e"))

        let installed = try touch("home/profiles/win-celeste/prefix/drive_c/Games/Celeste/Celeste.exe")
        var profile = try kit.setProgram("win-celeste", executable: installed, retitle: true)
        XCTAssertEqual(profile.program, WindowsProgram(path: "Games/Celeste/Celeste.exe"))
        XCTAssertEqual(profile.title, "Celeste")
        XCTAssertEqual(profile.program?.file(prefix: kit.profiles.prefix("win-celeste")).resolvingSymlinksInPath(),
                       installed.resolvingSymlinksInPath())

        let portable = try touch("Portable/Celeste/Celeste.exe")
        profile = try kit.setProgram("win-celeste", executable: portable, arguments: ["-windowed"])
        XCTAssertEqual(profile.program?.path, "Celeste.exe")
        XCTAssertEqual(profile.program?.folder, portable.deletingLastPathComponent().resolvingSymlinksInPath().path)
        XCTAssertEqual(profile.program?.arguments, ["-windowed"])
        XCTAssertEqual(try kit.profiles.load("win-celeste").program, profile.program, "saved with the profile")

        XCTAssertThrowsError(try kit.setProgram("win-celeste", executable: try touch("Portable/readme.txt")))
        XCTAssertThrowsError(try kit.setProgram("win-celeste", executable: root.appendingPathComponent("gone.exe")))
    }

    func testProfileIDsAreSafeAndNumberedWhenTaken() throws {
        let kit = GamePort(paths: Paths(root: root))
        XCTAssertEqual(kit.programProfileID(for: "Hollow Knight: Silksong"), "win-hollow-knight-silksong")
        XCTAssertEqual(kit.programProfileID(for: "日本語"), "win-game")
        try fm.createDirectory(at: kit.profiles.directory("win-celeste"), withIntermediateDirectories: true)
        try fm.createDirectory(at: kit.profiles.directory("win-celeste-2"), withIntermediateDirectories: true)
        XCTAssertEqual(kit.programProfileID(for: "Celeste"), "win-celeste-3")
    }

    func testOlderProfilesWithoutAProgramStillLoad() throws {
        let json = #"{"schema":1,"id":"p","title":"P","engineID":"e","metalHUD":false,"environment":{},"createdAt":0}"#
        let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertNil(profile.program)
    }
}
