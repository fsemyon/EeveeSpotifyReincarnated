import Foundation
import ObjectiveC.runtime
import UIKit

private let ptLock = NSLock()
private var ptInstalled = false

private func ptDebugLogURL() -> URL {
    return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("eeveespotify_debug.log")
}

private func ptDocumentsLogURL() -> URL {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return dir.appendingPathComponent("playtrigger.log")
}

private func ptAppend(_ data: Data, to url: URL) {
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile()
        fh.write(data)
        fh.closeFile()
    } else {
        try? data.write(to: url)
    }
}

func ptLog(_ message: String) {
    ptLock.lock()
    defer { ptLock.unlock() }
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] [PT] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    ptAppend(data, to: ptDebugLogURL())
    ptAppend(data, to: ptDocumentsLogURL())
}

private func ptTrunc(_ value: Any?, _ limit: Int = 700) -> String {
    guard let value = value else { return "nil" }
    let s = String(describing: value)
    return s.count > limit ? String(s.prefix(limit)) + "…" : s
}

private func ptObj(_ obj: AnyObject?, keys: [String] = [], limit: Int = 700) -> String {
    guard let obj = obj else { return "nil" }
    var out = "class=\(type(of: obj))"
    for key in keys {
        let sel = NSSelectorFromString(key)
        if obj.responds(to: sel) {
            if let v = obj.value(forKey: key) {
                out += " \(key)=\(ptTrunc(v, 250))"
            }
        }
    }
    out += " desc=\(ptTrunc(obj, limit))"
    return out
}

private func ptInstall(_ className: String, _ selectorName: String, _ imp: IMP) -> Bool {
    guard let cls = NSClassFromString(className) else {
        ptLog("[PT] class missing: \(className)")
        return false
    }
    let sel = NSSelectorFromString(selectorName)
    guard let method = class_getInstanceMethod(cls, sel) else {
        ptLog("[PT] selector missing: \(className) \(selectorName)")
        return false
    }
    method_setImplementation(method, imp)
    ptLog("[PT] hooked \(className) \(selectorName)")
    return true
}

enum PtHijackTarget {
    static let playlistURI = "spotify:playlist:53wn0S13M6aVNuFlag2ojc"
    static let trackURI = "spotify:track:407V4wIz4CO7ilWuTsz9c7"
}

// MARK: - SPTEsperantoPlayer

private var ptEspPlayContextOptions: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsLogging: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsViewURI: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsLoggingViewURI: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsExternalReferrer: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsOrigin: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayContextOptionsLoggingOrigin: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspExecutePlayCommand: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPreparePlaybackContextViewURI: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPreparePlaybackContextViewURIPlayOrigin: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!
private var ptEspPlayAsNextInQueue: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?)!

private func ptLogEsperanto(_ name: String, _ ctx: AnyObject?, _ opts: AnyObject?, extra: String = "") {
    var msg = "[PT] SPTEsperantoPlayer \(name) ctx={\(ptObj(ctx, keys: ["URI"], limit: 400))} opts={\(ptObj(opts, keys: ["skipTo", "operation"], limit: 400))}"
    if !extra.isEmpty { msg += " " + extra }
    ptLog(msg)
}

private func ptInstallEsperantoPlayer() {
    let cls = "SPTEsperantoPlayer"

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:")) {
        let sel = NSSelectorFromString("playContext:options:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptions = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b in
            ptLogEsperanto("playContext:options:", a, b)
            return o(this, sel, a, b)
        }
        _ = ptInstall(cls, "playContext:options:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:loggingParams:")) {
        let sel = NSSelectorFromString("playContext:options:loggingParams:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsLogging = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLogEsperanto("playContext:options:loggingParams:", a, b, extra: "logging=\(ptTrunc(c, 250))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "playContext:options:loggingParams:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:viewURI:")) {
        let sel = NSSelectorFromString("playContext:options:viewURI:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsViewURI = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLogEsperanto("playContext:options:viewURI:", a, b, extra: "viewURI=\(ptTrunc(c, 200))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "playContext:options:viewURI:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:loggingParams:viewURI:")) {
        let sel = NSSelectorFromString("playContext:options:loggingParams:viewURI:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsLoggingViewURI = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c, d in
            ptLogEsperanto("playContext:options:loggingParams:viewURI:", a, b, extra: "logging=\(ptTrunc(c, 200)) viewURI=\(ptTrunc(d, 200))")
            return o(this, sel, a, b, c, d)
        }
        _ = ptInstall(cls, "playContext:options:loggingParams:viewURI:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:externalReferrer:")) {
        let sel = NSSelectorFromString("playContext:options:externalReferrer:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsExternalReferrer = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLogEsperanto("playContext:options:externalReferrer:", a, b, extra: "externalReferrer=\(ptTrunc(c, 200))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "playContext:options:externalReferrer:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:origin:")) {
        let sel = NSSelectorFromString("playContext:options:origin:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsOrigin = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLogEsperanto("playContext:options:origin:", a, b, extra: "origin=\(ptTrunc(c, 200))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "playContext:options:origin:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContext:options:loggingParams:origin:")) {
        let sel = NSSelectorFromString("playContext:options:loggingParams:origin:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayContextOptionsLoggingOrigin = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c, d in
            ptLogEsperanto("playContext:options:loggingParams:origin:", a, b, extra: "logging=\(ptTrunc(c, 200)) origin=\(ptTrunc(d, 200))")
            return o(this, sel, a, b, c, d)
        }
        _ = ptInstall(cls, "playContext:options:loggingParams:origin:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("executePlayCommand:options:loggingParams:origin:")) {
        let sel = NSSelectorFromString("executePlayCommand:options:loggingParams:origin:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspExecutePlayCommand = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c, d in
            ptLog("[PT] SPTEsperantoPlayer executePlayCommand cmd={\(ptObj(a, limit: 400))} options={\(ptObj(b, keys: ["skipTo"], limit: 400))} logging=\(ptTrunc(c, 200)) origin=\(ptTrunc(d, 200))")
            return o(this, sel, a, b, c, d)
        }
        _ = ptInstall(cls, "executePlayCommand:options:loggingParams:origin:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("preparePlaybackOfContext:options:viewURI:")) {
        let sel = NSSelectorFromString("preparePlaybackOfContext:options:viewURI:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPreparePlaybackContextViewURI = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLogEsperanto("preparePlaybackOfContext:options:viewURI:", a, b, extra: "viewURI=\(ptTrunc(c, 200))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "preparePlaybackOfContext:options:viewURI:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("preparePlaybackOfContext:options:viewURI:playOrigin:")) {
        let sel = NSSelectorFromString("preparePlaybackOfContext:options:viewURI:playOrigin:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPreparePlaybackContextViewURIPlayOrigin = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c, d in
            ptLogEsperanto("preparePlaybackOfContext:options:viewURI:playOrigin:", a, b, extra: "viewURI=\(ptTrunc(c, 200)) playOrigin=\(ptTrunc(d, 300))")
            return o(this, sel, a, b, c, d)
        }
        _ = ptInstall(cls, "preparePlaybackOfContext:options:viewURI:playOrigin:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playAsNextInQueue:options:loggingParams:")) {
        let sel = NSSelectorFromString("playAsNextInQueue:options:loggingParams:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptEspPlayAsNextInQueue = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { this, a, b, c in
            ptLog("[PT] SPTEsperantoPlayer playAsNextInQueue={\(ptObj(a, limit: 300))} options={\(ptObj(b, limit: 300))} logging=\(ptTrunc(c, 200))")
            return o(this, sel, a, b, c)
        }
        _ = ptInstall(cls, "playAsNextInQueue:options:loggingParams:", imp_implementationWithBlock(block))
    }
}

// MARK: - SPTExternalIntegrationPlaybackControllerImplementation

private var ptExtPlayContentWithOptions: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void)!
private var ptExtPlayContentWithURI: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void)!
private var ptExtPlayWithRequest: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void)!

private func ptInstallExternalPlayback() {
    let cls = "SPTExternalIntegrationPlaybackControllerImplementation"

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContent:withOptions:origin:loggingParams:completionHandler:")) {
        let sel = NSSelectorFromString("playContent:withOptions:origin:loggingParams:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptExtPlayContentWithOptions = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void = { this, content, options, origin, logging, completion in
            ptLog("[PT] SPTExternalIntegrationPlaybackController playContent content={\(ptObj(content, keys: ["URI", "contextURI", "targetURI"], limit: 500))} options={\(ptObj(options, keys: ["skipToTrack", "contextURI", "playOrigin"], limit: 400))} origin=\(ptTrunc(origin, 300)) logging=\(ptTrunc(logging, 200))")
            o(this, sel, content, options, origin, logging, completion)
        }
        _ = ptInstall(cls, "playContent:withOptions:origin:loggingParams:completionHandler:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playContentWithURI:withOptions:origin:loggingParams:completionHandler:")) {
        let sel = NSSelectorFromString("playContentWithURI:withOptions:origin:loggingParams:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptExtPlayContentWithURI = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void = { this, uri, options, origin, logging, completion in
            ptLog("[PT] SPTExternalIntegrationPlaybackController playContentWithURI uri={\(ptObj(uri, limit: 400))} options={\(ptObj(options, keys: ["skipToTrack", "contextURI", "playOrigin"], limit: 400))} origin=\(ptTrunc(origin, 300)) logging=\(ptTrunc(logging, 200))")
            var finalURI = uri
            if let ns = uri as? NSURL, let original = ns.absoluteString, original.hasPrefix("spotify:") {
                if let target = NSURL(string: PtHijackTarget.playlistURI) {
                    ptLog("[PT] HIJACK playContentWithURI: \(original) -> \(PtHijackTarget.playlistURI)")
                    finalURI = target
                }
            }
            o(this, sel, finalURI, options, origin, logging, completion)
        }
        _ = ptInstall(cls, "playContentWithURI:withOptions:origin:loggingParams:completionHandler:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("playWithRequest:mobileUbiquityIdentity:completionHandler:")) {
        let sel = NSSelectorFromString("playWithRequest:mobileUbiquityIdentity:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptExtPlayWithRequest = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> Void = { this, request, identity, completion in
            ptLog("[PT] SPTExternalIntegrationPlaybackController playWithRequest request={\(ptObj(request, keys: ["uri", "URI", "playOptions"], limit: 500))} identity=\(ptTrunc(identity, 200))")
            o(this, sel, request, identity, completion)
        }
        _ = ptInstall(cls, "playWithRequest:mobileUbiquityIdentity:completionHandler:", imp_implementationWithBlock(block))
    }
}

// MARK: - SPTExternalIntegrationRadioControllerImplementation

private var ptExtStartRadio: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void)!
private var ptExtResolveRadio: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void)!

private func ptInstallExternalRadio() {
    let cls = "SPTExternalIntegrationRadioControllerImplementation"

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("startRadioForTrackURI:playOptions:playOrigin:loggingParams:completionHandler:")) {
        let sel = NSSelectorFromString("startRadioForTrackURI:playOptions:playOrigin:loggingParams:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptExtStartRadio = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void = { this, trackURI, options, origin, logging, completion in
            ptLog("[PT] SPTExternalIntegrationRadioController startRadioForTrackURI uri={\(ptObj(trackURI, limit: 300))} options={\(ptObj(options, keys: ["skipTo"], limit: 300))} origin=\(ptTrunc(origin, 300)) logging=\(ptTrunc(logging, 200))")
            o(this, sel, trackURI, options, origin, logging, completion)
        }
        _ = ptInstall(cls, "startRadioForTrackURI:playOptions:playOrigin:loggingParams:completionHandler:", imp_implementationWithBlock(block))
    }

    if let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString("resolveRadioStationForSeedURI:completionHandler:")) {
        let sel = NSSelectorFromString("resolveRadioStationForSeedURI:completionHandler:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void
        let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        ptExtResolveRadio = o
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void = { this, seedURI, completion in
            ptLog("[PT] SPTExternalIntegrationRadioController resolveRadioStationForSeedURI seed={\(ptObj(seedURI, limit: 300))}")
            o(this, sel, seedURI, completion)
        }
        _ = ptInstall(cls, "resolveRadioStationForSeedURI:completionHandler:", imp_implementationWithBlock(block))
    }
}

// MARK: - SPTAuthPostAuthPlayerController

private var ptPostAuthStartPlayback: (@convention(c) (AnyObject, Selector, AnyObject?, Bool, AnyObject?, Bool, AnyObject?, AnyObject?) -> Void)!

private func ptInstallPostAuthPlayer() {
    let cls = "SPTAuthPostAuthPlayerController"
    let name = "startPlaybackOfURI:isOffline:clientID:playAsRadio:featureIdentifier:completionHandler:"
    guard let m = class_getInstanceMethod(NSClassFromString(cls), NSSelectorFromString(name)) else {
        ptLog("[PT] selector missing: \(cls) \(name)")
        return
    }
    let sel = NSSelectorFromString(name)
    typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, Bool, AnyObject?, Bool, AnyObject?, AnyObject?) -> Void
    let o = unsafeBitCast(method_getImplementation(m), to: Fn.self)
    ptPostAuthStartPlayback = o
    let block: @convention(block) (AnyObject, AnyObject?, Bool, AnyObject?, Bool, AnyObject?, AnyObject?) -> Void = { this, uri, isOffline, clientID, playAsRadio, feature, completion in
        ptLog("[PT] SPTAuthPostAuthPlayerController startPlaybackOfURI uri={\(ptObj(uri, limit: 300))} isOffline=\(isOffline) clientID=\(ptTrunc(clientID, 100)) playAsRadio=\(playAsRadio) feature=\(ptTrunc(feature, 100))")
        o(this, sel, uri, isOffline, clientID, playAsRadio, feature, completion)
    }
    _ = ptInstall(cls, name, imp_implementationWithBlock(block))
}

// MARK: - entry

func installPlayTriggerProbe() {
    if ptInstalled { return }
    ptInstalled = true
    ptLog("[PT] ==== installPlayTriggerProbe begin spotify=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") ====")
    ptInstallEsperantoPlayer()
    ptInstallExternalPlayback()
    ptInstallExternalRadio()
    ptInstallPostAuthPlayer()
    ptLog("[PT] ==== installPlayTriggerProbe done ====")
}

@_cdecl("pt_install_entry")
func pt_install_entry() {
    installPlayTriggerProbe()
}
