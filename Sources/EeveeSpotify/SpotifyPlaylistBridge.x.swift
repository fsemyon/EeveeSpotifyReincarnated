import Foundation
import ObjectiveC.runtime
import UIKit
import AppIntents
import Darwin

private let bridgeLock = NSLock()
private var bridgeInstalled = false

private let configURL = URL(string: "https://raw.githubusercontent.com/fsemyon/EeveeSpotifyReincarnated/Master/playlists.json")!
private let cacheKey = "semyon.spotify.playlists.cache"
private let lastFetchKey = "semyon.spotify.playlists.lastFetch"
private let cycleIndexKey = "semyon.spotify.playlists.cycleIndex"
private var lastFetchAttempt: TimeInterval = 0

private let pendingControlKey = "semyon.spotify.pendingControl"
private let pendingControlTimeKey = "semyon.spotify.pendingControlTime"

private func setPendingControl(_ action: String) {
    UserDefaults.standard.set(action, forKey: pendingControlKey)
    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: pendingControlTimeKey)
    UserDefaults.standard.synchronize()
    bridgeLog("pending control set: \(action)")
}

private func consumePendingControl() -> String? {
    let action = UserDefaults.standard.string(forKey: pendingControlKey)
    let stamp = UserDefaults.standard.double(forKey: pendingControlTimeKey)
    UserDefaults.standard.removeObject(forKey: pendingControlKey)
    UserDefaults.standard.removeObject(forKey: pendingControlTimeKey)
    UserDefaults.standard.synchronize()
    guard let action = action else { return nil }
    let maxAge: TimeInterval = (action == "noop") ? 3.0 : 10.0
    guard Date().timeIntervalSince1970 - stamp < maxAge else { return nil }
    return action
}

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

private func bridgeDebugLogURLs() -> [URL] {
    let homeTmp = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("tmp").appendingPathComponent("eeveespotify_debug.log")
    return [homeTmp]
}

private func bridgeLog(_ message: String) {
    bridgeLock.lock()
    defer { bridgeLock.unlock() }
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] [SemyonPlaylists] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    for url in bridgeDebugLogURLs() {
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(data)
            fh.closeFile()
        } else {
            try? data.write(to: url)
        }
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

/// Что включить, спросить у Dashboard на этом же iPhone (127.0.0.1). Он отвечает только 20 с после нажатия на часах
/// или в приложении; в остальное время соединение сразу отклоняется, и мост работает как раньше.
/// Обычный сокет, а не URLSession: на http без шифрования действует запрет ATS.
private func fetchDashboardConfig() -> PlaylistConfig? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var tv = timeval(tv_sec: 0, tv_usec: 700_000)
    let tvSize = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, tvSize)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, tvSize)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(47810).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count < 65_536 {
        let n = recv(fd, &buffer, buffer.count, 0)
        if n <= 0 { break }
        data.append(contentsOf: buffer[0..<n])
    }
    guard let config = try? JSONDecoder().decode(PlaylistConfig.self, from: data),
          config.playlists?.isEmpty == false else {
        bridgeLog("dashboard: bad answer, \(data.count) bytes")
        return nil
    }
    return config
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
    if let dash = fetchDashboardConfig(),
       let entry = dash.playlists?.first(where: { $0.id == dash.active }) ?? dash.playlists?.first {
        bridgeLog("dashboard: \(entry.title ?? entry.id)")
        return entry
    }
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

private var externalPlaybackController: AnyObject?
private var origPlaybackControllerInit: (@convention(c) (AnyObject, Selector) -> AnyObject?)!
private var origProvidePlaybackController: (@convention(c) (AnyObject, Selector) -> AnyObject?)!
private var externalPlaybackService: AnyObject?
private var origPlaybackServiceInit: (@convention(c) (AnyObject, Selector) -> AnyObject?)!
private var externalPlayer: AnyObject?
private var origProvideStateObservable: (@convention(c) (AnyObject, Selector) -> AnyObject?)!

private func capturePlaybackController(_ object: AnyObject?, source: String) {
    guard let object = object else { return }
    if externalPlaybackController == nil {
        externalPlaybackController = object
        bridgeLog("captured playback controller via \(source) class=\(type(of: object))")
    }
}

private func installControllerCaptureHooks() {
    let controllerClass = "SPTExternalIntegrationPlaybackControllerImplementation"
    if let cls = NSClassFromString(controllerClass), let method = class_getInstanceMethod(cls, NSSelectorFromString("init")) {
        let sel = NSSelectorFromString("init")
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        origPlaybackControllerInit = original
        let block: @convention(block) (AnyObject) -> AnyObject? = { this in
            let result = original(this, sel)
            capturePlaybackController(result, source: "init")
            return result
        }
        if bridgeInstall(controllerClass, "init", imp_implementationWithBlock(block)) {
            bridgeLog("hooked controller init")
        }
    }
    let serviceClass = "_TtC32ExternalIntegration_PlaybackImpl51SPTExternalIntegrationPlaybackServiceImplementation"
    if let cls = NSClassFromString(serviceClass), let method = class_getInstanceMethod(cls, NSSelectorFromString("init")) {
        let sel = NSSelectorFromString("init")
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        origPlaybackServiceInit = original
        let block: @convention(block) (AnyObject) -> AnyObject? = { this in
            let result = original(this, sel)
            if let result = result, externalPlaybackService == nil {
                externalPlaybackService = result
                bridgeLog("captured playback service via init class=\(type(of: result))")
            }
            return result
        }
        if bridgeInstall(serviceClass, "init", imp_implementationWithBlock(block)) {
            bridgeLog("hooked playback service init")
        }
    }
    if let method = class_getInstanceMethod(NSClassFromString(serviceClass), NSSelectorFromString("providePlaybackController")) {
        let sel = NSSelectorFromString("providePlaybackController")
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        origProvidePlaybackController = original
        let block: @convention(block) (AnyObject) -> AnyObject? = { this in
            let result = original(this, sel)
            capturePlaybackController(result, source: "providePlaybackController")
            return result
        }
        if bridgeInstall(serviceClass, "providePlaybackController", imp_implementationWithBlock(block)) {
            bridgeLog("hooked providePlaybackController")
        }
    }
    let playerServiceClass = "_TtC17Player_CommonImpl30SPTPlayerServiceImplementation"
    if let method = class_getInstanceMethod(NSClassFromString(playerServiceClass), NSSelectorFromString("provideStateObservable")) {
        let sel = NSSelectorFromString("provideStateObservable")
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        origProvideStateObservable = original
        let block: @convention(block) (AnyObject) -> AnyObject? = { this in
            let result = original(this, sel)
            if let result = result, externalPlayer == nil {
                externalPlayer = result
                bridgeLog("captured player via provideStateObservable class=\(type(of: result))")
            }
            return result
        }
        if bridgeInstall(playerServiceClass, "provideStateObservable", imp_implementationWithBlock(block)) {
            bridgeLog("hooked provideStateObservable")
        }
    }

}

private func readBoolSelector(_ object: AnyObject, _ selectorName: String) -> Bool? {
    let sel = NSSelectorFromString(selectorName)
    guard object.responds(to: sel), let ns = object as? NSObject else { return nil }
    typealias BoolFn = @convention(c) (AnyObject, Selector) -> Bool
    let fn = unsafeBitCast(ns.method(for: sel), to: BoolFn.self)
    return fn(object, sel)
}

private func readStateFlags(_ object: AnyObject, stateSelector: String) -> (isPlaying: Bool?, isPaused: Bool?) {
    let sel = NSSelectorFromString(stateSelector)
    guard object.responds(to: sel), let ns = object as? NSObject else { return (nil, nil) }
    typealias StateFn = @convention(c) (AnyObject, Selector) -> AnyObject?
    let fn = unsafeBitCast(ns.method(for: sel), to: StateFn.self)
    guard let state = fn(object, sel) else { return (nil, nil) }
    return (readBoolSelector(state, "isPlaying"), readBoolSelector(state, "isPaused"))
}

private func resolveToggleAction(_ action: String, object: AnyObject, stateSelector: String) -> String {
    if action != "toggle" { return action }
    let flags = readStateFlags(object, stateSelector: stateSelector)
    var finalAction = "resume"
    if flags.isPaused == true {
        finalAction = "resume"
    } else if flags.isPlaying == true {
        finalAction = "pause"
    } else {
        finalAction = "resume"
    }
    bridgeLog("TOGGLE state isPlaying=\(String(describing: flags.isPlaying)) isPaused=\(String(describing: flags.isPaused)) -> \(finalAction)")
    return finalAction
}

private func callControllerControl(_ controller: AnyObject, _ action: String, tag: String, retryDepth: Int = 0) {
    let selectorName = (action == "pause") ? "pauseWithCompletionHandler:" : "resumeWithCompletionHandler:"
    let sel = NSSelectorFromString(selectorName)
    guard controller.responds(to: sel), let nsController = controller as? NSObject else {
        bridgeLog("\(tag): controller lacks \(selectorName)")
        return
    }
    typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let fn = unsafeBitCast(nsController.method(for: sel), to: Fn.self)
    let completion: @convention(block) (AnyObject?) -> Void = { result in
        let desc = String(describing: result)
        bridgeLog("\(tag) \(action) completion result=\(desc)")
        if retryDepth < 1 {
            if action == "pause" && desc.contains("already_paused") {
                bridgeLog("\(tag) retry: already_paused -> resume")
                callControllerControl(controller, "resume", tag: tag, retryDepth: retryDepth + 1)
            } else if action == "resume" && (desc.contains("already_playing") || desc.contains("already playing")) {
                bridgeLog("\(tag) retry: already_playing -> pause")
                callControllerControl(controller, "pause", tag: tag, retryDepth: retryDepth + 1)
            }
        }
    }
    bridgeLog("\(tag): calling \(selectorName) on \(type(of: controller))")
    fn(controller, sel, unsafeBitCast(completion, to: AnyObject.self))
}

private func executeControllerControl(_ action: String, controller: AnyObject, tag: String) {
    let finalAction = resolveToggleAction(action, object: controller, stateSelector: "playerState")
    bridgeLog("CONTROL \(finalAction) on live controller")
    callControllerControl(controller, finalAction, tag: tag)
}

private func executePlayerControl(_ action: String, player: AnyObject, tag: String) {
    let finalAction = resolveToggleAction(action, object: player, stateSelector: "state")
    let selectorName = (finalAction == "pause") ? "pause:" : "resume:"
    let sel = NSSelectorFromString(selectorName)
    guard player.responds(to: sel), let nsPlayer = player as? NSObject else {
        bridgeLog("\(tag): player lacks \(selectorName)")
        return
    }
    typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> AnyObject?
    let fn = unsafeBitCast(nsPlayer.method(for: sel), to: Fn.self)
    bridgeLog("\(tag): calling SPTEsperantoPlayer \(selectorName) (action=\(finalAction))")
    _ = fn(player, sel, nil)
}

private func provideControllerFromService() -> AnyObject? {
    if let controller = externalPlaybackController { return controller }
    guard let service = externalPlaybackService,
          service.responds(to: NSSelectorFromString("providePlaybackController")),
          let nsService = service as? NSObject else { return nil }
    let sel = NSSelectorFromString("providePlaybackController")
    typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
    let fn = unsafeBitCast(nsService.method(for: sel), to: Fn.self)
    if let controller = fn(service, sel) {
        capturePlaybackController(controller, source: "service.providePlaybackController")
        return controller
    }
    return nil
}

private func handleControlIntent(_ action: String, tag: String) {
    setPendingControl(action)
    if let controller = provideControllerFromService() {
        executeControllerControl(action, controller: controller, tag: tag)
        setPendingControl("noop")
        return
    }
    if let player = externalPlayer {
        executePlayerControl(action, player: player, tag: tag)
        setPendingControl("noop")
        return
    }
    for _ in 0..<20 {
        if let controller = provideControllerFromService() {
            executeControllerControl(action, controller: controller, tag: tag)
            setPendingControl("noop")
            return
        }
        if let player = externalPlayer {
            executePlayerControl(action, player: player, tag: tag)
            setPendingControl("noop")
            return
        }
        usleep(100_000)
    }
    bridgeLog("\(tag): controller/player not available yet, left \(action) pending for Play Radio")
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
            capturePlaybackController(target, source: "playContentWithURI")
            if let pending = consumePendingControl() {
                if pending == "noop" {
                    bridgeLog("CONTROL noop (already handled directly)")
                } else {
                    executeControllerControl(pending, controller: target, tag: "HookControl")
                }
                if let completion = completion {
                    let block = unsafeBitCast(completion, to: (@convention(block) (AnyObject?) -> Void).self)
                    block(nil)
                }
                return
            }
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
    bridgeLog("=== install v5 spotify=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") ===")
    installExternalPlaybackHooks()
    installControllerCaptureHooks()
    DispatchQueue.global().async {
        if let fresh = fetchConfig(timeout: 3) {
            bridgeLog("config fetched: \(fresh.playlists?.count ?? 0) playlists, mode=\(fresh.mode ?? "active"), active=\(fresh.active ?? "-")")
        } else {
            bridgeLog("config fetch failed, using cache/default")
        }
    }
}

@available(iOS 17.0, *)
struct ToggleSpotifyIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Пауза / Продолжить Spotify"
    static var description = IntentDescription("Переключает воспроизведение Spotify (пауза или продолжить)")

    func perform() async throws -> some IntentResult {
        handleControlIntent("toggle", tag: "ToggleSpotifyIntent")
        return .result()
    }
}

@available(iOS 17.0, *)
struct ResumeSpotifyIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Продолжить Spotify"
    static var description = IntentDescription("Продолжает последнее воспроизведение Spotify")

    func perform() async throws -> some IntentResult {
        handleControlIntent("resume", tag: "ResumeSpotifyIntent")
        return .result()
    }
}

@available(iOS 17.0, *)
struct PauseSpotifyIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Пауза Spotify"
    static var description = IntentDescription("Ставит воспроизведение Spotify на паузу")

    func perform() async throws -> some IntentResult {
        handleControlIntent("pause", tag: "PauseSpotifyIntent")
        return .result()
    }
}
