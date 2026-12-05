//
//  IsThereNetApp.swift
//  IsThereNet
//
//  Created by Alin Panaitiu on 03.01.2024.
//

import AppKit
import Cocoa
import ColorCode
import Combine
import Foundation
import Intents
import Network
import os
import ServiceManagement
import Sparkle
import SwiftUI

private func mainAsyncAfter(_ duration: TimeInterval, _ action: @escaping () -> Void) -> DispatchWorkItem {
    let workItem = DispatchWorkItem { action() }
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)

    return workItem
}

@discardableResult
@inline(__always) func mainThread<T>(_ action: () -> T) -> T {
    guard !Thread.isMainThread else {
        return action()
    }
    return DispatchQueue.main.sync { action() }
}

func mainActor(_ action: @escaping @MainActor () -> Void) {
    Task { await MainActor.run { action() }}
}

@MainActor
private func drawColoredTopLine(_ color: NSColor, hideAfter: TimeInterval = 5, sound: NSSound? = nil) {
    let windows = if CONFIG.screen == "all" {
        Window.all
    } else if CONFIG.screen == "main" {
        Window.all.filter(\.screen.isMain)
    } else if let screen = CONFIG.screen?.lowercased() {
        Window.all.filter { $0.screen.localizedName.lowercased().contains(screen) }
    } else {
        Window.all
    }

    for window in windows {
        window.draw(color, hideAfter: hideAfter, sound: sound)
    }
}

@available(macOS 12.0, *)
var focused: Bool {
    guard INFocusStatusCenter.default.authorizationStatus == .authorized else {
        INFocusStatusCenter.default.requestAuthorization { status in
            log("Focus Status: \(status)")
        }
        return false
    }

    return INFocusStatusCenter.default.focusStatus.isFocused ?? false
}

func shellProc(_ launchPath: String = "/bin/zsh", args: [String], env: [String: String]? = nil) -> Process? {
    let task = Process()

    task.launchPath = launchPath
    task.arguments = args
    task.environment = env ?? ProcessInfo.processInfo.environment

    // The command's output goes to the system log, one entry per line
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe
    pipe.fileHandleForReading.readabilityHandler = { fh in
        let data = fh.availableData
        guard !data.isEmpty else {
            fh.readabilityHandler = nil
            return
        }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            shellLog.notice("\(String(line), privacy: .public)")
        }
    }

    do {
        try task.run()
    } catch {
        log("Error running \(launchPath) \(args): \(error)", to: shellLog)
        return nil
    }

    return task
}

private enum PingStatus: Equatable, CustomStringConvertible {
    case reachable(Double)
    case timedOut
    case slow(Double)

    var description: String {
        switch self {
        case .reachable: "CONNECTED"
        case .timedOut: "DISCONNECTED"
        case .slow: "SLOW"
        }
    }

    var time: Double {
        switch self {
        case let .reachable(time): time
        case .timedOut: 0
        case let .slow(time): time
        }
    }

    var color: NSColor {
        switch self {
        case .reachable: CONFIG.colors?.connectedColor ?? .systemGreen
        case .timedOut: CONFIG.colors?.disconnectedColor ?? .systemRed
        case .slow: CONFIG.colors?.slowColor ?? .systemYellow
        }
    }

    var sound: NSSound? {
        switch self {
        case .reachable: CONFIG.sounds?.connectedSound
        case .timedOut: CONFIG.sounds?.disconnectedSound
        case .slow: CONFIG.sounds?.slowSound
        }
    }

    var hideAfter: TimeInterval {
        switch self {
        case .reachable: CONFIG.fadeSeconds?.connected ?? 5
        case .timedOut: CONFIG.fadeSeconds?.disconnected ?? 0
        case .slow: CONFIG.fadeSeconds?.slow ?? 10
        }
    }

    var message: String {
        switch self {
        case let .reachable(time): "OK (\(String(format: "%.1f", time)) ms)"
        case .timedOut: "TIMEOUT"
        case let .slow(time): "SLOW (\(String(format: "%.1f", time)) ms)"
        }
    }

    static func == (lhs: PingStatus, rhs: PingStatus) -> Bool {
        switch (lhs, rhs) {
        case (.reachable, .reachable): true
        case (.timedOut, .timedOut): true
        case (.slow, .slow): true
        default: false
        }
    }

}

private var menubarIcon: NSStatusItem?
private var lastColor: NSColor?
private var lastHideAfter: TimeInterval?
private var lastStatus: NWPath.Status?
private var lastInterfaces: Set<String> = []
private var lastPingStatus: PingStatus? {
    didSet {
        guard let lastPingStatus, lastPingStatus != oldValue else { return }

        mainActor {
            drawColoredTopLine(lastPingStatus.color, hideAfter: lastPingStatus.hideAfter, sound: lastPingStatus.sound)
        }
        log("Internet connection: \(lastPingStatus.message)")

        if let command = CONFIG.shellCommandOnStatusChange, !command.isEmpty {
            let cmd = "STATUS=\(lastPingStatus); \nPING_TIME=\(lastPingStatus.time.intround); \n\(command)"
            guard shellProc(args: ["-c", cmd]) != nil else {
                log("Failed to run shell command: \n\(cmd)", to: shellLog)
                return
            }
            log("Running shell command: \n\t\(cmd.replacingOccurrences(of: "\n", with: "\n\t"))", to: shellLog)
        }
    }
}

private var monitor: NWPathMonitor?
@MainActor private var process: Process? {
    didSet {
        oldValue?.terminate()
    }
}
/// Bumped whenever the connection check stops or starts again, so results of an older check are dropped
private var pingGeneration = 0
/// Set once fping gets a reply on the current network. Until then, a ping that times out is checked again over TCP,
/// for networks that block ICMP
private var icmpRepliedOnThisNetwork = false
private var usingTCPFallback = false
private var httpSession: URLSession?
private var httpCheckTask: DispatchWorkItem? {
    didSet { oldValue?.cancel() }
}
@MainActor private var observers: [AnyCancellable] = []
private let dateFormatter: DateFormatter = {
    let d = DateFormatter()
    d.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
    return d
}()

private let LOG_SUBSYSTEM = Bundle.main.bundleIdentifier ?? "com.lowtechguys.IsThereNet"
private let connectionLog = Logger(subsystem: LOG_SUBSYSTEM, category: "Connection")
private let configLog = Logger(subsystem: LOG_SUBSYSTEM, category: "Config")
private let shellLog = Logger(subsystem: LOG_SUBSYSTEM, category: "ShellCommand")

private func log(_ message: String, to logger: Logger = connectionLog) {
    print("\(dateFormatter.string(from: Date())) \(message)")
    logger.notice("\(message, privacy: .public)")
}

@MainActor func start() {
    NotificationCenter.default.publisher(for: NSApplication.didFinishLaunchingNotification)
        .sink { _ in
            menubarIcon = NSStatusBar.system.statusItem(withLength: 1)
            menubarIcon!.isVisible = false
        }
        .store(in: &observers)
    NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
        .sink { _ in
            process?.terminate()
            if let stream = CONFIG_FS_WATCHER {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                CONFIG_FS_WATCHER = nil
            }
        }
        .store(in: &observers)
//    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
//        .throttle(for: 0.5, scheduler: DispatchQueue.main, latest: true)
//        .sink { _ in
//            guard let color = lastColor, let hideAfter = lastHideAfter else {
//                return
//            }
//            drawColoredTopLine(color, hideAfter: hideAfter)
//        }
//        .store(in: &observers)

    CGDisplayRegisterReconfigurationCallback({ displayID, flags, _ in
        guard flags.isSubset(of: [.desktopShapeChangedFlag, .movedFlag, .setMainFlag, .setModeFlag, .removeFlag, .disabledFlag, .addFlag, .enabledFlag]) else {
            return
        }

        mainActor {
            Window.initAll()
            guard let color = lastColor, let hideAfter = lastHideAfter else {
                return
            }
            drawColoredTopLine(color, hideAfter: hideAfter)
        }
    }, nil)

    monitor = NWPathMonitor()
    monitor!.pathUpdateHandler = { path in
        // A VPN coming up or going down, or switching Wi-Fi/Ethernet, keeps the status `.satisfied`
        // but changes the interfaces, and the running fping can be left without replies on the old route
        let interfaces = Set(path.availableInterfaces.map(\.name))
        guard path.status != lastStatus || (path.status == .satisfied && interfaces != lastInterfaces) else {
            return
        }
        // Same status, only the interfaces changed: restart fping quietly, without re-announcing the status
        let keepStatus = path.status == lastStatus
        lastStatus = path.status
        lastInterfaces = interfaces

        switch path.status {
        case .satisfied, .requiresConnection:
            log(keepStatus ? "Network interfaces changed to \(interfaces.sorted().joined(separator: ", ")), checking again" : "Internet connection: CHECKING")
            // A new network: whether it blocks ICMP is not known yet
            icmpRepliedOnThisNetwork = false
            usingTCPFallback = false
            startPingMonitor(keepStatus: keepStatus)
        case .unsatisfied:
            log("Internet connection: OFF")

            // Same queue as startPingMonitor, so a quick OFF -> ON can't kill the fping that ON started
            DispatchQueue.main.async {
                stopPingMonitor()
                lastPingStatus = nil
                drawColoredTopLine(PingStatus.timedOut.color, hideAfter: PingStatus.timedOut.hideAfter, sound: PingStatus.timedOut.sound)
            }
        @unknown default:
            log("Internet connection: \(path.status)")
        }
    }
    // A serial queue, so path updates are handled one at a time and in order: the OFF and ON blocks that they
    // send to the main queue then run in the order the updates came in
    monitor!.start(queue: .main)

    #if !DEBUG
        setupLaunchAtLogin()
    #endif
}

func setupLaunchAtLogin() {
    if #available(macOS 13, *) {
        if CONFIG.launchAtLogin ?? true, SMAppService.mainApp.status == .notRegistered || SMAppService.mainApp.status == .notFound {
            try? SMAppService.mainApp.register()
        } else if !(CONFIG.launchAtLogin ?? true), SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        }
    }
}

func startPingMonitor(keepStatus: Bool = false) {
    DispatchQueue.main.async {
        stopPingMonitor()
        if !keepStatus {
            lastPingStatus = nil
        }
        consecutiveTimeouts = 0

        if CONFIG.pingMethod == "http" {
            startHTTPChecks()
        } else {
            startFping()
        }
    }
}

@MainActor private func stopPingMonitor() {
    pingGeneration += 1
    pingRestartTask = nil
    process = nil
    httpCheckTask = nil
    httpSession?.invalidateAndCancel()
    httpSession = nil
}

@MainActor private var pingMonitorRunning: Bool {
    process != nil || httpSession != nil
}

@MainActor private func startFping() {
    let proc = Process()
    process = proc
    proc.launchPath = FPING
    proc.arguments = ["--loop", "--size", "12", "--timeout", "\(CONFIG.pingTimeoutSeconds.ms)", "--interval", "\(CONFIG.pingIntervalSeconds.ms)", CONFIG.pingIP]
    proc.qualityOfService = .userInteractive

    let pipe = Pipe()
    proc.standardOutput = pipe
    pipe.fileHandleForReading.readabilityHandler = { fh in
        let data = fh.availableData
        guard !data.isEmpty else {
            fh.readabilityHandler = nil
            DispatchQueue.main.async {
                // An fping we replaced or stopped on purpose ends here too: leave its successor alone
                guard process === proc else { return }
                process = nil
                pingRestartTask = mainAsyncAfter(5) { startPingMonitor() }
            }
            return
        }

        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        DispatchQueue.main.async {
            // Lines that an fping we already replaced printed before it ended
            guard process === proc else { return }
            for line in lines {
                handleFpingLine(line)
            }
        }
    }

    proc.launch()
}

/**
 * fping output:
 * REACHABLE: `1.1.1.1 : [0], 20 bytes, 7.66 ms (7.66 avg, 0% loss)`
 * TIMEOUT: `1.1.1.1 : [0], timed out (NaN avg, 100% loss)`
 * SLOW: `1.1.1.1 : [0], 20 bytes, 127.66 ms (127.66 avg, 0% loss)`
 */
private func handleFpingLine(_ line: String) {
    #if DEBUG
        print(line)
    #endif

    if line.contains("timed out") {
        // fping can stop getting replies for good (e.g. a VPN or firewall drops its ICMP session)
        // while a fresh one gets them right away, so restart it instead of staying red forever.
        // While TCP decides the status, fping still restarts now and then: a stuck fping on a network
        // where ICMP works would otherwise keep the app on TCP until the network changes.
        consecutiveTimeouts += 1
        let maxTimeouts = max(3, Int((STALE_PING_RESTART_SECONDS / max(CONFIG.pingIntervalSeconds, 0.1)).rounded()))
        let restartAfter = usingTCPFallback ? maxTimeouts * 5 : maxTimeouts
        if consecutiveTimeouts >= restartAfter {
            consecutiveTimeouts = 0
            log("No reply to the last \(restartAfter) pings, restarting fping")
            startPingMonitor(keepStatus: true)
        }

        if icmpRepliedOnThisNetwork {
            handlePingResult(nil)
        } else {
            // No ICMP reply since this network connected: the network might block ICMP while TCP gets through.
            // On a network where ICMP worked, a timeout always counts, so TCP never hides a real drop.
            checkTCPFallback()
        }
    } else if let match = MS_REGEX_PATTERN.firstMatch(in: line, options: [], range: NSRange(location: 0, length: line.utf16.count)),
              let ms = Double((line as NSString).substring(with: match.range(at: 1)))
    {
        consecutiveTimeouts = 0
        if !icmpRepliedOnThisNetwork {
            icmpRepliedOnThisNetwork = true
            if usingTCPFallback {
                usingTCPFallback = false
                log("fping got a reply, checking with ICMP again")
            }
        }
        handlePingResult(ms)
    }
}

/// One result from fping, the TCP fallback or the HTTP check: the time in milliseconds, or nil when nothing answered
private func handlePingResult(_ ms: Double?) {
    guard let ms else {
        fastCounter = MAX_COUNTS
        slowCounter = MAX_COUNTS

        if timeoutCounter == 0 {
            timeoutCounter = MAX_COUNTS
            lastPingStatus = .timedOut
        } else {
            timeoutCounter -= 1
        }
        return
    }

    // A threshold of 0 turns the slow state off
    let slowThreshold = CONFIG.pingSlowThresholdMilliseconds > 0 ? CONFIG.pingSlowThresholdMilliseconds : .infinity
    guard let status = lastPingStatus, status != .timedOut else {
        slowCounter = MAX_COUNTS
        fastCounter = MAX_COUNTS
        timeoutCounter = MAX_COUNTS
        lastPingStatus = ms > slowThreshold ? .slow(ms) : .reachable(ms)
        return
    }

    if ms > slowThreshold {
        fastCounter = MAX_COUNTS
        timeoutCounter = MAX_COUNTS

        if slowCounter == 0 {
            slowCounter = MAX_COUNTS
            lastPingStatus = .slow(ms)
        } else {
            slowCounter -= 1
        }

    } else if lastPingStatus == .slow(ms) {
        // Hysteresis: back to connected only once pings are well under the threshold
        guard ms < slowThreshold / 2 else { return }
        slowCounter = MAX_COUNTS
        timeoutCounter = MAX_COUNTS

        if fastCounter == 0 {
            fastCounter = MAX_COUNTS
            lastPingStatus = .reachable(ms)
        } else {
            fastCounter -= 1
        }

    } else {
        slowCounter = MAX_COUNTS
        fastCounter = MAX_COUNTS
        timeoutCounter = MAX_COUNTS
        lastPingStatus = .reachable(ms)
    }
}

// MARK: TCP fallback

/// A TCP connection to pingIP, timed from start until the connection is ready
private final class TCPCheck {
    init(host: String, port: NWEndpoint.Port, timeout: TimeInterval, generation: Int) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.generation = generation
        self.timeout = timeout
    }

    let connection: NWConnection
    let generation: Int
    let timeout: TimeInterval
    let start = DispatchTime.now()
    var finished = false

    func run() {
        connection.stateUpdateHandler = { [self] state in
            let now = DispatchTime.now()
            switch state {
            case .ready:
                DispatchQueue.main.async { self.finish(connected: true, at: now) }
            case .failed, .waiting:
                // Waiting means no route or a refused connection, which counts as no answer
                DispatchQueue.main.async { self.finish(connected: false, at: now) }
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .userInteractive))
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { self.finish(connected: false, at: .now()) }
    }

    func finish(connected: Bool, at time: DispatchTime) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()

        // A reply from fping while this ran means ICMP works here after all
        guard generation == pingGeneration, !icmpRepliedOnThisNetwork else { return }
        guard connected else {
            handlePingResult(nil)
            return
        }

        if !usingTCPFallback {
            usingTCPFallback = true
            log("fping gets no replies on this network, checking TCP port \(TCP_FALLBACK_PORT) of \(CONFIG.pingIP) instead")
        }
        handlePingResult(Double(time.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }
}

private func checkTCPFallback() {
    TCPCheck(host: CONFIG.pingIP, port: TCP_FALLBACK_PORT, timeout: CONFIG.pingTimeoutSeconds, generation: pingGeneration).run()
}

// MARK: HTTP check

private var httpCheckURL: URL? {
    guard var url = CONFIG.pingURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
        return nil
    }
    if !url.contains("://") {
        url = "https://\(url)"
    }
    return URL(string: url)
}

@MainActor private func startHTTPChecks() {
    guard let url = httpCheckURL else {
        log("pingMethod is http but pingURL is missing or invalid, pinging \(CONFIG.pingIP) with ICMP instead")
        startFping()
        return
    }

    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.timeoutIntervalForRequest = CONFIG.pingTimeoutSeconds
    httpSession = URLSession(configuration: configuration, delegate: HTTPCheckDelegate(generation: pingGeneration), delegateQueue: nil)
    sendHTTPCheck(url)
}

private func sendHTTPCheck(_ url: URL) {
    guard let httpSession else { return }
    httpCheckTask = mainAsyncAfter(max(CONFIG.pingIntervalSeconds, 0.5)) { sendHTTPCheck(url) }

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: CONFIG.pingTimeoutSeconds)
    request.httpMethod = "HEAD"
    httpSession.dataTask(with: request).resume()
}

private final class HTTPCheckDelegate: NSObject, URLSessionTaskDelegate {
    init(generation: Int) {
        self.generation = generation
    }

    let generation: Int

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Any answer from the server counts, so a redirect is the result and doesn't get followed
        completionHandler(nil)
    }

    /// Called for every request, also for timeouts and errors, before the request completes
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        var ms: Double?
        if task.response is HTTPURLResponse {
            // From sending the request to the first byte of the response, without the DNS, TCP and TLS setup
            // of a new connection, which would make the first check of each connection look slow
            if let transaction = metrics.transactionMetrics.last, let sent = transaction.requestStartDate, let received = transaction.responseStartDate {
                ms = max(received.timeIntervalSince(sent) * 1000, 0)
            } else {
                ms = metrics.taskInterval.duration * 1000
            }
        }

        let generation = generation
        DispatchQueue.main.async {
            guard generation == pingGeneration else { return }
            handlePingResult(ms)
        }
    }
}

private var slowCounter = MAX_COUNTS
private var consecutiveTimeouts = 0
private var timeoutCounter = MAX_COUNTS
private var fastCounter = MAX_COUNTS
private var pingRestartTask: DispatchWorkItem? {
    didSet {
        oldValue?.cancel()
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.windows.first?.close()
    }
}

@main
struct IsThereNetApp: App {
    init() {
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        start()
    }

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }

    private let updaterController: SPUStandardUpdaterController
}

// MARK: Constants

private let MS_REGEX_PATTERN: NSRegularExpression = try! NSRegularExpression(pattern: "([0-9.]+) ms", options: [])
private let MAX_COUNTS = 2
private let STALE_PING_RESTART_SECONDS = 60.0
private let FPING = Bundle.main.path(forResource: "fping", ofType: nil)!
private let TCP_FALLBACK_PORT: NWEndpoint.Port = 443
private let CONFIG_PATH = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent(".config")
    .appendingPathComponent("istherenet")
    .appendingPathComponent("config.json")

let SONOMA_TO_ORIGINAL_SOUND_NAMES = [
    "Mezzo": "Basso",
    "Breeze": "Blow",
    "Pebble": "Bottle",
    "Jump": "Frog",
    "Funky": "Funk",
    "Crystal": "Glass",
    "Heroine": "Hero",
    "Pong": "Morse",
    "Sonar": "Ping",
    "Bubble": "Pop",
    "Pluck": "Purr",
    "Sonumi": "Sosumi",
    "Submerge": "Submarine",
    "Boop": "Tink",
]

// MARK: Config

private struct FadeSecondsConfig: Codable, Equatable {
    var connected: Double? = 5.0
    var disconnected: Double? = 0.0
    var slow: Double? = 10.0
}

private struct ColorsConfig: Codable, Equatable {
    var connected: String? = "systemGreen"
    var disconnected: String? = "systemRed"
    var slow: String? = "systemYellow"

    var connectedColor: NSColor {
        connected != nil
            ? NSColor(colorCode: connected!) ?? NSColor(systemColorName: connected!) ?? .systemGreen
            : .systemGreen
    }
    var disconnectedColor: NSColor {
        disconnected != nil
            ? NSColor(colorCode: disconnected!) ?? NSColor(systemColorName: disconnected!) ?? .systemRed
            : .systemRed
    }
    var slowColor: NSColor {
        slow != nil
            ? NSColor(colorCode: slow!) ?? NSColor(systemColorName: slow!) ?? .systemYellow
            : .systemYellow
    }
}

private struct SoundsConfig: Codable, Equatable {
    var connected: String? = "" // e.g. "Funky"
    var disconnected: String? = "" // e.g. "Mezzo"
    var slow: String? = "" // e.g. "Submerge"
    var volume: Float? = 0.7 // relative to system volume, 0.0 - 1.0

    var connectedSound: NSSound? {
        connected != nil ? sound(named: connected!) : nil
    }
    var disconnectedSound: NSSound? {
        disconnected != nil ? sound(named: disconnected!) : nil
    }
    var slowSound: NSSound? {
        slow != nil ? sound(named: slow!) : nil
    }

    func sound(named name: String) -> NSSound? {
        guard let s = NSSound(named: name) ?? NSSound(named: SONOMA_TO_ORIGINAL_SOUND_NAMES[name] ?? "") ?? NSSound(contentsOfFile: name.expandingTildeInPath, byReference: true) else {
            return nil
        }

        s.volume = max(min(volume ?? 0.7, 1.0), 0.0)
        return s
    }
}

private struct Config: Codable, Equatable {
    var pingIP = "1.1.1.1"
    var pingIntervalSeconds = 5.0
    var pingTimeoutSeconds = 1.0
    var pingSlowThresholdMilliseconds = 300.0
    var shellCommandOnStatusChange: String? = ""
    var pingMethod: String? = "icmp" // "icmp" or "http"
    var pingURL: String? = "" // checked with a HEAD request when pingMethod is "http"

    var lineHeight: Double? = 2.0
    var lineGradient: Bool? = false
    var fadeSeconds: FadeSecondsConfig? = FadeSecondsConfig()
    var sounds: SoundsConfig? = SoundsConfig()
    var colors: ColorsConfig? = ColorsConfig()
    var screen: String? = "all"
    var launchAtLogin: Bool? = true
}

private var CONFIG_FS_WATCHER: FSEventStreamRef?
private var CONFIG: Config = {
    if !FileManager.default.fileExists(atPath: CONFIG_PATH.deletingLastPathComponent().path) {
        try? FileManager.default.createDirectory(at: CONFIG_PATH.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    let OLD_CONFIG_PATH = URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Containers/com.lowtechguys.IsThereNet/Data/Library/Application Support/config.json")
    if FileManager.default.fileExists(atPath: OLD_CONFIG_PATH.path),
       let isSymlink = try? OLD_CONFIG_PATH.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, !isSymlink
    {
        try? FileManager.default.moveItem(at: OLD_CONFIG_PATH, to: CONFIG_PATH)
        try? FileManager.default.createSymbolicLink(at: OLD_CONFIG_PATH, withDestinationURL: CONFIG_PATH)
    }

    print("Watching config path: \(CONFIG_PATH.path)")

    CONFIG_FS_WATCHER = FSEventStreamCreate(
        kCFAllocatorDefault,
        { _, _, _, _, flags, _ in
            guard flags.pointee != kFSEventStreamEventFlagHistoryDone else {
                return
            }

            guard let data = try? Data(contentsOf: CONFIG_PATH) else {
                log("Failed to read config.json", to: configLog)
                return
            }
            guard let config = try? JSONDecoder().decode(Config.self, from: data) else {
                log("Failed to decode config.json", to: configLog)
                return
            }
            guard config != CONFIG else {
                return
            }

            CONFIG = config
            log("Config updated: \(CONFIG)", to: configLog)

            DispatchQueue.main.async {
                setupLaunchAtLogin()
                guard pingMonitorRunning else {
                    return
                }
                // The new pingIP or pingMethod has to prove itself again
                icmpRepliedOnThisNetwork = false
                usingTCPFallback = false
                stopPingMonitor()
                pingRestartTask = mainAsyncAfter(1) { startPingMonitor() }
            }
        },
        nil, [CONFIG_PATH.path] as [NSString] as NSArray as CFArray,
        FSEventStreamEventId(UInt32(truncatingIfNeeded: kFSEventStreamEventIdSinceNow)), 0.5 as CFTimeInterval,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
    )
    if let stream = CONFIG_FS_WATCHER {
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        FSEventStreamStart(stream)
    }

    guard let data = try? Data(contentsOf: CONFIG_PATH), let config = try? JSONDecoder().decode(Config.self, from: data) else {
        let defaultConfig = Config()
        let prettyJsonEncoder = JSONEncoder()
        prettyJsonEncoder.outputFormatting = .prettyPrinted
        try? prettyJsonEncoder.encode(defaultConfig).write(to: CONFIG_PATH)

        return defaultConfig
    }
    return config
}()

// MARK: Extensions

extension NSScreen {
    var id: CGDirectDisplayID {
        guard let id = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return 0
        }
        return id
    }
    var isMain: Bool {
        CGDisplayIsMain(id) != 0
    }
}

extension NSColor {
    private static let systemColors: [String: NSColor] = [
        "systemBlue": .systemBlue,
        "systemBrown": .systemBrown,
        "systemGray": .systemGray,
        "systemGreen": .systemGreen,
        "systemIndigo": .systemIndigo,
        "systemMint": .systemMint,
        "systemOrange": .systemOrange,
        "systemPink": .systemPink,
        "systemPurple": .systemPurple,
        "systemRed": .systemRed,
        "systemTeal": .systemTeal,
        "systemYellow": .systemYellow,
        "clear": .clear,
    ]

    convenience init?(systemColorName: String) {
        if let color = NSColor.systemColors[systemColorName] {
            self.init(cgColor: color.cgColor)
            return
        }
        return nil
    }
}

extension NSSound {
    func playIfNotDND() {
        if #available(macOS 12.0, *), focused {
            return
        }
        play()
    }
}

extension Double {
    var intround: Int {
        Int(rounded())
    }
}

extension TimeInterval {
    var ms: Int {
        (self * 1000).intround
    }
}

extension NSWindow {
    func fade(to alpha: CGFloat, duration: TimeInterval = 1.0, then: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = alpha
        } completionHandler: { then?() }
    }
}

extension NSAppearance {
    var isDark: Bool {
        name == .vibrantDark || name == .darkAqua
    }
}

extension String {
    var expandingTildeInPath: String {
        (self as NSString).expandingTildeInPath
    }
}

// MARK: Window

func makeWindow(screen: NSScreen) -> NSWindow {
    let w = NSWindow(
        contentRect: NSRect(x: -5, y: screen.frame.height - 12, width: screen.frame.width + 10, height: 20),
        styleMask: [.fullSizeContentView, .borderless],
        backing: .buffered,
        defer: false,
        screen: screen
    )
    w.backgroundColor = .clear
    w.level = NSWindow.Level(Int(CGShieldingWindowLevel()))

    w.isOpaque = false
    w.hasShadow = false
    w.hidesOnDeactivate = false
    w.ignoresMouseEvents = true
    w.isReleasedWhenClosed = true
    w.isMovableByWindowBackground = false

    w.sharingType = .none
    w.setAccessibilityRole(.popover)
    w.setAccessibilitySubrole(.unknown)

    w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenDisallowsTiling]
    w.alphaValue = 0.0

    return w
}

@MainActor
class Window {
    init(screen: NSScreen) {
        self.screen = screen
        window = makeWindow(screen: screen)
        windowController = NSWindowController(window: window)
    }

    static var all: [Window] = mainThread { NSScreen.screens.map { Window(screen: $0) } }

    var window: NSWindow
    var screen: NSScreen
    var windowController: NSWindowController

    var fader: DispatchWorkItem? {
        didSet { oldValue?.cancel() }
    }
    var closer: DispatchWorkItem? {
        didSet { oldValue?.cancel() }
    }

    static func initAll() {
        mainThread {
            for window in all {
                window.window.alphaValue = 0.0
                window.window.orderOut(nil)
                window.window.setIsVisible(false)
            }
            all = NSScreen.screens.map { Window(screen: $0) }
        }
    }

    func draw(_ color: NSColor, hideAfter: TimeInterval = 5, sound: NSSound? = nil) {
        lastColor = color
        lastHideAfter = hideAfter
        fader?.cancel()
        closer?.cancel()

        // The line's top point sits above the screen edge, so `height` points stay visible
        let height = max(1, min(CONFIG.lineHeight ?? 2, 100))
        let width = screen.frame.width + 10
        let lineFrame = NSRect(x: 0, y: 10, width: width, height: height + 1)

        let line: NSView
        if CONFIG.lineGradient ?? false {
            let gradient = CAGradientLayer()
            gradient.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
            gradient.startPoint = CGPoint(x: 0.5, y: 1)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)

            line = NSView(frame: lineFrame)
            line.layer = gradient
            line.wantsLayer = true
        } else {
            let box = NSBox(frame: lineFrame)
            box.boxType = .custom
            box.borderWidth = 0
            box.fillColor = color

            box.shadow = NSShadow()
            box.shadow!.shadowColor = color
            box.shadow!.shadowBlurRadius = 3
            box.shadow!.shadowOffset = .init(width: 0, height: -2)
            line = box
        }

        let containerView = NSView()
        containerView.frame = NSRect(x: 0, y: 0, width: width, height: height + 18)
        containerView.addSubview(line)

        window.setContentSize(NSSize(width: width, height: height + 18))
        window.contentView = containerView
        window.setFrameOrigin(NSPoint(x: screen.frame.minX - 5, y: screen.frame.maxY - height - 10))

        window.windowController?.showWindow(nil)
        window.fade(to: 1.0) { [weak window] in
            guard let appearance = menubarIcon?.button?.effectiveAppearance, appearance.isDark else {
                return
            }
            window?.fade(to: 0.7)
        }

        if let sound, !sound.isPlaying {
            sound.playIfNotDND()
        }

        guard hideAfter > 0 else { return }

        fader = mainAsyncAfter(hideAfter) { [weak self] in
            self?.window.fade(to: 0.01, duration: 2.0)

            self?.closer = mainAsyncAfter(2.0) {
                self?.window.alphaValue = 0.0
                lastColor = nil
                lastHideAfter = nil
            }
        }
    }

}
