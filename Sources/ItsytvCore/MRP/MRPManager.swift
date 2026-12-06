import Foundation
#if canImport(Darwin)
import Observation
#endif

private let log = CoreLog(category: "MRP")

/// Orchestrates the MRP protocol lifecycle: connect via AirPlay tunnel, subscribe
/// to now-playing updates, and send media commands.
///
/// Transport encryption is handled by AirPlayMRPTunnel at the AirPlay layer.
/// MRP-level pair-verify is NOT needed when tunneled over AirPlay (pyatv confirms
/// the MRP service has no credentials in this case).
#if canImport(Darwin)
@Observable
#endif
public final class MRPManager {
    public var nowPlaying: NowPlayingState?
    public var supportedCommands: Set<MediaCommand> = []
    /// Preferred skip intervals per command, as reported by the active app.
    public var preferredSkipIntervals: [MediaCommand: Double] = [:]
    public var activeAppBundleID: String?
    public private(set) var activeAppName: String?
    public var onDisconnect: ((Error?) -> Void)?
    public var onStandby: (() -> Void)?
    public var onReady: (() -> Void)?
    public var onKeyboardFocusChange: ((Bool) -> Void)?
    public var isConnected: Bool { tunnel != nil }
    public private(set) var isReady = false

    private var tunnel: AirPlayMRPTunnel?
    private var clientID = UUID().uuidString

    /// Pending response handlers keyed by identifier string
    private var pendingResponses: [String: (MRP_ProtocolMessage?) -> Void] = [:]
    private let responseLock = NSLock()

    private struct Player: Hashable {
        let client: String
        let identifier: String

        init(_ path: MRP_PlayerPath) {
            client = path.client.bundleIdentifier
            identifier = path.player.identifier.isEmpty ? "MediaRemote-DefaultPlayer" : path.player.identifier
        }
    }

    private struct Playback {
        var path = MRP_PlayerPath()
        var state: MRP_PlaybackState.Enum?
        var item: MRP_ContentItem?
        var info = MRP_NowPlayingInfo()
        var commands: [MRP_CommandInfo] = []
        var location: UInt32 = 0
        var updatedAt = Date()

        var title: String {
            let itemTitle = item?.metadata.title ?? ""
            return itemTitle.isEmpty ? info.title : itemTitle
        }
    }

    private var players: [Player: Playback] = [:]
    private var activePlayer: Player?
    private var activeClient: String?
    private var hasActiveSelection = false
    private var hasSelectedPlayer = false
    private var clientNames: [String: String] = [:]
    private var requestedArtwork: String?
    private var artworkRequestPending = false
    public private(set) var homePodOutputs: [String] = []
    public var onDisplayPower: ((Bool) -> Void)?

    public init() {}

    // MARK: - Connection lifecycle

    public func connect(host: String, port: UInt16, credentials: HAPCredentials?) {
        log.info("MRP connect: \(host):\(port)")
        disconnect()

        if let credentials { clientID = credentials.clientID }

        let tunnel = AirPlayMRPTunnel()
        self.tunnel = tunnel

        tunnel.onDisconnect = { [weak self, weak tunnel] error in
            if let error {
                log.error("MRP disconnected: \(error.localizedDescription)")
            } else {
                log.info("MRP disconnected")
            }
            DispatchQueue.main.async {
                guard let self, let tunnel, self.tunnel === tunnel else { return }
                self.disconnect()
                self.onDisconnect?(error)
            }
        }

        tunnel.onMessage = { [weak self] message in
            self?.handleMessage(message)
        }

        tunnel.onReady = { [weak self] in
            log.info("MRP tunnel ready")
            self?.startMRPSession()
        }

        tunnel.connect(host: host, port: port, credentials: credentials)
    }

    public func disconnect() {
        tunnel?.onDisconnect = nil
        tunnel?.disconnect()
        tunnel = nil
        isReady = false
        responseLock.lock()
        pendingResponses.removeAll()
        responseLock.unlock()
        players = [:]
        activePlayer = nil
        activeClient = nil
        hasActiveSelection = false
        hasSelectedPlayer = false
        clientNames = [:]
        requestedArtwork = nil
        artworkRequestPending = false
        homePodOutputs = []
        nowPlaying = nil
        supportedCommands = []
        preferredSkipIntervals = [:]
        activeAppBundleID = nil
        activeAppName = nil
    }

    // MARK: - Media commands

    public func sendCommand(_ command: MediaCommand) {
        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = command.mrpCommand
        if let activePlayer, let path = players[activePlayer]?.path, path.hasClient {
            sendCmd.playerPath = path
        }

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        tunnel?.send(message)
    }

    /// Send a skip command with a time interval in seconds.
    public func sendSkip(_ command: MediaCommand, interval: Float = 15) {
        var options = MRP_CommandOptions()
        options.skipInterval = interval

        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = command.mrpCommand
        if let activePlayer, let path = players[activePlayer]?.path, path.hasClient {
            sendCmd.playerPath = path
        }
        sendCmd.options = options

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        tunnel?.send(message)
    }

    /// Send a raw HID event (usage page + usage code + down/up).
    ///
    /// This is used for hardware-level key events like mute that are not
    /// part of the media command set. The binary format matches what pyatv
    /// sends via `SEND_HID_EVENT_MESSAGE`.
    public func sendHidEvent(usagePage: UInt16, usage: UInt16, down: Bool) {
        guard tunnel != nil else {
            log.error("sendHidEvent: no MRP tunnel")
            return
        }

        // Hardcoded mach AbsoluteTime (device does not care about the value)
        let absTime = Data([0x43, 0x89, 0x22, 0xcf, 0x08, 0x02, 0x00, 0x00])

        // Binary layout must exactly match pyatv's send_hid_event format (35 bytes)
        let padding = Data([
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00
        ])

        var payload = Data()
        payload.append(UInt8(usagePage >> 8))
        payload.append(UInt8(usagePage & 0xFF))
        payload.append(UInt8(usage >> 8))
        payload.append(UInt8(usage & 0xFF))
        payload.append(UInt8(0x00))
        payload.append(UInt8(down ? 0x01 : 0x00))

        let trailer = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])

        let eventData = absTime + padding + payload + trailer
        log.error("sendHidEvent: page=\(usagePage) usage=\(usage) down=\(down) bytes=\(eventData.count) hex=\(eventData.map { String(format: "%02x", $0) }.joined())")

        var event = MRP_SendHIDEventMessage()
        event.hidEventData = eventData

        var message = MRP_ProtocolMessage()
        message.type = .sendHidEventMessage
        message.uniqueIdentifier = UUID().uuidString.uppercased()
        message.MRP_sendHIDEventMessage = event

        tunnel?.send(message)
    }

    /// Toggle mute on/off via HDMI-CEC.
    ///
    /// Sends USB HID Consumer usage page (0x0C) mute key (0xE2),
    /// followed by a GENERIC_MESSAGE flush to reset protocol state.
    /// Without the flush, subsequent button presses can break.
    public func toggleMute() {
        log.error("toggleMute called, tunnel connected: \(tunnel != nil)")
        sendHidEvent(usagePage: 0x000C, usage: 0x00E2, down: true)
        sendHidEvent(usagePage: 0x000C, usage: 0x00E2, down: false)

        // Flush: send a GENERIC_MESSAGE and wait for response.
        // This prevents protocol state corruption after HID events.
        var flush = MRP_ProtocolMessage()
        flush.type = .genericMessage
        sendAndReceive(&flush) { _ in
            log.error("toggleMute flush complete")
        }
    }

    /// Set volume directly (0.0 = muted, 1.0 = max).
    public func setVolume(_ level: Float) {
        var vol = MRP_SetVolumeMessage()
        vol.volume = level

        var message = MRP_ProtocolMessage()
        message.type = .setVolumeMessage
        message.MRP_setVolumeMessage = vol

        let connected = self.tunnel != nil
        log.info("MRP setVolume: \(level), tunnel: \(connected), hasExt: \(message.hasMRP_setVolumeMessage)")
        tunnel?.send(message)
    }

    /// Re-request the playback queue to get fresh elapsed time (e.g. after returning from background).
    public func refreshNowPlaying() {
        guard tunnel != nil else { return }
        sendPlaybackQueueRequest()
    }

    public func seekToPosition(_ position: Double) {
        var options = MRP_CommandOptions()
        options.playbackPosition = position

        var sendCmd = MRP_SendCommandMessage()
        sendCmd.command = .seekToPlaybackPosition
        sendCmd.options = options

        var message = MRP_ProtocolMessage()
        message.type = .sendCommandMessage
        message.MRP_sendCommandMessage = sendCmd

        tunnel?.send(message)
    }

    // MARK: - Send and receive

    /// Send a message and wait for a response matched by identifier.
    /// If no response arrives within 5 seconds, the handler fires with nil.
    private func sendAndReceive(
        _ message: inout MRP_ProtocolMessage,
        completion: @escaping (MRP_ProtocolMessage?) -> Void
    ) {
        let identifier = UUID().uuidString.uppercased()
        message.identifier = identifier

        responseLock.lock()
        pendingResponses[identifier] = { response in
            completion(response)
        }
        responseLock.unlock()

        let typeDesc = String(describing: message.type)
        log.info("MRP send: \(typeDesc)")
        tunnel?.send(message)

        // Timeout after 5 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.responseLock.lock()
            let handler = self.pendingResponses.removeValue(forKey: identifier)
            self.responseLock.unlock()
            if let handler {
                log.warning("MRP timeout: \(typeDesc)")
                handler(nil)
            }
        }
    }

    private func sendFire(_ message: MRP_ProtocolMessage) {
        tunnel?.send(message)
    }

    // MARK: - Message handling

    func handleMessage(_ message: MRP_ProtocolMessage) {
        guard message.hasType else { return }
        let type = message.type

        if (type == .deviceInfoMessage || type == .deviceInfoUpdateMessage), message.hasMRP_deviceInfoMessage {
            let info = message.MRP_deviceInfoMessage
            let devices = info.groupedDevices + info.clusteredDevices
            homePodOutputs = Array(Set(devices.filter {
                $0.modelID.hasPrefix("AudioAccessory") || $0.localizedModelName.hasPrefix("HomePod")
            }.map(\.name).filter { !$0.isEmpty })).sorted()
            if info.hasLogicalDeviceCount { onDisplayPower?(info.logicalDeviceCount > 0) }
        }

        // Check for pending response handler by identifier
        if message.hasIdentifier {
            let id = message.identifier
            responseLock.lock()
            let handler = pendingResponses.removeValue(forKey: id)
            responseLock.unlock()
            if let handler {
                handler(message)
                return
            }
        }

        switch type {
        case .setConnectionStateMessage where message.errorCode == 115:
            // tvOS explicitly announced standby. Stop AirPlay feedback so
            // this session cannot keep waking the device.
            disconnect()
            onStandby?()
        case .setStateMessage:
            handleSetState(message)
        case .updateContentItemMessage:
            if message.hasMRP_updateContentItemMessage { handleUpdateContentItem(message.MRP_updateContentItemMessage) }
        case .setNowPlayingClientMessage where message.hasMRP_setNowPlayingClientMessage:
            let clientInfo = message.MRP_setNowPlayingClientMessage.client
            let client = clientInfo.bundleIdentifier
            rememberClient(clientInfo)
            if !hasActiveSelection || activeClient != client || activePlayer == nil || client.isEmpty {
                hasActiveSelection = true
                hasSelectedPlayer = false
                activeClient = client.isEmpty ? nil : client
                select(client.isEmpty ? nil : Player(defaultPath(client)))
            } else {
                publishPlayback()
            }
        case .setNowPlayingPlayerMessage where message.hasMRP_setNowPlayingPlayerMessage:
            var path = message.MRP_setNowPlayingPlayerMessage.playerPath
            hasActiveSelection = true
            hasSelectedPlayer = path.hasPlayer
            if !path.hasClient, path.hasPlayer, let activeClient {
                path.client.bundleIdentifier = activeClient
            }
            rememberClient(path.client)
            activeClient = path.client.bundleIdentifier.isEmpty ? nil : path.client.bundleIdentifier
            select(activeClient == nil ? nil : Player(path))
        case .removeClientMessage where message.hasMRP_removeClientMessage:
            let client = message.MRP_removeClientMessage.client.bundleIdentifier
            players = players.filter { $0.key.client != client }
            clientNames.removeValue(forKey: client)
            if activeClient == client || activePlayer?.client == client {
                hasActiveSelection = true
                activeClient = nil
                select(nil)
            }
        case .removePlayerMessage where message.hasMRP_removePlayerMessage:
            let key = Player(message.MRP_removePlayerMessage.playerPath)
            players.removeValue(forKey: key)
            if activePlayer == key {
                hasActiveSelection = true
                hasSelectedPlayer = true
                select(nil)
            }
        default:
            break
        }
    }

    // MARK: - Session initialization

    private func startMRPSession() {
        sendDeviceInfo { [weak self] _ in
            self?.sendSetConnectionState()
            self?.sendClientUpdatesConfig { _ in
                self?.sendPlaybackQueueRequest()
                self?.tunnel?.startHeartbeat()
                log.info("MRP session initialized")
                self?.isReady = true
                self?.onReady?()
            }
        }
    }

    // MARK: - Device info

    private func sendDeviceInfo(completion: @escaping (MRP_ProtocolMessage?) -> Void) {
        var deviceInfo = MRP_DeviceInfoMessage()
        deviceInfo.uniqueIdentifier = clientID
        deviceInfo.name = "itsytv"
        deviceInfo.localizedModelName = "iPhone"
        deviceInfo.applicationBundleIdentifier = "com.apple.TVRemote"
        deviceInfo.applicationBundleVersion = "344.28"
        deviceInfo.protocolVersion = 1
        deviceInfo.lastSupportedMessageType = 108
        deviceInfo.supportsSystemPairing = true
        deviceInfo.allowsPairing = true
        deviceInfo.supportsAcl = true
        deviceInfo.supportsSharedQueue = true
        deviceInfo.supportsExtendedMotion = true
        deviceInfo.sharedQueueVersion = 2
        deviceInfo.systemMediaApplication = "com.apple.TVMusic"
        deviceInfo.deviceClass = .iPhone
        deviceInfo.logicalDeviceCount = 1

        var msg = MRP_ProtocolMessage()
        msg.type = .deviceInfoMessage
        msg.MRP_deviceInfoMessage = deviceInfo

        sendAndReceive(&msg, completion: completion)
    }

    // MARK: - Set connection state

    private func sendSetConnectionState() {
        var connState = MRP_SetConnectionStateMessage()
        connState.state = .connected

        var msg = MRP_ProtocolMessage()
        msg.type = .setConnectionStateMessage
        msg.MRP_setConnectionStateMessage = connState

        sendFire(msg)
    }

    // MARK: - Client updates config

    private func sendClientUpdatesConfig(completion: @escaping (MRP_ProtocolMessage?) -> Void) {
        var config = MRP_ClientUpdatesConfigMessage()
        config.artworkUpdates = true
        config.nowPlayingUpdates = true
        config.volumeUpdates = true
        config.keyboardUpdates = true
        config.outputDeviceUpdates = true

        var msg = MRP_ProtocolMessage()
        msg.type = .clientUpdatesConfigMessage
        msg.MRP_clientUpdatesConfigMessage = config

        sendAndReceive(&msg, completion: completion)
    }

    // MARK: - Now playing updates

    private func defaultPath(_ client: String) -> MRP_PlayerPath {
        var path = MRP_PlayerPath()
        path.client.bundleIdentifier = client
        return path
    }

    private func select(_ player: Player?) {
        if activePlayer != player { requestedArtwork = nil }
        activePlayer = player
        publishPlayback()
    }

    private func handleSetState(_ message: MRP_ProtocolMessage) {
        guard message.hasMRP_setStateMessage else { return }
        let incoming = message.MRP_setStateMessage
        let key: Player
        if incoming.hasPlayerPath {
            key = Player(incoming.playerPath)
        } else if let activePlayer {
            key = activePlayer
        } else if !hasActiveSelection {
            key = Player(MRP_PlayerPath())
        } else {
            return
        }
        var playback = players[key] ?? Playback()
        let previousTitle = playback.title
        if incoming.hasPlayerPath {
            playback.path = incoming.playerPath
            rememberClient(incoming.playerPath.client)
        }
        if incoming.hasSupportedCommands { playback.commands = incoming.supportedCommands.supportedCommands }
        if incoming.hasNowPlayingInfo {
            let info = incoming.nowPlayingInfo
            if (info.hasUniqueIdentifier && playback.info.hasUniqueIdentifier && info.uniqueIdentifier != playback.info.uniqueIdentifier)
                || (info.hasTitle && !previousTitle.isEmpty && info.title != previousTitle) {
                playback.info = info
                playback.item = nil
            } else if let bytes = try? info.serializedBytes() as [UInt8] {
                try? playback.info.merge(serializedBytes: bytes)
            }
        }
        if incoming.hasPlaybackQueue {
            let queue = incoming.playbackQueue
            playback.location = queue.location
            let index = Int(queue.location)
            let received = index < queue.contentItems.count ? queue.contentItems[index]
                : (queue.contentItems.count == 1 ? queue.contentItems.first : nil)
            if let received, var existing = playback.item, existing.hasIdentifier,
               received.identifier == existing.identifier,
               !received.metadata.hasTitle || received.metadata.title == previousTitle,
               let bytes = try? received.serializedBytes() as [UInt8] {
                try? existing.merge(serializedBytes: bytes)
                playback.item = existing
            } else {
                playback.item = received
            }
            if playback.item == nil || (!previousTitle.isEmpty && playback.title != previousTitle && !incoming.hasNowPlayingInfo) {
                playback.info = MRP_NowPlayingInfo()
            }
        }
        if incoming.hasPlaybackState {
            if incoming.playbackState != playback.state, activePlayer == key,
               !incoming.hasPlaybackQueue, !incoming.nowPlayingInfo.hasElapsedTime,
               let previous = nowPlaying, previous.elapsedTime != nil {
                let elapsed = previous.currentPosition
                if playback.item != nil {
                    playback.item?.metadata.elapsedTime = elapsed
                    playback.item?.metadata.elapsedTimeTimestamp = Date().timeIntervalSinceReferenceDate
                } else {
                    playback.info.elapsedTime = elapsed
                    playback.info.timestamp = Date().timeIntervalSinceReferenceDate
                }
            }
            playback.state = incoming.playbackState
            if incoming.playbackState == .stopped {
                playback.item = nil
                playback.info = MRP_NowPlayingInfo()
            }
        }
        if incoming.hasPlaybackState || incoming.hasNowPlayingInfo || incoming.hasPlaybackQueue {
            playback.updatedAt = Date()
        }
        players[key] = playback
        let replacesFallback = playback.state == .playing
            && (players[activePlayer ?? key]?.state != .playing || (activePlayer?.client == "" && !key.client.isEmpty))
        if !hasActiveSelection, activePlayer == nil || replacesFallback {
            select(key)
        } else if activePlayer == key {
            publishPlayback()
        } else if !hasSelectedPlayer, activeClient == key.client,
                  (playback.state == .playing || playback.path.player.isDefaultPlayer),
                  players[activePlayer ?? key]?.state != .playing {
            select(key)
        }
    }

    private func handleUpdateContentItem(_ update: MRP_UpdateContentItemMessage) {
        guard let key = update.hasPlayerPath ? Player(update.playerPath) : activePlayer,
              var playback = players[key], var item = playback.item, item.hasIdentifier,
              let patch = update.contentItems.first(where: { $0.hasIdentifier && $0.identifier == item.identifier }),
              let bytes = try? patch.serializedBytes() as [UInt8] else { return }
        if patch.metadata.hasTitle && patch.metadata.title != playback.title {
            playback.info = MRP_NowPlayingInfo()
            item = patch
        } else {
            try? item.merge(serializedBytes: bytes)
        }
        playback.item = item
        if patch.metadata.hasElapsedTime { playback.updatedAt = Date() }
        players[key] = playback
        if activePlayer == key { publishPlayback() }
    }

    private func sendPlaybackQueueRequest() {
        guard tunnel != nil, !artworkRequestPending else { return }
        let key = activePlayer
        let playback = key.flatMap { players[$0] }
        var request = MRP_PlaybackQueueRequestMessage()
        request.location = Int32(clamping: playback?.location ?? 0)
        request.length = 1
        request.includeMetadata = true
        request.artworkWidth = 600
        request.artworkHeight = 600
        request.returnContentItemAssetsInUserCompletion = true
        if let playback, playback.path.hasClient { request.playerPath = playback.path }

        var msg = MRP_ProtocolMessage()
        msg.type = .playbackQueueRequestMessage
        msg.MRP_playbackQueueRequestMessage = request
        artworkRequestPending = true
        sendAndReceive(&msg) { [weak self] response in
            guard let self else { return }
            self.artworkRequestPending = false
            guard let response else { self.publishPlayback(); return }
            if let key {
                if self.activePlayer == key, let playback {
                    self.mergeMetadataReply(response, expectedTitle: playback.title,
                                            expectedItemIdentifier: playback.item?.identifier)
                }
            } else if self.activePlayer == nil, !self.hasActiveSelection, response.hasMRP_setStateMessage {
                self.handleSetState(response)
            }
            self.publishPlayback()
        }
    }

    /// Enrich the item that was active when the identified queue request was sent.
    func mergeMetadataReply(_ response: MRP_ProtocolMessage, expectedTitle: String, expectedItemIdentifier: String?) {
        guard let key = activePlayer, var current = players[key], current.state != .stopped,
              current.state != .interrupted, current.title == expectedTitle,
              current.item?.identifier == expectedItemIdentifier else { return }
        let state = response.MRP_setStateMessage
        guard !state.hasPlayerPath || Player(state.playerPath) == key else { return }
        var item = current.item ?? MRP_ContentItem()
        let info = state.nowPlayingInfo
        guard expectedTitle.isEmpty || !info.hasTitle || info.title.isEmpty || info.title == expectedTitle else { return }

        let queue = state.hasPlaybackQueue ? state.playbackQueue : response.MRP_playbackQueueMessage
        let items = queue.contentItems
        let received = items.first { candidate in
            if !expectedTitle.isEmpty && candidate.metadata.hasTitle && !candidate.metadata.title.isEmpty
                && candidate.metadata.title != expectedTitle { return false }
            if let expectedItemIdentifier, !expectedItemIdentifier.isEmpty, candidate.hasIdentifier {
                return candidate.identifier == expectedItemIdentifier
            }
            if !expectedTitle.isEmpty && candidate.metadata.title == expectedTitle { return true }
            return items.count == 1 && (!queue.hasLocation || queue.location == current.location)
        }
        if items.isEmpty || received != nil || (!expectedTitle.isEmpty && info.title == expectedTitle) {
            if expectedTitle.isEmpty && info.hasTitle { current.info.title = info.title }
            if current.info.artist.isEmpty && info.hasArtist { current.info.artist = info.artist }
            if current.info.album.isEmpty && info.hasAlbum { current.info.album = info.album }
            if !current.info.hasIsMusicApp && info.hasIsMusicApp { current.info.isMusicApp = info.isMusicApp }
        }
        if let received {
            let metadata = received.metadata
            if expectedTitle.isEmpty && metadata.hasTitle { item.metadata.title = metadata.title }
            if item.metadata.trackArtistName.isEmpty && metadata.hasTrackArtistName {
                item.metadata.trackArtistName = metadata.trackArtistName
            }
            if item.metadata.albumArtistName.isEmpty && metadata.hasAlbumArtistName {
                item.metadata.albumArtistName = metadata.albumArtistName
            }
            if item.metadata.albumName.isEmpty && metadata.hasAlbumName { item.metadata.albumName = metadata.albumName }
            if !item.metadata.hasMediaType && metadata.hasMediaType { item.metadata.mediaType = metadata.mediaType }
            if item.metadata.artworkURL.isEmpty && metadata.hasArtworkURL { item.metadata.artworkURL = metadata.artworkURL }
            if item.metadata.artworkIdentifier.isEmpty && metadata.hasArtworkIdentifier {
                item.metadata.artworkIdentifier = metadata.artworkIdentifier
            }
            if item.artworkData.isEmpty && received.hasArtworkData { item.artworkData = received.artworkData }
        }
        if item.artworkData.isEmpty && response.hasMRP_setArtworkMessage {
            item.artworkData = response.MRP_setArtworkMessage.jpegData
        }
        if current.item != nil || received != nil || item.hasArtworkData {
            if !item.hasIdentifier, let expectedItemIdentifier { item.identifier = expectedItemIdentifier }
            current.item = item
        }
        players[key] = current
        publishPlayback()
    }

    private func rememberClient(_ client: MRP_NowPlayingClient) {
        if !client.bundleIdentifier.isEmpty && !client.displayName.isEmpty {
            clientNames[client.bundleIdentifier] = client.displayName
        }
    }

    private func publishPlayback() {
        let playback = activePlayer.flatMap { players[$0] }
        activeAppBundleID = activeClient ?? activePlayer.map(\.client).flatMap { $0.isEmpty ? nil : $0 }
        activeAppName = activeAppBundleID.flatMap { clientNames[$0] }
        let commands = playback?.commands.filter { (!$0.hasEnabled || $0.enabled) && $0.hasCommand } ?? []
        supportedCommands = Set(commands.compactMap { MediaCommand($0.command) })
        preferredSkipIntervals = [:]
        for info in commands {
            if let command = MediaCommand(info.command), let interval = info.preferredIntervals.first {
                preferredSkipIntervals[command] = interval
            }
        }
        guard let playback, playback.state != .stopped, playback.state != .interrupted else {
            nowPlaying = nil
            return
        }
        let item = playback.item
        let meta = item?.metadata ?? MRP_ContentItemMetadata()
        let info = playback.info
        let artist = [meta.trackArtistName, info.artist, meta.albumArtistName, meta.subtitle].first { !$0.isEmpty }
        let album = [meta.albumName, info.album].first { !$0.isEmpty }
        let isPlaying = playback.state == .playing
        guard !playback.title.isEmpty || artist != nil || album != nil || isPlaying else {
            nowPlaying = nil
            return
        }
        let reportedRate = meta.hasPlaybackRate ? meta.playbackRate : (info.hasPlaybackRate ? info.playbackRate : 0)
        let rate: Float = isPlaying ? (reportedRate > 0 && reportedRate.isFinite ? reportedRate : 1)
            : (playback.state == nil && reportedRate.isFinite ? max(0, reportedRate) : 0)
        let timestamp = meta.hasElapsedTimeTimestamp ? meta.elapsedTimeTimestamp : info.timestamp
        let url = [meta.artworkIdentifier, meta.artworkURL].first { candidate in
            guard let url = URLComponents(string: candidate) else { return false }
            return url.scheme == "https" && url.host?.lowercased().hasSuffix(".mzstatic.com") == true
        }
        nowPlaying = NowPlayingState(
            title: playback.title.isEmpty ? nil : playback.title,
            artist: artist, album: album,
            duration: meta.hasDuration ? meta.duration : (info.hasDuration ? info.duration : nil),
            elapsedTime: meta.hasElapsedTime ? meta.elapsedTime : (info.hasElapsedTime ? info.elapsedTime : nil),
            playbackRate: rate,
            timestamp: timestamp.isFinite && timestamp > 0 ? Date(timeIntervalSinceReferenceDate: timestamp) : playback.updatedAt,
            artworkData: item.flatMap { $0.artworkData.isEmpty ? nil : $0.artworkData }, artworkURL: url,
            mediaType: meta.mediaType == 2 ? "video" : (meta.mediaType == 1 || info.isMusicApp ? "music" : nil)
        )
        let artworkRequest = "\(item?.identifier ?? "")|\(playback.title)|\(playback.location)|\(meta.artworkIdentifier)"
        if tunnel != nil, !artworkRequestPending, requestedArtwork != artworkRequest,
           nowPlaying?.artworkData == nil || artist == nil || album == nil {
            requestedArtwork = artworkRequest
            sendPlaybackQueueRequest()
        }
    }
}
