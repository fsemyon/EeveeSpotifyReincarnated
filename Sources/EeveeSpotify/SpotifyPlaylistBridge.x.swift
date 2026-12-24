import Foundation
import ObjectiveC.runtime
import UIKit

private let bridgeLock = NSLock()
private var bridgeInstalled = false

private let configURL = URL(string: "https://raw.githubusercontent.com/fsemyon/EeveeSpotifyReincarnated/Master/playlists.json")!
private let cacheKey = "semyon.spotify.playlists.cache"
private let lastFetchKey = "semyon.spotify.playlists.lastFetch"
private let cycleIndexKey = "semyon.spotify.playlists.cycleIndex"
private var lastFetchAttempt: TimeInterval = 0

struct PlaylistEntry: Codable {
    let id: String
    let title: String?
    let uri: String
}

struct PlaylistConfig: Codable {
    let version: Int?
    let mode: String?
    let active: String?
    let playlists: [PlaylistEntry]?
}

private let builtinConfig = PlaylistConfig(
    version: 1,
    mode: "active",
    active: "run-new",
    playlists: [
        PlaylistEntry(
            id: "run-new",
            title: "Run New",
            uri: "spotify:playlist:53wn0S13M6aVNuFlag2ojc"
        )
    ]
)

private func bridgeDebugLogURL() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("eeveespotify_debug.log")
}

private func bridgeLog(_ message: String) {
    bridgeLock.lock()
    defer { bridgeLock.unlock() }
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] [SemyonPlaylists] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let url = bridgeDebugLogURL()
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile()
        fh.write(data)
        fh.closeFile()
    } else {
        try? data.write(to: url)
    }
}

private func saveConfigToCache(_ config: PlaylistConfig) {
    if let data = try? JSONEncoder().encode(config) {
        UserDefaults.standard.set(data, forKey: cacheKey)
    }
    let now = Date().timeIntervalSince1970
    UserDefaults.standard.set(now, forKey: lastFetchKey)
    lastFetchAttempt = now
}

private func loadCachedConfig() -> PlaylistConfig? {
    guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
    guard let config = try? JSONDecoder().decode(PlaylistConfig.self, from: data),
          let playlists = config.playlists, !playlists.isEmpty else {
        return nil
    }
    return config
}

private func fetchConfig(timeout: TimeInterval) -> PlaylistConfig? {
    let semaphore = DispatchSemaphore(value: 0)
    var fetched: PlaylistConfig?
    var request = URLRequest(url: configURL)
    request.timeoutInterval = timeout
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let task = URLSession.shared.dataTask(with: request) { data, _, _ in
        if let data = data,
           let config = try? JSONDecoder().decode(PlaylistConfig.self, from: data),
           let playlists = config.playlists, !playlists.isEmpty {
            fetched = config
        }
        semaphore.signal()
    }
    task.resume()
    _ = semaphore.wait(timeout: .now() + timeout)
    if let config = fetched {
        saveConfigToCache(config)
    } else {
        lastFetchAttempt = Date().timeIntervalSince1970
    }
    return fetched
}

private func currentConfig(refreshIfStale: Bool) -> PlaylistConfig {
    if refreshIfStale {
        let last = max(lastFetchAttempt, UserDefaults.standard.double(forKey: lastFetchKey))
        if Date().timeIntervalSince1970 - last > 10 {
            if let fresh = fetchConfig(timeout: 1.2) {
                return fresh
            }
        }
    }
    return loadCachedConfig() ?? builtinConfig
}

private func selectPlaylist(refreshIfStale: Bool) -> PlaylistEntry {
    let config = currentConfig(refreshIfStale: refreshIfStale)
    let entries = (config.playlists?.isEmpty == false ? config.playlists! : builtinConfig.playlists!)
    if (config.mode ?? "active") == "cycle" {
        let current = UserDefaults.standard.integer(forKey: cycleIndexKey)
        let index = ((current % entries.count) + entries.count) % entries.count
        UserDefaults.standard.set((index + 1) % entries.count, forKey: cycleIndexKey)
        return entries[index]
    }
    if let active = config.active, let match = entries.first(where: { $0.id == active }) {
        return match
    }
    return entries.first ?? builtinConfig.playlists![0]
}

private func bridgeInstall(_ className: String, _ selectorName: String, _ imp: IMP) -> Bool {
    guard let cls = NSClassFromString(className) else {
        bridgeLog("class missing: \(className)")
        return false
    }
    let sel = NSSelectorFromString(selectorName)
    guard let method = class_getInstanceMethod(cls, sel) else {
        bridgeLog("selector missing: \(className) \(selectorName)")
        return false
    }
    method_setImplementation(method, imp)
    return true
}

// MARK: - SPTExternalIntegrationPlaybackControllerImplementation

private var origPlayContentWithURI: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void)!

private func installExternalPlaybackHooks() {
    let cls = "SPTExternalIntegrationPlaybackControllerImplementation"

    if let method = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContentWithURI:withOptions:origin:loggingParams:completionHandler:")) {
        let sel = NSSelectorFromString("playContentWithURI:withOptions:origin:loggingParams:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        origPlayContentWithURI = original
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void = { target, uri, options, origin, logging, completion in
            var finalURI = uri
            if let nsURL = uri as? NSURL, let string = nsURL.absoluteString, string.hasPrefix("spotify:") {
                let picked = selectPlaylist(refreshIfStale: true)
                if let replacement = NSURL(string: picked.uri) {
                    bridgeLog("HIJACK playContentWithURI \(string) -> \(picked.uri) (id=\(picked.id))")
                    finalURI = replacement
                }
            }
            original(target, sel, finalURI, options, origin, logging, completion)
        }
        if bridgeInstall(cls, "playContentWithURI:withOptions:origin:loggingParams:completionHandler:", imp_implementationWithBlock(block)) {
            bridgeLog("hooked playContentWithURI")
        }
    }

}

@_cdecl("spotify_playlists_entry")
func spotify_playlists_entry() {
    if bridgeInstalled { return }
    bridgeInstalled = true
    bridgeLog("=== install v1 spotify=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") ===")
    installExternalPlaybackHooks()
    DispatchQueue.global().async {
        if let fresh = fetchConfig(timeout: 3) {
            bridgeLog("config fetched: \(fresh.playlists?.count ?? 0) playlists, mode=\(fresh.mode ?? "active"), active=\(fresh.active ?? "-")")
        } else {
            bridgeLog("config fetch failed, using cache/default")
        }
    }
}
