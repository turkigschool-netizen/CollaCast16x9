import Foundation
import AVFoundation
import Combine
import UIKit

@MainActor
final class AirPlayCastController: ObservableObject {
    enum LatencyProfile: String, CaseIterable, Identifiable {
        case ultraLow = "low"
        case balanced = "balanced"
        case crisp = "crisp"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .ultraLow: return "فوري (0.20s)"
            case .balanced: return "متوازن (0.30s)"
            case .crisp: return "أقوى ثبات (0.45s)"
            }
        }

        var segmentDuration: Double {
            switch self {
            case .ultraLow: return 0.20
            case .balanced: return 0.30
            case .crisp: return 0.45
            }
        }

        var bitrateBps: Int {
            switch self {
            case .ultraLow: return 8_500_000
            case .balanced: return 7_000_000
            case .crisp: return 10_000_000
            }
        }
    }

    @Published var config: CropConfiguration {
        didSet {
            saveConfig()
            Task { await pushConfigToExtension() }
        }
    }
    @Published var autoStopMinutes: Int {
        didSet {
            UserDefaults.standard.set(autoStopMinutes, forKey: autoStopKey)
        }
    }
    @Published var status: StreamStatusSnapshot?
    @Published var isExtensionActive = false
    @Published var isAirPlayActive = false
    @Published var isPlayerAttached = false
    @Published var streamURLString: String?
    @Published var errorMessage: String?
    @Published var reconnectCount = 0
    @Published var remainingAutoStopSeconds: Int?

    let player = AVPlayer()

    private let configDefaultsKey = "CollaCast16x9.CropConfiguration.v4"
    private let autoStopKey = "CollaCast16x9.AutoStopMinutes.v1"
    private var pollTimer: Timer?
    private var kvoAirPlayToken: NSKeyValueObservation?
    private var kvoItemStatusToken: NSKeyValueObservation?
    private var extDisplayObserver: AnyCancellable?
    private var failedEndObserver: NSObjectProtocol?
    private var stalledObserver: NSObjectProtocol?
    private var lastPushedConfig: CropConfiguration?
    private var isPollingExtension = false
    private var isPushingConfig = false

    private var waitingSince: Date?
    private var lastReconnectTime: Date = .distantPast
    private var broadcastStartedAt: Date?

    var selectedProfile: LatencyProfile {
        get {
            if config.segmentDurationSeconds <= 0.24 { return .ultraLow }
            if config.segmentDurationSeconds <= 0.36 { return .balanced }
            return .crisp
        }
        set {
            config.segmentDurationSeconds = newValue.segmentDuration
            config.bitrateBps = newValue.bitrateBps
        }
    }

    init() {
        if let savedData = UserDefaults.standard.data(forKey: configDefaultsKey),
           let decoded = try? JSONDecoder().decode(CropConfiguration.self, from: savedData) {
            self.config = decoded
        } else {
            self.config = .default
        }

        if UserDefaults.standard.object(forKey: autoStopKey) != nil {
            self.autoStopMinutes = UserDefaults.standard.integer(forKey: autoStopKey)
        } else {
            self.autoStopMinutes = 90
        }

        configurePlayerForBackgroundAirPlay()
        registerPlaybackObservers()

        extDisplayObserver = ExternalDisplayState.shared.$isConnected
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncTransportMode()
                }
            }

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            ExternalDisplayState.shared.startMonitoring()
            startPollingExtension()
        }
    }

    deinit {
        pollTimer?.invalidate()
        kvoAirPlayToken?.invalidate()
        kvoItemStatusToken?.invalidate()
        extDisplayObserver?.cancel()
        if let failedEndObserver { NotificationCenter.default.removeObserver(failedEndObserver) }
        if let stalledObserver { NotificationCenter.default.removeObserver(stalledObserver) }
    }

    private func configurePlayerForBackgroundAirPlay() {
        updateAudioSession(forExternalAirPlayVideo: false)

        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.isMuted = true

        kvoAirPlayToken = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAirPlayActive = active
                self.player.isMuted = !active
                self.updateAudioSession(forExternalAirPlayVideo: active)
                self.syncTransportMode()
            }
        }
    }

    private func updateAudioSession(forExternalAirPlayVideo active: Bool) {
        do {
            let session = AVAudioSession.sharedInstance()
            if active {
                try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo, options: [])
            } else {
                try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            errorMessage = "تنبيه الصوت: \(error.localizedDescription)"
        }
    }

    private func syncTransportMode() {
        let shouldUseHLS = isAirPlayActive || !ExternalDisplayState.shared.isConnected
        if config.hlsEnabled != shouldUseHLS {
            config.hlsEnabled = shouldUseHLS
        }
        if !shouldUseHLS && isPlayerAttached {
            detachPlayer()
        }
        if isExtensionActive {
            if isAirPlayActive {
                DirectStreamClient.shared.stop()
            } else {
                DirectStreamClient.shared.start()
            }
        }
    }

    private func registerPlaybackObservers() {
        failedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerAutoReconnectIfEligible()
            }
        }

        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerAutoReconnectIfEligible()
            }
        }
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configDefaultsKey)
        }
    }

    private func startPollingExtension() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.pollOnce()
            }
        }
    }

    func pollOnce() async {
        guard !isPollingExtension else { return }
        isPollingExtension = true
        defer { isPollingExtension = false }

        let port = CropConfiguration.defaultPort
        guard let statusURL = URL(string: "http://127.0.0.1:\(port)/status") else { return }

        var request = URLRequest(url: statusURL)
        request.timeoutInterval = 0.6
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                handleExtensionOffline()
                return
            }
            let snap = try JSONDecoder().decode(StreamStatusSnapshot.self, from: data)
            self.status = snap

            if snap.isStreaming {
                if !self.isExtensionActive {
                    self.broadcastStartedAt = Date()
                    self.isExtensionActive = true
                    self.syncTransportMode()
                }
                await checkPrivacyAutoStop()

                if self.lastPushedConfig != self.config {
                    await pushConfigToExtension()
                }
                if config.hlsEnabled && snap.segmentsGenerated >= CropConfiguration.minimumHLSSegments {
                    attachPlayerIfNeeded(using: snap)
                    evaluatePlaybackHealth(using: snap)
                }
            } else {
                handleExtensionOffline()
            }
        } catch {
            handleExtensionOffline()
        }
    }

    private func checkPrivacyAutoStop() async {
        guard autoStopMinutes > 0, let started = broadcastStartedAt else {
            remainingAutoStopSeconds = nil
            return
        }
        let elapsed = Int(Date().timeIntervalSince(started))
        let totalAllowed = autoStopMinutes * 60
        let remaining = max(0, totalAllowed - elapsed)
        remainingAutoStopSeconds = remaining
        if remaining == 0 {
            await stopBroadcastFromApp()
        }
    }

    private func evaluatePlaybackHealth(using snap: StreamStatusSnapshot) {
        guard isPlayerAttached else { return }
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            if waitingSince == nil {
                waitingSince = Date()
            } else if let since = waitingSince,
                      Date().timeIntervalSince(since) > (player.currentTime().seconds > 0 ? 3.5 : 12) {
                triggerAutoReconnectIfEligible()
            }
        } else {
            waitingSince = nil
        }

        if let expectedHost = snap.lanIPv4 {
            let expectedPrefix = "http://\(expectedHost):\(snap.activePort)/"
            if let current = streamURLString, !current.hasPrefix(expectedPrefix) {
                reconnectPlayer()
            }
        }
    }

    private func triggerAutoReconnectIfEligible() {
        guard isExtensionActive, config.hlsEnabled, Date().timeIntervalSince(lastReconnectTime) >= 3.0 else {
            return
        }
        lastReconnectTime = Date()
        waitingSince = nil
        reconnectCount += 1
        reconnectPlayer()
    }

    private func handleExtensionOffline() {
        if isExtensionActive {
            DirectStreamClient.shared.stop()
        }
        isExtensionActive = false
        broadcastStartedAt = nil
        remainingAutoStopSeconds = nil
        lastPushedConfig = nil
        waitingSince = nil
        if isPlayerAttached {
            detachPlayer()
        }
    }

    func pushConfigToExtension() async {
        guard !isPushingConfig else { return }
        isPushingConfig = true
        defer { isPushingConfig = false }

        let submittedConfig = config
        let port = CropConfiguration.defaultPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/config") else { return }
        guard let body = try? JSONEncoder().encode(submittedConfig) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 0.8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                lastPushedConfig = submittedConfig
                errorMessage = nil
            }
        } catch {
            // Extension not started yet; config pushes automatically when broadcast starts.
        }
    }

    func stopBroadcastFromApp() async {
        let port = CropConfiguration.defaultPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/stop") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.0
        _ = try? await URLSession.shared.data(for: request)
        handleExtensionOffline()
    }

    private func attachPlayerIfNeeded(using snap: StreamStatusSnapshot) {
        let host = snap.lanIPv4 ?? NetworkInterfaceHelper.currentWiFiIPv4Address() ?? "127.0.0.1"
        let targetString = "http://\(host):\(snap.activePort)/live.m3u8"
        guard !isPlayerAttached || streamURLString != targetString else {
            if player.timeControlStatus == .paused {
                player.play()
            }
            return
        }

        guard let url = URL(string: targetString) else { return }
        streamURLString = targetString

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = max(0.35, config.segmentDurationSeconds * 2.0)
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true

        kvoItemStatusToken?.invalidate()
        kvoItemStatusToken = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                Task { @MainActor [weak self] in
                    self?.errorMessage = item.error?.localizedDescription ?? "انقطع البث المحلي"
                    self?.triggerAutoReconnectIfEligible()
                }
            }
        }

        player.replaceCurrentItem(with: item)
        player.isMuted = !isAirPlayActive
        waitingSince = nil
        player.play()
        isPlayerAttached = true
        errorMessage = nil
    }

    func reconnectPlayer() {
        detachPlayer()
        if let snap = status, snap.isStreaming, config.hlsEnabled,
           snap.segmentsGenerated >= CropConfiguration.minimumHLSSegments {
            attachPlayerIfNeeded(using: snap)
        }
    }

    private func detachPlayer() {
        kvoItemStatusToken?.invalidate()
        kvoItemStatusToken = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlayerAttached = false
        streamURLString = nil
    }

    func applyPresetTopBand() {
        config.normalizedX = 0.0
        config.normalizedWidth = 1.0
        config.normalizedY = 0.16
    }

    func applyPresetCenterBand() {
        config.normalizedX = 0.0
        config.normalizedWidth = 1.0
        config.normalizedY = 0.5
    }

    func applyPresetBottomBand() {
        config.normalizedX = 0.0
        config.normalizedWidth = 1.0
        config.normalizedY = 0.96
    }
}
