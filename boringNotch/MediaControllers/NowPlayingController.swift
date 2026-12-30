//
//  NowPlayingController.swift
//  boringNotch
//
//  Created by Alexander on 2025-03-29.
//
//  多客户端识别（灵动岛 2.1 改动，基于 Boring Notch GPL-3.0）：
//  上游只订阅 MediaRemote 选中的“那一个”正在播放客户端，别的 App 在放也
//  看不见。这里在流式订阅之外加了一路轮询：每 2 秒对正在运行的常见播放器
//  用 `adapter get --bundle-id=<ID>` 逐个读（新版 mediaremote-adapter，
//  见 PR #42），正在放的优先、最近活跃的其次；再加一路 CoreAudio 兜底，
//  有声音在放但谁都没上报时只显示“正在播放”，不编歌名。
//  控制（播放/暂停/切歌）仍只能发给被系统选中的客户端（上游 PR #43 因
//  不安全被撤回），非选中客户端只有 Music/Spotify 能走 AppleScript，
//  其余的按了不会有反应 —— 界面不要假装能控。
//

import AppKit
import Combine
import CoreAudio
import Foundation

final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    func updatePlaybackInfo() async {
        await fetchFavoriteStateIfSupported()
    }

    // MARK: - Properties
    @Published private(set) var playbackState: PlaybackState = .init(
        bundleIdentifier: "com.apple.Music"
    )

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.apple.Music" || bundleID == "com.spotify.client"
    }

    var supportsFavorite: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.apple.Music"
    }

    func setFavorite(_ favorite: Bool) async {
        let bundleID = playbackState.bundleIdentifier

        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            if !runningApps.isEmpty {
                let script = """
                tell application "Music"
                    try
                        set favorited of current track to \(favorite ? "true" : "false")
                    end try
                end tell
                """
                try? await AppleScriptHelper.executeVoid(script)
            }
        }

        // Update the favorite state locally and fetch updated info
        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    private var lastMusicItem:
        (title: String, artist: String, album: String, duration: TimeInterval, artworkData: Data?)?

    // MARK: - Media Remote Functions
    private let mediaRemoteBundle: CFBundle
    private let MRMediaRemoteSendCommandFunction: @convention(c) (Int, AnyObject?) -> Void
    private let MRMediaRemoteSetElapsedTimeFunction: @convention(c) (Double) -> Void
    private let MRMediaRemoteSetShuffleModeFunction: @convention(c) (Int) -> Void
    private let MRMediaRemoteSetRepeatModeFunction: @convention(c) (Int) -> Void

    private var process: Process?
    private var pipeHandler: JSONLinesPipeHandler?
    private var streamTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    // MARK: - 多客户端识别（2.1 新增）

    /// 轮询时逐个 `get --bundle-id` 的播放器。只列有把握的 bundle ID；
    /// 没列上的 App 仍走流式订阅（被系统选中时能显示）。想加新的往这里加。
    /// 注意：`get --bundle-id` 同时按自身和父 App 的 bundle ID 匹配，所以
    /// 传浏览器主程序 ID 就能读到它走 WebKit.GPU helper 的播放。
    static let pollBundleIDs: [String] = [
        "com.apple.Music", // Apple Music
        "com.spotify.client", // Spotify
        "com.google.Chrome", // Chrome（含 B 站/YouTube 网页版）
        "com.apple.Safari", // Safari
        "com.microsoft.edgemac", // Edge
        "com.brave.Browser", // Brave
        "company.thebrowser.Browser", // Arc
        "org.mozilla.firefox", // Firefox
        "com.colliderli.iina", // IINA
        "org.videolan.vlc", // VLC
        "com.netease.163music", // 网易云音乐（上报时有时无，见 NetEaseMusicController）
    ]

    /// 流式订阅给出的最新状态（系统选中的那一个客户端）。
    private var streamPlaybackState: PlaybackState?
    /// 流式订阅当前选中的客户端（父 App bundle ID 优先）。
    private var electedBundleIdentifier: String?
    /// 轮询读到的各客户端最新状态，key 是父 App bundle ID 优先的 ID。
    private var polledStates: [String: (state: PlaybackState, lastSeen: Date)] = [:]
    /// 当前胜出者的 bundle ID（用来判断是否换歌/换 App、是否需要补抓封面）。
    private var activeWinnerBundleIdentifier: String?
    /// 上次补抓封面的胜出曲目 key，避免重复跑 `get`。
    private var lastArtworkFetchKey: String = ""

    /// CoreAudio 兜底：默认输出设备持续出声的起始时间（nil = 当前没出声）。
    private var audioRunningSince: Date?
    /// 当前是否正在显示 CoreAudio 兜底的“正在播放”。
    private var showingAudioFallback = false

    // MARK: - Initialization
    init?() {
        guard
            let bundle = CFBundleCreate(
                kCFAllocatorDefault,
                NSURL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework")),
            let MRMediaRemoteSendCommandPointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSendCommand" as CFString),
            let MRMediaRemoteSetElapsedTimePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetElapsedTime" as CFString),
            let MRMediaRemoteSetShuffleModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetShuffleMode" as CFString),
            let MRMediaRemoteSetRepeatModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetRepeatMode" as CFString)

        else { return nil }

        mediaRemoteBundle = bundle
        MRMediaRemoteSendCommandFunction = unsafeBitCast(
            MRMediaRemoteSendCommandPointer, to: (@convention(c) (Int, AnyObject?) -> Void).self)
        MRMediaRemoteSetElapsedTimeFunction = unsafeBitCast(
            MRMediaRemoteSetElapsedTimePointer, to: (@convention(c) (Double) -> Void).self)
        MRMediaRemoteSetShuffleModeFunction = unsafeBitCast(
            MRMediaRemoteSetShuffleModePointer, to: (@convention(c) (Int) -> Void).self)
        MRMediaRemoteSetRepeatModeFunction = unsafeBitCast(
            MRMediaRemoteSetRepeatModePointer, to: (@convention(c) (Int) -> Void).self)

        Task { await setupNowPlayingObserver() }
        startClientPolling()
    }

    deinit {
        streamTask?.cancel()
        pollTask?.cancel()

        if let pipeHandler = self.pipeHandler {
            Task { await pipeHandler.close()
            }
        }

        if let process = self.process {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        self.process = nil
        self.pipeHandler = nil
    }

    // MARK: - Protocol Implementation

    /// MediaRemote 命令永远发给被系统选中的客户端。只有胜出者就是被选中
    /// 客户端时，控制才一定落在它头上。
    private var winnerIsElectedClient: Bool {
        guard let elected = electedBundleIdentifier, !elected.isEmpty else { return true }
        return playbackState.bundleIdentifier == elected
    }

    /// 胜出者不是被选中客户端时，Music/Spotify 可走 AppleScript 控制；
    /// 别的 App 没有可靠的控制路子（不要假装能控）。
    private func appleScriptControl(_ musicScript: String, _ spotifyScript: String) async -> Bool {
        let bundleID = playbackState.bundleIdentifier
        let script: String?
        if bundleID == "com.apple.Music" {
            script = musicScript
        } else if bundleID == "com.spotify.client" {
            script = spotifyScript
        } else {
            return false
        }
        guard let script,
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        else { return false }
        try? await AppleScriptHelper.executeVoid(script)
        return true
    }

    func play() async {
        if winnerIsElectedClient {
            MRMediaRemoteSendCommandFunction(0, nil)
        } else if !(await appleScriptControl(
            "tell application \"Music\" to play",
            "tell application \"Spotify\" to play"
        )) {
            NSLog("NowPlaying: play() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
        }
    }

    func pause() async {
        if winnerIsElectedClient {
            MRMediaRemoteSendCommandFunction(1, nil)
        } else if !(await appleScriptControl(
            "tell application \"Music\" to pause",
            "tell application \"Spotify\" to pause"
        )) {
            NSLog("NowPlaying: pause() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
        }
    }

    func togglePlay() async {
        if winnerIsElectedClient {
            MRMediaRemoteSendCommandFunction(2, nil)
        } else if !(await appleScriptControl(
            "tell application \"Music\" to playpause",
            "tell application \"Spotify\" to playpause"
        )) {
            NSLog("NowPlaying: togglePlay() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
        }
    }

    func nextTrack() async {
        if winnerIsElectedClient {
            MRMediaRemoteSendCommandFunction(4, nil)
        } else if !(await appleScriptControl(
            "tell application \"Music\" to next track",
            "tell application \"Spotify\" to next track"
        )) {
            NSLog("NowPlaying: nextTrack() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
        }
    }

    func previousTrack() async {
        if winnerIsElectedClient {
            MRMediaRemoteSendCommandFunction(5, nil)
        } else if !(await appleScriptControl(
            "tell application \"Music\" to previous track",
            "tell application \"Spotify\" to previous track"
        )) {
            NSLog("NowPlaying: previousTrack() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
        }
    }

    func seek(to time: Double) async {
        if winnerIsElectedClient {
            MRMediaRemoteSetElapsedTimeFunction(time)
        } else {
            // AppleScript 进度控制只对 Music/Spotify 可靠。
            let done = await appleScriptControl(
                "tell application \"Music\" to set player position to \(time)",
                "tell application \"Spotify\" to set player position to \(time)"
            )
            if !done {
                NSLog("NowPlaying: seek() ignored, current player %@ is not the elected client", playbackState.bundleIdentifier)
            }
        }
    }

    func isActive() -> Bool {
        return true
    }

    func toggleShuffle() async {
        // MRMediaRemoteSendCommandFunction(6, nil)
        MRMediaRemoteSetShuffleModeFunction(playbackState.isShuffled ? 1 : 3)
        playbackState.isShuffled.toggle()
    }

    func toggleRepeat() async {
        // MRMediaRemoteSendCommandFunction(7, nil)
        let newRepeatMode = (playbackState.repeatMode == .off) ? 3 : (playbackState.repeatMode.rawValue - 1)
        playbackState.repeatMode = RepeatMode(rawValue: newRepeatMode) ?? .off
        MRMediaRemoteSetRepeatModeFunction(newRepeatMode)
    }

    func setVolume(_ level: Double) async {
        // MediaRemote framework doesn't provide direct volume control for the active audio session
        // As a workaround, try to control the currently active music app directly
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)

        let bundleID = playbackState.bundleIdentifier
        if !bundleID.isEmpty {
            if bundleID == "com.apple.Music" {
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
                if !runningApps.isEmpty {
                    let script = "tell application \"Music\" to set sound volume to \(volumePercentage)"
                    try? await AppleScriptHelper.executeVoid(script)
                }
            } else if bundleID == "com.spotify.client" {
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client")
                if !runningApps.isEmpty {
                    let script = "tell application \"Spotify\" to set sound volume to \(volumePercentage)"
                    try? await AppleScriptHelper.executeVoid(script)
                }
            }
        }

        playbackState.volume = clampedLevel
    }

    // MARK: - Setup Methods
    private func setupNowPlayingObserver() async {
        // 先停掉旧的流（断线重连时会再次进来），避免两个 perl 进程同时跑。
        if let oldProcess = process, oldProcess.isRunning {
            oldProcess.terminate()
        }
        if let oldHandler = pipeHandler {
            await oldHandler.close()
        }
        process = nil
        pipeHandler = nil

        let process = Process()
        guard
            let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
            let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
        else {
            assertionFailure("Could not find mediaremote-adapter.pl script or framework path")
            return
        }

        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, frameworkPath, "stream"]

        let pipeHandler = JSONLinesPipeHandler()
        process.standardOutput = await pipeHandler.getPipe()

        self.process = process
        self.pipeHandler = pipeHandler

        do {
            try process.run()
            streamTask = Task { [weak self] in
                await self?.processJSONStream()
            }
        } catch {
            assertionFailure("Failed to launch mediaremote-adapter.pl: \(error)")
        }
    }

    // MARK: - Async Stream Processing
    private func processJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }

        await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
            await self?.handleAdapterUpdate(update)
        }

        // 流断了（适配器崩了/被杀掉）。没在析构就 1 秒后重连，别让岛永久失明。
        guard !Task.isCancelled else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        await setupNowPlayingObserver()
    }

    // MARK: - 多客户端轮询（2.1 新增）

    private func startClientPolling() {
        pollTask = Task { [weak self] in
            // 先等流起来，再开始轮询，避免启动瞬间抢跑。
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled {
                await self?.pollCycle()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// 一轮轮询：只问正在运行的 App（省进程），再看 CoreAudio 兜底。
    private func pollCycle() async {
        guard
            let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
            let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
        else { return }

        let runningIDs = Set(
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        let targets = Self.pollBundleIDs.filter { runningIDs.contains($0) }
        if !targets.isEmpty {
            // 用 TaskGroup 并行跑 `get`，只传 Sendable 的值进去，不抓 self。
            let found: [(String, [NowPlayingPayload])] = await withTaskGroup(
                of: (String, [NowPlayingPayload]?).self
            ) { group in
                for id in targets {
                    group.addTask {
                        let payloads = await Self.runAdapterGet(
                            scriptURL: scriptURL, frameworkPath: frameworkPath,
                            bundleID: id, includeArtwork: false)
                        return (id, payloads)
                    }
                }
                var collected: [(String, [NowPlayingPayload])] = []
                for await (id, payloads) in group {
                    if let payloads { collected.append((id, payloads)) }
                }
                return collected
            }
            for (_, payloads) in found {
                for payload in payloads {
                    handlePolledPayload(payload)
                }
            }
        }

        refreshAudioFallback()
        await recomputeActiveState()
    }

    /// 一次性跑 `perl mediaremote-adapter.pl <framework> get --bundle-id=<ID>`。
    /// 返回该 App 匹配到的全部客户端 payload（无匹配时为空数组）。
    /// 注意：`get --bundle-id` 需要新版 adapter（PR #42）；CI 构建时会从
    /// 上游 mediaremote-adapter 重新编 framework 和 .pl 替换掉包里旧的。
    private static func runAdapterGet(
        scriptURL: URL, frameworkPath: String, bundleID: String, includeArtwork: Bool
    ) async -> [NowPlayingPayload]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        var args = [scriptURL.path, frameworkPath, "get", "--bundle-id=\(bundleID)", "--allow-missing-title"]
        if !includeArtwork { args.append("--no-artwork") }
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // 3 秒超时：读不到就杀掉，别让轮询卡住。
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard !data.isEmpty else { return nil }
        return try? JSONDecoder().decode([NowPlayingPayload].self, from: data)
    }

    /// 把轮询到的 payload 记下来（不直接覆盖当前显示，统一走 recompute）。
    private func handlePolledPayload(_ payload: NowPlayingPayload) {
        let bundleID = payload.parentApplicationBundleIdentifier
            ?? payload.bundleIdentifier ?? ""
        guard !bundleID.isEmpty else { return }
        var state = playbackStateFromPayload(payload, diff: false, previous: polledStates[bundleID]?.state)
        // 轮询没带封面：同一首歌就留着上次的封面，别闪成空白。
        if state.artwork == nil, let previous = polledStates[bundleID]?.state,
           previous.title == state.title, previous.artist == state.artist {
            state.artwork = previous.artwork
        }
        polledStates[bundleID] = (state, Date())
    }

    /// 胜出者换了且没封面时，单独跑一次带封面的 `get` 补抓。
    /// key 是 bundleID + "|" + 歌名 + "|" + 歌手，同首歌只抓一次。
    private func fetchArtworkForWinnerIfNeeded(bundleID: String, key: String) {
        let winnerKey = bundleID + "|" + key
        guard winnerKey != lastArtworkFetchKey else { return }
        lastArtworkFetchKey = winnerKey
        Task { [weak self] in
            guard
                let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
                let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
            else { return }
            guard let payloads = await Self.runAdapterGet(
                scriptURL: scriptURL, frameworkPath: frameworkPath,
                bundleID: bundleID, includeArtwork: true),
                  let payload = payloads.first,
                  let artworkString = payload.artworkData,
                  let data = Data(base64Encoded: artworkString.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return }
            guard !Task.isCancelled else { return }
            await self?.mergeArtwork(data, forBundleID: bundleID, key: key)
        }
    }

    private func mergeArtwork(_ data: Data, forBundleID bundleID: String, key: String) async {
        if var entry = polledStates[bundleID] {
            entry.state.artwork = data
            polledStates[bundleID] = entry
        }
        if playbackState.bundleIdentifier == bundleID,
           playbackState.title + "|" + playbackState.artist == key {
            playbackState.artwork = data
        }
    }

    // MARK: - CoreAudio 兜底（2.1 新增）

    /// 默认输出设备当前是否在出声。只读一个布尔值，不拿任何元数据。
    private func isDefaultOutputRunning() -> Bool {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown
        else { return false }
        var runningAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var runningSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            deviceID, &runningAddress, 0, nil, &runningSize, &running) == noErr
        else { return false }
        return running != 0
    }

    /// 每轮轮询顺带刷新兜底状态：持续出声超过 1 秒才算（忽略短提示音）。
    private func refreshAudioFallback() {
        if isDefaultOutputRunning() {
            if audioRunningSince == nil { audioRunningSince = Date() }
        } else {
            audioRunningSince = nil
            showingAudioFallback = false
        }
    }

    private var audioFallbackReady: Bool {
        guard let since = audioRunningSince else { return false }
        return Date().timeIntervalSince(since) > 1
    }

    /// 兜底显示用的合成状态：只说“有声音在放”，歌名/封面一律不编。
    /// bundle ID 取前台 App（拿不到真实播放 App 时就用它兜个图标）。
    private func audioFallbackState() -> PlaybackState {
        let frontmost = NSWorkspace.shared.frontmostApplication
        var state = PlaybackState(
            bundleIdentifier: frontmost?.bundleIdentifier ?? "",
            title: "正在播放", artist: frontmost?.localizedName ?? "")
        state.isPlaying = true
        state.playbackRate = 1
        state.lastUpdated = Date()
        return state
    }

    // MARK: - 胜出者选择

    /// 从流、轮询、兜底里挑一个显示。优先级（故意让流优先，避免两个 App
    /// 同时放时岛上来回横跳）：
    /// 流在放 > 轮询在放（最新）> 流暂停但有内容 > 轮询暂停（最新）>
    /// CoreAudio 兜底 > 保持现状。
    private func recomputeActiveState() async {
        var polledCandidates: [(state: PlaybackState, lastSeen: Date)] = []
        for (_, entry) in polledStates {
            if !entry.state.title.isEmpty || entry.state.isPlaying {
                polledCandidates.append((entry.state, entry.lastSeen))
            }
        }
        // 剪掉 10 秒没再见过的轮询记录，避免死掉的 App 一直占着。
        let now = Date()
        polledStates = polledStates.filter { now.timeIntervalSince($0.value.lastSeen) < 10 }

        let stream = streamPlaybackState
        let streamUsable = stream != nil && (!stream!.title.isEmpty || stream!.isPlaying)
        let polledPlaying = polledCandidates.filter { $0.state.isPlaying }
        let winner: PlaybackState?
        if let stream, streamUsable, stream.isPlaying {
            winner = stream
        } else if let best = polledPlaying.max(by: { $0.lastSeen < $1.lastSeen }) {
            winner = best.state
        } else if let stream, streamUsable {
            winner = stream
        } else if let best = polledCandidates.max(by: { $0.lastSeen < $1.lastSeen }) {
            winner = best.state
        } else if audioFallbackReady {
            winner = audioFallbackState()
        } else {
            winner = nil
        }

        guard let winner else {
            showingAudioFallback = false
            return
        }

        let isFallback = winner.title == "正在播放" && !streamUsable && polledCandidates.isEmpty
        showingAudioFallback = isFallback

        // 胜出者换歌/换 App 且没封面时，补抓一次封面（同首歌只抓一次）。
        let key = winner.title + "|" + winner.artist
        let winnerKey = winner.bundleIdentifier + "|" + key
        if !isFallback, winner.artwork == nil, winnerKey != lastArtworkFetchKey {
            fetchArtworkForWinnerIfNeeded(bundleID: winner.bundleIdentifier, key: key)
        }
        activeWinnerBundleIdentifier = winner.bundleIdentifier

        // 内容没变就别反复 publish，免得岛上翻页动画一直闪。
        let current = playbackState
        if current.bundleIdentifier == winner.bundleIdentifier,
           current.title == winner.title,
           current.artist == winner.artist,
           current.album == winner.album,
           current.isPlaying == winner.isPlaying,
           current.artwork == winner.artwork {
            // 只刷新进度（流式订阅的 elapsedTime 会自己推进；轮询的按快照估算）。
            if current.currentTime != winner.currentTime {
                playbackState.currentTime = winner.currentTime
            }
            return
        }
        playbackState = winner
    }

    // MARK: - Update Methods

    /// 把 adapter payload 转成 PlaybackState。流式订阅和轮询共用。
    /// diff=true 时缺失字段沿用上一个状态；换播放器时强制按全量处理
    /// （借 power.notch 的修法，别把上一个播放器的歌名继承过来）。
    private func playbackStateFromPayload(
        _ payload: NowPlayingPayload, diff: Bool, previous: PlaybackState?
    ) -> PlaybackState {
        let previous = previous ?? playbackState
        var newPlaybackState = PlaybackState(bundleIdentifier: previous.bundleIdentifier)

        newPlaybackState.title = payload.title ?? (diff ? previous.title : "")
        newPlaybackState.artist = payload.artist ?? (diff ? previous.artist : "")
        newPlaybackState.album = payload.album ?? (diff ? previous.album : "")
        newPlaybackState.duration = payload.duration ?? (diff ? previous.duration : 0)

        if let elapsedTime = payload.elapsedTime {
            // 轮询是快照：用 timestamp 把进度估算到现在。
            if let dateString = payload.timestamp,
               let date = ISO8601DateFormatter().date(from: dateString) {
                let rate = payload.playbackRate ?? previous.playbackRate
                let playing = payload.playing ?? (rate > 0)
                newPlaybackState.currentTime = playing
                    ? elapsedTime + rate * Date().timeIntervalSince(date)
                    : elapsedTime
            } else {
                newPlaybackState.currentTime = elapsedTime
            }
        } else if diff {
            if payload.playing == false {
                let timeSinceLastUpdate = Date().timeIntervalSince(previous.lastUpdated)
                newPlaybackState.currentTime = previous.currentTime + (previous.playbackRate * timeSinceLastUpdate)
            } else {
                newPlaybackState.currentTime = previous.currentTime
            }
        } else {
            newPlaybackState.currentTime = 0
        }

        if let shuffleMode = payload.shuffleMode {
            newPlaybackState.isShuffled = shuffleMode != 1
        } else if !diff {
            newPlaybackState.isShuffled = false
        } else {
            newPlaybackState.isShuffled = previous.isShuffled
        }
        if let repeatModeValue = payload.repeatMode {
            newPlaybackState.repeatMode = RepeatMode(rawValue: repeatModeValue) ?? .off
        } else if !diff {
            newPlaybackState.repeatMode = .off
        } else {
            newPlaybackState.repeatMode = previous.repeatMode
        }

        if let artworkDataString = payload.artworkData {
            newPlaybackState.artwork = Data(
                base64Encoded: artworkDataString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } else if !diff {
            newPlaybackState.artwork = nil
        } else {
            newPlaybackState.artwork = previous.artwork
        }

        if let dateString = payload.timestamp,
           let date = ISO8601DateFormatter().date(from: dateString) {
            newPlaybackState.lastUpdated = date
        } else if !diff {
            newPlaybackState.lastUpdated = Date()
        } else {
            newPlaybackState.lastUpdated = previous.lastUpdated
        }

        newPlaybackState.playbackRate = payload.playbackRate ?? (diff ? previous.playbackRate : 1.0)
        newPlaybackState.isPlaying = payload.playing ?? (diff ? previous.isPlaying : false)
        newPlaybackState.bundleIdentifier = (
            payload.parentApplicationBundleIdentifier ??
            payload.bundleIdentifier ??
            (diff ? previous.bundleIdentifier : "")
        )

        newPlaybackState.volume = payload.volume ?? (diff ? previous.volume : 0.5)

        return newPlaybackState
    }

    private func handleAdapterUpdate(_ update: NowPlayingUpdate) async {
        let payload = update.payload
        let reportedBundle = payload.parentApplicationBundleIdentifier ?? payload.bundleIdentifier
        // 换了播放器时，第一帧必须按全量处理，别继承上一个播放器的歌名。
        let changedPlayer = reportedBundle.map { $0 != playbackState.bundleIdentifier } ?? false
        let diff = (update.diff ?? false) && !changedPlayer

        let newState = playbackStateFromPayload(payload, diff: diff, previous: playbackState)
        streamPlaybackState = newState
        electedBundleIdentifier = newState.bundleIdentifier
        await recomputeActiveState()

        // Fetch favorite state for supported apps asynchronously
        // await fetchFavoriteStateIfSupported()
    }

     private func fetchFavoriteStateIfSupported() async {
         let bundleID = playbackState.bundleIdentifier

         if bundleID == "com.apple.Music" {
             let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
             guard !runningApps.isEmpty else { return }

             let script = """
             tell application "Music"
                 try
                     return favorited of current track
                 on error
                     return false
                 end try
             end tell
             """
             if let result = try? await AppleScriptHelper.execute(script) {
                 var updated = self.playbackState
                 updated.isFavorite = result.booleanValue
                 self.playbackState = updated
             }
         }
     }

}

struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let volume: Double?
}

actor JSONLinesPipeHandler {
    private let pipe: Pipe
    private let fileHandle: FileHandle
    private var buffer = ""

    init() {
        self.pipe = Pipe()
        self.fileHandle = pipe.fileHandleForReading
    }

    func getPipe() -> Pipe {
        return pipe
    }

    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            try await self.processLines(as: type) { decodedObject in
                await onLine(decodedObject)
            }
        } catch {
            print("Error processing JSON stream: \(error)")
        }
    }

    private func processLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async throws {
        while true {
            let data = try await readData()
            guard !data.isEmpty else { break }

            if let chunk = String(data: data, encoding: .utf8) {
                buffer.append(chunk)

                while let range = buffer.range(of: "\n") {
                    let line = String(buffer[..<range.lowerBound])
                    buffer = String(buffer[range.upperBound...])

                    if !line.isEmpty {
                        await processJSONLine(line, as: type, onLine: onLine)
                    }
                }
            }
        }
    }

    private func processJSONLine<T: Decodable>(_ line: String, as type: T.Type, onLine: @escaping (T) async -> Void) async {
        guard let data = line.data(using: .utf8) else {
            return
        }
        do {
            let decodedObject = try JSONDecoder().decode(T.self, from: data)
            await onLine(decodedObject)
        } catch {
            // Ignore lines that can't be decoded
        }
    }

    private func readData() async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in

            fileHandle.readabilityHandler = { handle in
                let data = handle.availableData
                handle.readabilityHandler = nil
                continuation.resume(returning: data)
            }
        }
    }

    func close() async {
        do {
            fileHandle.readabilityHandler = nil
            try fileHandle.close()
            try pipe.fileHandleForWriting.close()
        } catch {
            print("Error closing pipe handler: \(error)")
        }
    }
}
