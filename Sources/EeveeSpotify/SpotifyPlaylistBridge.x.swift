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
    var urls: [URL] = []
    let homeTmp = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("tmp").appendingPathComponent("eeveespotify_debug.log")
    urls.append(homeTmp)
    let nsTmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("eeveespotify_debug.log")
    if nsTmp.path != homeTmp.path { urls.append(nsTmp) }
    return urls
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

private var externalPlaybackController: AnyObject?
private var origPlaybackControllerInit: (@convention(c) (AnyObject, Selector) -> AnyObject?)!
private var origProvidePlaybackController: (@convention(c) (AnyObject, Selector) -> AnyObject?)!
private var externalPlaybackService: AnyObject?
private var origPlaybackServiceInit: (@convention(c) (AnyObject, Selector) -> AnyObject?)!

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
}

private func callControllerVoid(_ controller: AnyObject, _ selectorName: String, logTag: String) -> Bool {
    let sel = NSSelectorFromString(selectorName)
    guard controller.responds(to: sel) else {
        bridgeLog("\(logTag): controller lacks \(selectorName)")
        return false
    }
    guard let nsObject = controller as? NSObject else {
        bridgeLog("\(logTag): controller is not NSObject")
        return false
    }
    let imp = nsObject.method(for: sel)
    typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let fn = unsafeBitCast(imp, to: Fn.self)
    let completion: @convention(block) (AnyObject?) -> Void = { result in
        bridgeLog("\(logTag) completion result=\(String(describing: result))")
    }
    bridgeLog("\(logTag): calling \(selectorName) on \(type(of: controller))")
    fn(controller, sel, unsafeBitCast(completion, to: AnyObject.self))
    return true
}

private func currentPlayerStateIsPlaying(_ controller: AnyObject) -> Bool? {
    guard controller.responds(to: NSSelectorFromString("playerState")),
          let nsController = controller as? NSObject else { return nil }
    typealias StateFn = @convention(c) (AnyObject, Selector) -> AnyObject?
    let stateSel = NSSelectorFromString("playerState")
    let stateFn = unsafeBitCast(nsController.method(for: stateSel), to: StateFn.self)
    guard let state = stateFn(controller, stateSel) else { return nil }
    let playSel = NSSelectorFromString("isPlaying")
    guard state.responds(to: playSel), let nsState = state as? NSObject else { return nil }
    typealias BoolFn = @convention(c) (AnyObject, Selector) -> Bool
    let boolFn = unsafeBitCast(nsState.method(for: playSel), to: BoolFn.self)
    return boolFn(state, playSel)
}

private func executeControl(_ action: String, controller: AnyObject, tag: String) {
    var finalAction = action
    if action == "toggle" {
        let isPlaying = currentPlayerStateIsPlaying(controller)
        finalAction = (isPlaying == true) ? "pause" : "resume"
        bridgeLog("TOGGLE state isPlaying=\(String(describing: isPlaying)) -> \(finalAction)")
    }
    let selector = (finalAction == "pause") ? "pauseWithCompletionHandler:" : "resumeWithCompletionHandler:"
    bridgeLog("CONTROL \(finalAction) -> \(selector) on live controller")
    _ = callControllerVoid(controller, selector, logTag: "Control(\(finalAction))")
}

private func obtainPlaybackController() -> AnyObject? {
    if let controller = externalPlaybackController { return controller }
    if let service = externalPlaybackService,
       service.responds(to: NSSelectorFromString("providePlaybackController")),
       let nsService = service as? NSObject {
        let sel = NSSelectorFromString("providePlaybackController")
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        let fn = unsafeBitCast(nsService.method(for: sel), to: Fn.self)
        if let controller = fn(service, sel) {
            capturePlaybackController(controller, source: "service.providePlaybackController")
            return controller
        }
    }
    for _ in 0..<20 {
        usleep(100_000)
        if let controller = externalPlaybackController { return controller }
        if externalPlaybackController == nil, let service = externalPlaybackService,
           service.responds(to: NSSelectorFromString("providePlaybackController")),
           let nsService = service as? NSObject {
            let sel = NSSelectorFromString("providePlaybackController")
            typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
            let fn = unsafeBitCast(nsService.method(for: sel), to: Fn.self)
            if let controller = fn(service, sel) {
                capturePlaybackController(controller, source: "service.providePlaybackController")
                return controller
            }
        }
    }
    return nil
}

private func handleControlIntent(_ action: String, tag: String) {
    setPendingControl(action)
    if let controller = obtainPlaybackController() {
        executeControl(action, controller: controller, tag: tag)
        setPendingControl("noop")
    } else {
        bridgeLog("\(tag): controller not available yet, left \(action) pending for Play Radio")
    }
}

private func performSpotifyControl(_ selectorName: String, tag: String) -> Bool {
    guard let controller = externalPlaybackController else {
        bridgeLog("\(tag): no playback controller captured")
        return false
    }
    return callControllerVoid(controller, selectorName, logTag: tag)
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
                    executeControl(pending, controller: target, tag: "HookControl")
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
    bridgeLog("=== install v1 spotify=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") ===")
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
