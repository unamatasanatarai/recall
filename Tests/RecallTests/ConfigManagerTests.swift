import Foundation
import CoreGraphics

struct ConfigManagerTests {
    static func testDefaultConfigurationValues() throws {
        let config = ConfigManager.shared

        try check(config.maxChunkDuration == 10.0, "Expected maxChunkDuration to be 10.0")
        try check(config.targetFrameRate == 30, "Expected 30 fps")
        try check(config.defaultMaxStorageMB == 1000, "Expected defaultMaxStorageMB to be 1000")
        try check(config.defaultMaxStorageMinutes == 60, "Expected defaultMaxStorageMinutes to be 60")
        try check(config.minDragDistance == 200.0, "Expected minDragDistance to be 200.0")
        try check(config.screenHeightDragRatio == 0.5, "Expected screenHeightDragRatio to be 0.5")
        try check(config.minExportOffsetSeconds == 1.0, "Expected minExportOffsetSeconds to be 1.0")
        try check(config.doublePressQuitThreshold == 2.0, "Expected doublePressQuitThreshold to be 2.0")
    }

    static func testExportOffsetStepsStartFineAndIncrease() throws {
        let steps = ConfigManager.shared.exportOffsetSteps
        try check(steps.first == 10, "The first drag step should be 10 s, got \(String(describing: steps.first))")
        try check(zip(steps, steps.dropFirst()).allSatisfy { $0 < $1 }, "Steps must be strictly increasing")
    }

    static func testStorageLivesInPrivateCacheDirectory() throws {
        let config = ConfigManager.shared
        // The test runner points RECALL_CACHE_DIR at a sandbox.
        try check(config.cacheDirectoryOverride != nil, "Tests must run with RECALL_CACHE_DIR set")
        try check(config.defaultBaseCacheDirectory == config.cacheDirectoryOverride, "The override must win")
        try check(config.defaultChunksDirectory.lastPathComponent == "chunks.noindex", "Chunks need the .noindex suffix to stay out of Spotlight")
        try check(config.legacyCacheDirectory == nil, "Legacy migration must be disabled under an override")
    }

    static func testDefaultExportsLocation() throws {
        let expected = ConfigManager.videosDirectory(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser
        ).appendingPathComponent("Recall-exports")
        try check(ConfigManager.shared.defaultExportsDirectory.path == expected.path, "Exports URL path mismatch: \(ConfigManager.shared.defaultExportsDirectory.path)")
    }

    static func testVideosDirectoryFallsBackToMovies() throws {
        let home = TestSandbox.makeDirectory("xdg_home_empty")
        let dir = ConfigManager.videosDirectory(environment: [:], home: home)
        try check(dir.lastPathComponent == "Movies", "Expected the macOS Movies folder, got \(dir.path)")
    }

    static func testVideosDirectoryHonorsEnvironment() throws {
        let home = URL(fileURLWithPath: "/Users/someone")
        let direct = ConfigManager.videosDirectory(environment: ["XDG_VIDEOS_DIR": "/Volumes/Media/Videos"], home: home)
        try check(direct.path == "/Volumes/Media/Videos", "XDG_VIDEOS_DIR should win, got \(direct.path)")
        let expanded = ConfigManager.videosDirectory(environment: ["XDG_VIDEOS_DIR": "$HOME/Clips"], home: home)
        try check(expanded.path == "/Users/someone/Clips", "$HOME should expand, got \(expanded.path)")
        let relative = ConfigManager.videosDirectory(environment: ["XDG_VIDEOS_DIR": "Clips"], home: home)
        try check(relative.lastPathComponent == "Movies", "A relative path must be ignored, got \(relative.path)")
    }

    static func testVideosDirectoryReadsUserDirsFile() throws {
        let home = TestSandbox.makeDirectory("xdg_home")
        let configHome = TestSandbox.makeDirectory("xdg_config")
        try """
        # written by xdg-user-dirs-update
        XDG_DESKTOP_DIR="$HOME/Desktop"
        XDG_VIDEOS_DIR="$HOME/Videos"
        """.write(to: configHome.appendingPathComponent("user-dirs.dirs"), atomically: true, encoding: .utf8)

        let dir = ConfigManager.videosDirectory(environment: ["XDG_CONFIG_HOME": configHome.path], home: home)
        try check(dir.path == home.appendingPathComponent("Videos").path, "Expected user-dirs.dirs entry, got \(dir.path)")

        // Without XDG_CONFIG_HOME the file is looked up in ~/.config.
        let dotConfig = home.appendingPathComponent(".config")
        try FileManager.default.createDirectory(at: dotConfig, withIntermediateDirectories: true)
        try "XDG_VIDEOS_DIR=\"/srv/videos\"\n".write(to: dotConfig.appendingPathComponent("user-dirs.dirs"), atomically: true, encoding: .utf8)
        let fallback = ConfigManager.videosDirectory(environment: [:], home: home)
        try check(fallback.path == "/srv/videos", "Expected ~/.config/user-dirs.dirs entry, got \(fallback.path)")
    }

    static func testSettingsManagerIntegrationWithConfig() throws {
        let config = ConfigManager.shared
        try check(SettingsManager.defaultMaxStorageMB == config.defaultMaxStorageMB, "SettingsManager defaultMaxStorageMB out of sync with ConfigManager")
        try check(SettingsManager.defaultMaxStorageMinutes == config.defaultMaxStorageMinutes, "SettingsManager defaultMaxStorageMinutes out of sync with ConfigManager")
        try check(SettingsManager.defaultExportsDirectory.path == config.defaultExportsDirectory.path, "SettingsManager defaultExportsDirectory out of sync with ConfigManager")
    }
}
