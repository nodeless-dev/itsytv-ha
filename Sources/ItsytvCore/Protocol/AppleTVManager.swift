import Foundation
#if canImport(Darwin)
import Observation
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private let log = CoreLog(category: "Manager")

enum TouchMotionProfile {
    static let touchpadSize: Double = 1000
    static let center: Double = touchpadSize / 2
    static let defaultReferenceSize = CGSize(width: 200, height: 200)
    static let sampleInterval: TimeInterval = 1.0 / 60.0
    static let inertiaProjectionTime: CGFloat = 0.075
    static let inertiaMaxDistanceRatio: CGFloat = 0.9
    static let inertiaMinimumVelocity: CGFloat = 120
    static let inertiaSteps = 8

    static func sanitizeReferenceSize(_ referenceSize: CGSize) -> CGSize {
        CGSize(
            width: referenceSize.width > 0 ? referenceSize.width : defaultReferenceSize.width,
            height: referenceSize.height > 0 ? referenceSize.height : defaultReferenceSize.height
        )
    }

    static func virtualDelta(for pointDelta: CGPoint, referenceSize: CGSize) -> CGPoint {
        let reference = sanitizeReferenceSize(referenceSize)
        return CGPoint(
            x: pointDelta.x * CGFloat(touchpadSize) / reference.width,
            y: pointDelta.y * CGFloat(touchpadSize) / reference.height
        )
    }

    static func inertiaVirtualDeltas(for velocity: CGPoint, referenceSize: CGSize) -> [CGPoint] {
        guard hypot(velocity.x, velocity.y) >= inertiaMinimumVelocity else { return [] }

        let reference = sanitizeReferenceSize(referenceSize)
        let projectedPointDelta = CGPoint(
            x: clamp(
                velocity.x * inertiaProjectionTime,
                min: -reference.width * inertiaMaxDistanceRatio,
                max: reference.width * inertiaMaxDistanceRatio
            ),
            y: clamp(
                velocity.y * inertiaProjectionTime,
                min: -reference.height * inertiaMaxDistanceRatio,
                max: reference.height * inertiaMaxDistanceRatio
            )
        )

        var previous = CGPoint.zero
        var deltas: [CGPoint] = []
        deltas.reserveCapacity(inertiaSteps)

        for step in 1...inertiaSteps {
            let progress = CGFloat(step) / CGFloat(inertiaSteps)
            let eased = 1 - (1 - progress) * (1 - progress)
            let current = CGPoint(
                x: projectedPointDelta.x * eased,
                y: projectedPointDelta.y * eased
            )
            deltas.append(
                virtualDelta(
                    for: CGPoint(x: current.x - previous.x, y: current.y - previous.y),
                    referenceSize: reference
                )
            )
            previous = current
        }

        return deltas
    }

    private static func clamp(_ value: CGFloat, min minValue: CGFloat, max maxValue: CGFloat) -> CGFloat {
        Swift.max(minValue, Swift.min(maxValue, value))
    }
}

/// Orchestrates the full lifecycle of connecting to an Apple TV:
/// discovery -> pair-setup (if needed) -> pair-verify -> encrypted commands.
#if canImport(Darwin)
@Observable
#endif
public final class AppleTVManager {
    /// Use an app-group `UserDefaults` instance when the app and widget extension
    /// need to share the last connected device across processes.
    public static func configurePersistence(userDefaults: UserDefaults) {
        LastConnectedDeviceStorage.userDefaults = userDefaults
    }

    public var connectionStatus: ConnectionStatus = .disconnected
    public var discoveredDevices: [AppleTVDevice] = []
    public var connectedDeviceName: String?
    /// Apple TV `tvOS` version reported in the `_systemInfo` reply (e.g. "26.5.0").
    /// `nil` until the handshake completes. Drives empty-state messaging in
    /// the apps grid since tvOS 26.5 beta silently drops the app-list fetch.
    public var osVersion: String?
    public var isScanning = false
    public var installedApps: [(bundleID: String, name: String)] = []
    public enum PowerState: String {
        case unknown, asleep, awake
    }

    public private(set) var power = PowerState.unknown
    public private(set) var volume: Double?
    public private(set) var companionMediaCommands: Set<MediaCommand> = []
    public var keyboardFocused = false
    public var mrpManager = MRPManager()
    public var keyboardBlinkButton: CompanionButton = .select
    public var keyboardBlinkCounter = 0
    public var keyboardToggleCounter = 0
    public func triggerKeyboardBlink(_ button: CompanionButton) {
        keyboardBlinkButton = button
        keyboardBlinkCounter &+= 1
    }

    public var connectedDeviceID: String? { connectedDevice?.id }

    private var connection: CompanionConnection?
    private var pairSetup: PairSetup?
    private var partialCredentials: HAPCredentials?
    private var currentCredentials: HAPCredentials?
    private var connectedDevice: AppleTVDevice?

    /// Text input session state — kept alive while connected.
    private var textInputSessionUUID: Data?
    private var sentText = ""
    private var pendingCompanionCommands: [() -> Void] = []
    private var mrpRetryCount = 0
    private static let maxMRPRetries = 3
    private var isReconnecting = false
    private var companionRetryCount = 0
    private static let maxCompanionRetries = 3

    public struct ManagedSession {
        public struct AirPlayEndpoint {
            let host: String
            let port: UInt16
            let credentials: HAPCredentials

            public init(host: String, port: UInt16, credentials: HAPCredentials) {
                self.host = host
                self.port = port
                self.credentials = credentials
            }
        }

        let companionCredentials: HAPCredentials?
        let airPlay: AirPlayEndpoint?
        let onPairingComplete: (HAPCredentials) -> Void

        public init(
            companionCredentials: HAPCredentials?,
            airPlay: AirPlayEndpoint?,
            onPairingComplete: @escaping (HAPCredentials) -> Void
        ) {
            self.companionCredentials = companionCredentials
            self.airPlay = airPlay
            self.onPairingComplete = onPairingComplete
        }
    }

    private let managedSession: ManagedSession?
    private var managedAirPlayEndpoint: ManagedSession.AirPlayEndpoint?
    private var pairedCredentials: HAPCredentials?

    public init(managedSession: ManagedSession) {
        self.managedSession = managedSession
        managedAirPlayEndpoint = managedSession.airPlay
    }

    /// Reopen only the metadata tunnel after Home Assistant rediscovers it.
    public func reopenManagedAirPlay(_ endpoint: ManagedSession.AirPlayEndpoint) {
        guard managedSession != nil, connectionStatus == .connected, power != .asleep else { return }
        managedAirPlayEndpoint = endpoint
        mrpManager.disconnect()
        startMRPViaTunnel()
    }

    #if canImport(Network)
    private let discovery = DeviceDiscovery()

    public init() {
        managedSession = nil
    }

    // MARK: - Discovery

    public func startScanning() {
        isScanning = true
        discovery.start { [weak self] devices in
            self?.discoveredDevices = devices
        }
    }

    public func refreshScanning() {
        discovery.refresh()
    }

    /// Returns all resolved Bonjour services (including filtered ones) for debugging.
    public func debugDiscoveryDump() -> [[String: Any]] {
        discovery.allResolvedServices()
    }

    public func stopScanning() {
        isScanning = false
        discovery.stop()
    }

    #endif

    // MARK: - Connection

    public func connect(to device: AppleTVDevice) {
        connect(to: device, preservingPendingCommands: false)
    }

    #if canImport(Network)
    @discardableResult
    public func connectToLastConnectedDevice() -> Bool {
        guard let device = LastConnectedDeviceStorage.load() else { return false }
        connect(to: device, preservingPendingCommands: false)
        return true
    }

    /// Device ID of the most recently connected Apple TV (persisted across
    /// launches), or `nil` if none has ever connected.
    public var lastConnectedDeviceID: String? {
        LastConnectedDeviceStorage.load()?.id
    }

    #endif

    private func connect(
        to device: AppleTVDevice,
        preservingPendingCommands: Bool,
        credentials: HAPCredentials? = nil
    ) {
        disconnect(clearPendingCommands: !preservingPendingCommands)
        connectionStatus = .connecting
        self.connectedDevice = device
        self.connectedDeviceName = device.name
        if managedSession == nil { LastConnectedDeviceStorage.save(device) }

        let conn = CompanionConnection()
        self.connection = conn

        conn.onDisconnect = { [weak self, weak conn] error in
            DispatchQueue.main.async {
                guard let self, let conn, self.connection === conn else { return }
                if self.managedSession != nil {
                    conn.disconnect()
                    self.connection = nil
                    self.textInputSessionUUID = nil
                    self.keyboardFocused = false
                    self.connectionStatus = error.map { .error($0.localizedDescription) } ?? .disconnected
                    return
                }
                // Once connected or mid-verify after pairing, the companion link
                // closing is expected — MRP runs over the AirPlay tunnel.
                if self.connectionStatus == .connected || self.currentCredentials != nil {
                    log.info("Companion link closed while session active — reconnecting")
                    self.connection?.stopKeepAlive()
                    self.connection?.stopTextInput()
                    self.connection = nil
                    self.textInputSessionUUID = nil
                    self.sentText = ""
                    self.reconnectCompanion()
                    return
                }
                if let error {
                    self.connectionStatus = .error(error.localizedDescription)
                } else {
                    self.connectionStatus = .disconnected
                }
                self.connectedDeviceName = nil
                self.connectedDevice = nil
            }
        }

        conn.onFrame = { [weak self] frame in
            self?.handleFrame(frame)
        }

        conn.onLocalNetworkDenied = { [weak self] in
            DispatchQueue.main.async {
                self?.connectionStatus = .localNetworkDenied
            }
        }

        let startSession: () -> Void
        if let credentials = credentials ?? loadCredentials(for: device.id) {
            // Already paired — do pair-verify when connection is ready
            self.currentCredentials = credentials
            startSession = { [weak self] in
                self?.startPairVerify(credentials: credentials)
            }
        } else {
            // Need to pair first. The status stays `.connecting` until the Apple TV answers M1
            // (M2, when it shows the PIN) – a PIN prompt before that could wait forever.
            startSession = { [weak self] in
                guard let self, let conn = self.connection else { return }
                let setup = PairSetup()
                self.pairSetup = setup
                let m1Frame = setup.startPairing()
                conn.send(frame: m1Frame)
            }
        }

        conn.onConnect = { [weak self] in
            // Ready after a local network denial means the user allowed access in the meantime.
            DispatchQueue.main.async {
                if self?.connectionStatus == .localNetworkDenied {
                    self?.connectionStatus = .connecting
                }
            }
            startSession()
        }
        open(conn, to: device)
    }

    private func loadCredentials(for deviceID: String) -> HAPCredentials? {
        if let managedSession { return pairedCredentials ?? managedSession.companionCredentials }
        #if canImport(Security)
        return KeychainStorage.load(for: deviceID)
        #else
        return nil
        #endif
    }

    private func open(_ connection: CompanionConnection, to device: AppleTVDevice) {
        #if canImport(Network)
        if managedSession == nil {
            connection.connectToService(name: device.name)
            return
        }
        #endif
        connection.connect(host: device.host, port: device.port)
    }

    public func disconnect() {
        disconnect(clearPendingCommands: true)
    }

    private func disconnect(clearPendingCommands: Bool) {
        connection?.stopTextInput()
        mrpManager.disconnect()
        connection?.disconnect()
        connection = nil
        connectionStatus = .disconnected
        connectedDeviceName = nil
        connectedDevice = nil
        currentCredentials = nil
        pairSetup = nil
        partialCredentials = nil
        pendingM2 = nil
        pendingPairVerify = nil
        textInputSessionUUID = nil
        keyboardFocused = false
        power = .unknown
        volume = nil
        companionMediaCommands = []
        sentText = ""
        mrpRetryCount = 0
        companionRetryCount = 0
        isReconnecting = false
        installedApps = []
        osVersion = nil
        if clearPendingCommands {
            pendingCompanionCommands.removeAll()
        }
    }

    // MARK: - Pairing

    public func submitPIN(_ pin: String) {
        guard let pairSetup, let connection else { return }

        // We should have received M2 by now (stored in pendingM2)
        guard let m2 = pendingM2 else {
            connectionStatus = .error("No challenge received from Apple TV")
            return
        }

        do {
            let m3Frame = try pairSetup.processChallengeAndProve(m2Frame: m2, pin: pin)
            connection.send(frame: m3Frame)
        } catch {
            DispatchQueue.main.async {
                self.connectionStatus = .error(error.localizedDescription)
            }
        }
    }

    // MARK: - Commands

    /// Toggle mute on/off via MRP HID event.
    /// Works with soundbars/receivers connected via HDMI-CEC.
    public func toggleMute() {
        mrpManager.toggleMute()
    }

    public func pressButton(_ button: CompanionButton, action: InputAction = .click) {
        performOrQueueCompanionCommand { [weak self] in
            guard let self else { return }
            switch action {
            case .click:
                let hold: TimeInterval = button == .siri ? 1.0 : 0.05
                self.connection?.pressButton(button, holdDuration: hold)
            case .doubleClick:
                self.connection?.doubleTapButton(button)
            case .hold:
                self.connection?.holdButton(button)
            }
        }
    }

    /// Button currently held down from the keyboard (between `pressDown` and `release`).
    public private(set) var heldButton: CompanionButton?

    /// Real press-and-hold: the button goes down now and stays down until `release`,
    /// so the Apple TV itself decides between a click and a hold – like the Siri Remote.
    public func pressDown(_ button: CompanionButton) {
        heldButton = button
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.sendButtonDown(button)
        }
    }

    public func release(_ button: CompanionButton) {
        if heldButton == button { heldButton = nil }
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.sendButtonUp(button)
        }
    }

    /// Send a touchpad swipe in the given direction, scaled by travel fraction (0–1).
    public func swipe(_ direction: SwipeDirection, fraction: CGFloat = 0.5) {
        performOrQueueCompanionCommand { [weak self] in
            guard let self else { return }
            let center: Int64 = 500
            // Short swipe ~80 units (single item), full-pad swipe ~400 units
            let distance = Int64(80 + 320 * min(1, max(0, fraction)))
            let (endX, endY): (Int64, Int64) = switch direction {
            case .up:    (center, center - distance)
            case .down:  (center, center + distance)
            case .left:  (center - distance, center)
            case .right: (center + distance, center)
            }
            self.connection?.sendSwipe(startX: center, startY: center, endX: endX, endY: endY, durationMs: 150)
        }
    }

    // MARK: - Real-time touch streaming

    private var touchLastNormalizedDx: CGFloat = 0
    private var touchLastNormalizedDy: CGFloat = 0
    private var touchLastTranslation: CGPoint = .zero
    private var touchReferenceSize: CGSize = TouchMotionProfile.defaultReferenceSize
    private var touchVirtualX: Double = TouchMotionProfile.center
    private var touchVirtualY: Double = TouchMotionProfile.center
    private var touchLastSendTime: TimeInterval = 0
    private var touchSequenceID: UInt64 = 0
    private var touchIsActive = false

    /// Begin a touch at the center of the virtual touchpad.
    public func touchBegan() {
        touchBegan(referenceSize: TouchMotionProfile.defaultReferenceSize)
    }

    /// Begin a touch using the provided reference touch surface size in points.
    public func touchBegan(referenceSize: CGSize) {
        touchSequenceID &+= 1

        if touchIsActive {
            finishTouch()
        }

        touchReferenceSize = TouchMotionProfile.sanitizeReferenceSize(referenceSize)
        touchLastNormalizedDx = 0
        touchLastNormalizedDy = 0
        touchLastTranslation = .zero
        touchVirtualX = TouchMotionProfile.center
        touchVirtualY = TouchMotionProfile.center
        touchLastSendTime = 0
        touchIsActive = true
        connection?.sendTouchEvent(
            x: Int64(TouchMotionProfile.center),
            y: Int64(TouchMotionProfile.center),
            phase: .press
        )
    }

    /// Stream a touch move. `translation` is the cumulative drag offset in points.
    public func touchMoved(translation: CGPoint) {
        guard touchIsActive else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - touchLastSendTime >= TouchMotionProfile.sampleInterval else { return }
        touchLastSendTime = now

        applyTouchTranslation(translation)
    }

    /// Compatibility overload for clients that still send cumulative normalized offsets.
    public func touchMoved(dx: CGFloat, dy: CGFloat) {
        guard touchIsActive else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - touchLastSendTime >= TouchMotionProfile.sampleInterval else { return }
        touchLastSendTime = now

        applyNormalizedTouchTranslation(dx: dx, dy: dy)
    }

    /// End the touch at the current position, preserving the last finger movement and velocity.
    public func touchEnded(translation: CGPoint, velocity: CGPoint) {
        guard touchIsActive else { return }

        applyTouchTranslation(translation)

        let inertiaDeltas = TouchMotionProfile.inertiaVirtualDeltas(
            for: velocity,
            referenceSize: touchReferenceSize
        )
        guard !inertiaDeltas.isEmpty else {
            finishTouch()
            return
        }

        let sequenceID = touchSequenceID
        continueTouchInertia(with: inertiaDeltas, index: 0, sequenceID: sequenceID)
    }

    public func touchEnded(dx: CGFloat, dy: CGFloat) {
        guard touchIsActive else { return }
        applyNormalizedTouchTranslation(dx: dx, dy: dy)
        finishTouch()
    }

    public func launchApp(bundleID: String) {
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.launchApp(bundleID: bundleID)
        }
    }

    /// Update the Apple TV text field to match `newText`.
    ///
    /// Sends only the diff: appends new characters when typing forward,
    /// or clears and re-types when characters are deleted (backspace).
    public func updateRemoteText(_ newText: String) {
        guard let connection else { return }

        let ensureSession: (@escaping (Data) -> Void) -> Void = { [weak self] handler in
            if let uuid = self?.textInputSessionUUID {
                handler(uuid)
                return
            }
            connection.stopTextInput { _ in
                connection.startTextInput { response in
                    guard let content = response["_c"],
                          let tiData = content["_tiD"]?.dataValue,
                          let result = try? TextInputSession.decodeStartResponse(tiData) else {
                        log.debug("No active text field")
                        return
                    }
                    self?.textInputSessionUUID = result.sessionUUID
                    handler(result.sessionUUID)
                }
            }
        }

        ensureSession { [weak self] uuid in
            guard let self else { return }
            if newText.hasPrefix(self.sentText) {
                // Typed forward — send only the new characters
                let added = String(newText.dropFirst(self.sentText.count))
                if !added.isEmpty {
                    connection.sendTextInputEvent(added, sessionUUID: uuid)
                }
            } else {
                // Backspace or edit — atomic clear + replace in one event
                connection.replaceTextInputEvent(newText, sessionUUID: uuid)
            }
            self.sentText = newText
        }
    }

    public enum KeyboardOperation {
        case replace(String)
        case append(String)
    }

    /// Get the server's current text session before applying a Home Assistant action.
    public func performKeyboardOperation(
        _ operation: KeyboardOperation,
        completion: @escaping (Error?) -> Void
    ) {
        guard connectionStatus == .connected, let connection else {
            completion(POSIXError(.ENOTCONN))
            return
        }
        var finished = false
        let finish: (Error?) -> Void = { error in
            guard !finished else { return }
            finished = true
            completion(error)
        }
        let deadline = DispatchWorkItem { finish(POSIXError(.ETIMEDOUT)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: deadline)

        connection.stopTextInput { [weak self, weak connection] _ in
            guard !finished, let self, let connection,
                  self.connection === connection else { return }
            connection.startTextInput { [weak self, weak connection] response in
                guard !finished, let self, let connection,
                      self.connection === connection else { return }
                guard let data = response["_c"]?["_tiD"]?.dataValue,
                      let session = try? TextInputSession.decodeStartResponse(data) else {
                    finish(POSIXError(.ENODATA))
                    return
                }
                self.textInputSessionUUID = session.sessionUUID
                switch operation {
                case let .replace(text):
                    connection.replaceTextInputEvent(text, sessionUUID: session.sessionUUID, completion: finish)
                case let .append(text):
                    connection.sendTextInputEvent(text, sessionUUID: session.sessionUUID, completion: finish)
                }
            }
        }
    }

    /// Reset local text tracking (call when closing keyboard).
    public func resetTextInputState() {
        sentText = ""
    }

    private func applyTouchTranslation(_ translation: CGPoint) {
        let pointDelta = CGPoint(
            x: translation.x - touchLastTranslation.x,
            y: translation.y - touchLastTranslation.y
        )
        guard pointDelta != .zero else { return }

        touchLastTranslation = translation
        applyVirtualDelta(TouchMotionProfile.virtualDelta(for: pointDelta, referenceSize: touchReferenceSize))
    }

    private func applyNormalizedTouchTranslation(dx: CGFloat, dy: CGFloat) {
        let deltaDx = Double(dx - touchLastNormalizedDx) * TouchMotionProfile.center
        let deltaDy = Double(dy - touchLastNormalizedDy) * TouchMotionProfile.center
        guard deltaDx != 0 || deltaDy != 0 else { return }

        touchLastNormalizedDx = dx
        touchLastNormalizedDy = dy
        applyVirtualDelta(CGPoint(x: CGFloat(deltaDx), y: CGFloat(deltaDy)))
    }

    private func applyVirtualDelta(_ virtualDelta: CGPoint) {
        guard touchIsActive else { return }

        var remainingX = Double(virtualDelta.x)
        var remainingY = Double(virtualDelta.y)

        while abs(remainingX) > .ulpOfOne || abs(remainingY) > .ulpOfOne {
            let targetX = touchVirtualX + remainingX
            let targetY = touchVirtualY + remainingY

            if isWithinTouchBounds(x: targetX, y: targetY) {
                touchVirtualX = targetX
                touchVirtualY = targetY
                connection?.sendTouchEvent(
                    x: Int64(touchVirtualX.rounded()),
                    y: Int64(touchVirtualY.rounded()),
                    phase: .hold
                )
                return
            }

            let fraction = min(
                fractionToBoundary(current: touchVirtualX, delta: remainingX),
                fractionToBoundary(current: touchVirtualY, delta: remainingY)
            )
            let clampedFraction = Swift.max(0, Swift.min(1, fraction))

            touchVirtualX = clampTouchCoordinate(touchVirtualX + remainingX * clampedFraction)
            touchVirtualY = clampTouchCoordinate(touchVirtualY + remainingY * clampedFraction)
            connection?.sendTouchEvent(
                x: Int64(touchVirtualX.rounded()),
                y: Int64(touchVirtualY.rounded()),
                phase: .release
            )

            remainingX *= 1 - clampedFraction
            remainingY *= 1 - clampedFraction
            touchVirtualX = TouchMotionProfile.center
            touchVirtualY = TouchMotionProfile.center
            connection?.sendTouchEvent(
                x: Int64(TouchMotionProfile.center),
                y: Int64(TouchMotionProfile.center),
                phase: .press
            )
        }
    }

    private func continueTouchInertia(with deltas: [CGPoint], index: Int, sequenceID: UInt64) {
        guard index < deltas.count else {
            finishTouch()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + TouchMotionProfile.sampleInterval) { [weak self] in
            guard let self else { return }
            guard self.touchIsActive, self.touchSequenceID == sequenceID else { return }

            self.applyVirtualDelta(deltas[index])
            self.continueTouchInertia(with: deltas, index: index + 1, sequenceID: sequenceID)
        }
    }

    private func finishTouch() {
        guard touchIsActive else { return }

        connection?.sendTouchEvent(
            x: Int64(touchVirtualX.rounded()),
            y: Int64(touchVirtualY.rounded()),
            phase: .release
        )
        touchIsActive = false
    }

    private func isWithinTouchBounds(x: Double, y: Double) -> Bool {
        (0...TouchMotionProfile.touchpadSize).contains(x) &&
        (0...TouchMotionProfile.touchpadSize).contains(y)
    }

    private func fractionToBoundary(current: Double, delta: Double) -> Double {
        guard delta != 0 else { return .infinity }
        if delta > 0 {
            return (TouchMotionProfile.touchpadSize - current) / delta
        }
        return -current / delta
    }

    private func clampTouchCoordinate(_ value: Double) -> Double {
        Swift.max(0, Swift.min(TouchMotionProfile.touchpadSize, value))
    }

    // MARK: - Frame handling

    private var pendingM2: CompanionFrame?
    private var pendingPairVerify: PairVerify?

    private func handleFrame(_ frame: CompanionFrame) {
        log.debug("Frame received: type=\(String(describing: frame.type)) payload=\(frame.payload.count) bytes")
        switch frame.type {
        case .pairSetupNext:
            handlePairSetupResponse(frame)
        case .pairVerifyNext:
            handlePairVerifyResponse(frame)
        case .opackEncrypted, .opackUnencrypted:
            handleOPACKMessage(frame)
        default:
            break
        }
    }

    private func handlePairSetupResponse(_ frame: CompanionFrame) {
        guard let pairSetup else { return }

        // Determine which step based on TLV seqNo
        let opack: OPACK.Value
        do {
            opack = try OPACK.unpack(frame.payload)
        } catch {
            log.error("Failed to unpack pair-setup response: \(error.localizedDescription)")
            return
        }
        guard let pd = opack["_pd"]?.dataValue else { return }
        let tlv = TLV8.decode(pd)
        guard let seqData = TLV8.find(.seqNo, in: tlv), let seq = seqData.first else { return }

        switch seq {
        case 0x02: // M2: got salt + server public key, need PIN
            pendingM2 = frame
            DispatchQueue.main.async {
                self.connectionStatus = .pairing
            }

        case 0x04: // M4: got server proof, send M5
            do {
                let (m5Frame, partialCreds) = try pairSetup.verifyAndExchangeIdentity(m4Frame: frame)
                self.partialCredentials = partialCreds
                connection?.send(frame: m5Frame)
            } catch {
                log.error("Pair-setup M4/M5 failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.connectionStatus = .error(error.localizedDescription)
                }
            }

        case 0x06: // M6: got server identity, pairing complete
            do {
                guard let partial = partialCredentials else { return }
                let credentials = try pairSetup.processServerIdentity(m6Frame: frame, partialCredentials: partial)
                log.info("Pair-setup complete — serverID: \(credentials.serverID)")

                if let managedSession {
                    pairedCredentials = credentials
                    managedSession.onPairingComplete(credentials)
                }
                #if canImport(Security)
                if managedSession == nil, let deviceID = connectedDeviceID {
                    do {
                        try KeychainStorage.save(credentials: credentials, for: deviceID)
                    } catch {
                        log.error("Failed to save credentials: \(error.localizedDescription)")
                    }
                }
                #endif

                // tvOS 27 ignores pair-verify on the pair-setup connection and
                // only closes it ~30 s later, so verify on a fresh connection
                // (as pyatv does).
                guard let device = connectedDevice else { return }
                DispatchQueue.main.async {
                    self.connect(to: device, preservingPendingCommands: true, credentials: credentials)
                }
            } catch {
                log.error("Pair-setup M6 failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.connectionStatus = .error(error.localizedDescription)
                }
            }

        default:
            break
        }
    }

    private func startPairVerify(credentials: HAPCredentials) {
        guard let connection else { return }
        let verify = PairVerify(credentials: credentials)
        self.pendingPairVerify = verify
        let m1 = verify.startVerify()
        connection.send(frame: m1)
    }

    private func handlePairVerifyResponse(_ frame: CompanionFrame) {
        guard let verify = pendingPairVerify else { return }

        let opack: OPACK.Value
        do {
            opack = try OPACK.unpack(frame.payload)
        } catch {
            log.error("Failed to unpack pair-verify response: \(error.localizedDescription)")
            return
        }
        guard let pd = opack["_pd"]?.dataValue else { return }
        let tlv = TLV8.decode(pd)
        guard let seqData = TLV8.find(.seqNo, in: tlv), let seq = seqData.first else { return }

        switch seq {
        case 0x02: // M2: got server ephemeral + encrypted proof
            do {
                let m3Frame = try verify.processAndProve(m2Frame: frame)
                connection?.send(frame: m3Frame)
            } catch {
                log.error("Pair-verify M2 failed: \(error.localizedDescription)")

                // Identity mismatch means the Apple TV was factory-reset or replaced.
                // Delete stale credentials and start fresh pairing automatically.
                if let device = connectedDevice, case .identityMismatch = error as? PairVerify.Error {
                    log.info("Identity mismatch for \(device.id) — deleting stale credentials and re-pairing")
                    if managedSession != nil {
                        disconnect()
                        connectionStatus = .error("Apple TV pairing identity changed")
                        return
                    }
                    #if canImport(Security)
                    KeychainStorage.delete(for: device.id)
                    #endif
                    currentCredentials = nil
                    connection?.disconnect()
                    connection = nil
                    connect(to: device)
                    return
                }

                if isReconnecting {
                    log.info("Pair-verify failed during reconnect — retrying")
                    connection?.disconnect()
                    connection = nil
                    if companionRetryCount < Self.maxCompanionRetries {
                        companionRetryCount += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                            self?.reconnectCompanion()
                        }
                    } else {
                        log.warning("Companion reconnect retries exhausted")
                        companionRetryCount = 0
                        isReconnecting = false
                    }
                } else {
                    let message: String
                    if error is CryptoKitError {
                        message = "Pairing credentials are invalid — try unpairing and pairing again"
                    } else {
                        message = error.localizedDescription
                    }
                    DispatchQueue.main.async {
                        self.connectionStatus = .error(message)
                    }
                }
            }

        case 0x04: // M4: verify complete, enable encryption
            if let crypto = verify.deriveTransportKeys() {
                connection?.enableEncryption(crypto)
                isReconnecting = false
                companionRetryCount = 0
                log.info("Pair-verify complete, encrypted session established")
                self.startSession()
            } else {
                log.error("Failed to derive transport keys")
                DispatchQueue.main.async {
                    self.connectionStatus = .error("Failed to derive session keys")
                }
            }

        default:
            break
        }
    }

    private func startSession() {
        fetchOSVersion()
        startCompanionSession()
        if managedSession == nil { startMRPViaTunnel() }
    }

    /// Fire-and-forget `_systemInfo` to read the device's `_osV`. We don't
    /// gate session start on this — the version is informational only, used
    /// by the UI to surface a tvOS-26.5-beta-specific empty state.
    private func fetchOSVersion() {
        guard let credentials = currentCredentials else { return }
        connection?.sendSystemInfo(
            clientID: credentials.clientID,
            clientPublicKey: credentials.clientLTPK,
            deviceModel: Self.hardwareModel
        ) { [weak self] response in
            guard let osV = response["_c"]?["_osV"]?.stringValue else { return }
            log.info("Apple TV osVersion=\(osV)")
            DispatchQueue.main.async { self?.osVersion = osV }
        }
    }

    /// iPhone hardware identifier (e.g. "iPhone17,1"). Sent in `_systemInfo`
    /// as the `model` field; tvOS uses it for client-side display only.
    private static var hardwareModel: String {
        #if canImport(Darwin)
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "iPhone17,1" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return String(cString: bytes)
        #else
        return "Home Assistant"
        #endif
    }

    private func updatePower(_ rawState: Int64?) {
        guard let rawState else { return }
        let incoming: PowerState
        switch rawState {
        case 1: incoming = .asleep
        case 2...4: incoming = .awake
        default: return
        }
        let previous = power
        power = incoming
        if managedSession != nil {
            if incoming == .asleep {
                mrpManager.disconnect()
            } else if previous != .awake {
                startMRPViaTunnel()
            }
        }
    }

    private func subscribeToSystemEvents() {
        guard let connection else { return }
        connection.sendEvent(name: "_interest", content: .dictionary([
            ("_regEvents", .array([.string("SystemStatus"), .string("TVSystemStatus"), .string("_iMC")])),
        ]))
        connection.sendRequest(eventName: "FetchAttentionState", content: .dict([]), responseHandler: { [weak self] response in
            self?.updatePower(response["_c"]?["state"]?.intValue)
        })
    }

    private func updateMediaControls(_ flags: Int64) {
        let known: [(MediaCommand, Int64)] = [
            (.play, 0x0001), (.pause, 0x0002), (.nextTrack, 0x0004), (.previousTrack, 0x0008),
            (.skipForward, 0x0200), (.skipBackward, 0x0400),
        ]
        companionMediaCommands = Set(known.filter { flags & $0.1 != 0 }.map { $0.0 })
        if flags & 0x0100 != 0 {
            fetchVolume()
        } else {
            volume = nil
        }
    }

    private func fetchVolume() {
        connection?.sendRequest(eventName: "_mcc", content: .dictionary([("_mcc", .int(5))]), responseHandler: { [weak self] response in
            switch response["_c"]?["_vol"] {
            case let .float64(level)?: self?.volume = (0...1).contains(level) ? level : nil
            case let .int(level)?: self?.volume = (0...1).contains(level) ? Double(level) : nil
            default: break
            }
        })
    }

    private enum MediaControlError: Error {
        case unsupported
    }

    public func sendCompanionMedia(_ command: MediaCommand, completion: @escaping (Error?) -> Void) {
        guard companionMediaCommands.contains(command) else {
            completion(MediaControlError.unsupported)
            return
        }
        let fields: [(String, OPACK.Value)]
        switch command {
        case .play: fields = [("_mcc", .int(1))]
        case .pause: fields = [("_mcc", .int(2))]
        case .nextTrack: fields = [("_mcc", .int(3))]
        case .previousTrack: fields = [("_mcc", .int(4))]
        case .skipForward: fields = [("_mcc", .int(7)), ("_skpS", .float64(10))]
        case .skipBackward: fields = [("_mcc", .int(7)), ("_skpS", .float64(-10))]
        default:
            completion(MediaControlError.unsupported)
            return
        }
        sendAcknowledgedMediaControl(fields, completion: completion)
    }

    public func setCompanionVolume(_ level: Double, completion: @escaping (Error?) -> Void) {
        guard volume != nil else {
            completion(MediaControlError.unsupported)
            return
        }
        sendAcknowledgedMediaControl([("_mcc", .int(6)), ("_vol", .float64(level))]) { [weak self] error in
            if error == nil { self?.fetchVolume() }
            completion(error)
        }
    }

    private func sendAcknowledgedMediaControl(
        _ fields: [(String, OPACK.Value)], completion: @escaping (Error?) -> Void
    ) {
        guard let connection else {
            completion(POSIXError(.ENOTCONN))
            return
        }
        var finished = false
        let finish: (Error?) -> Void = { error in
            guard !finished else { return }
            finished = true
            completion(error)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish(POSIXError(.ETIMEDOUT)) }
        connection.sendRequest(eventName: "_mcc", content: .dictionary(fields), responseHandler: { response in
            if response["_em"] != nil || (response["_ec"]?.intValue ?? 0) != 0 {
                finish(POSIXError(.EPROTO))
            } else {
                finish(nil)
            }
        }, completion: { error in
            if let error { finish(error) }
        })
    }

    private func startCompanionSession() {
        guard let connection else { return }
        connection.startSession { [weak self, weak connection] sid in
            guard let self, let connection, self.connection === connection else { return }
            if self.managedSession != nil, sid == nil {
                self.disconnect()
                self.connectionStatus = .error("Apple TV did not establish the Companion session")
                return
            }
            if let sid {
                log.info("Session ready, SID=0x\(String(sid, radix: 16))")
            } else {
                log.warning("Session start failed, attempting fetchApps anyway")
            }
            self.connection?.startKeepAlive()
            self.connection?.startTouchSession()
            // Start text input listener (like pyatv does on connect)
            self.connection?.startTextInput { [weak self] response in
                if let content = response["_c"],
                   let tiData = content["_tiD"]?.dataValue,
                   let result = try? TextInputSession.decodeStartResponse(tiData) {
                    self?.textInputSessionUUID = result.sessionUUID
                }
            }
            // tvOS 26.5+ silently drops FetchLaunchableApplicationsEvent
            // unless we register a TV-remote-control session first. On older
            // tvOS the device replies harmlessly or ignores it — the 2 s
            // timeout below makes sure we still proceed in either case.
            var didProceed = false
            let proceed: () -> Void = { [weak self, weak connection] in
                DispatchQueue.main.async {
                    guard !didProceed, let self, let connection, self.connection === connection else { return }
                    didProceed = true
                    self.connectionStatus = .connected
                    self.subscribeToSystemEvents()
                    if self.managedSession != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak connection] in
                            guard let self, let connection, self.connection === connection else { return }
                            self.startMRPViaTunnel()
                        }
                    }
                    #if canImport(Network)
                    self.discovery.pause()
                    #endif
                    self.flushPendingCompanionCommands()
                    self.fetchApps()
                }
            }
            self.connection?.startTVRCSession { proceed() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                proceed()
            }
        }
    }

    private func reconnectCompanion() {
        guard let device = connectedDevice, let credentials = currentCredentials else {
            log.warning("Cannot reconnect companion: no device or credentials")
            return
        }

        isReconnecting = true
        log.info("Reconnecting companion link to \(device.name)")
        let conn = CompanionConnection()
        self.connection = conn

        conn.onDisconnect = { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.connectionStatus == .connected {
                    log.info("Companion link closed while MRP tunnel active — reconnecting")
                    self.connection?.stopKeepAlive()
                    self.connection?.stopTextInput()
                    self.connection = nil
                    self.textInputSessionUUID = nil
                    self.sentText = ""
                    self.reconnectCompanion()
                    return
                }
            }
        }

        conn.onFrame = { [weak self] frame in
            self?.handleFrame(frame)
        }

        conn.onConnect = { [weak self] in
            self?.startPairVerify(credentials: credentials)
        }
        open(conn, to: device)
    }

    private func performOrQueueCompanionCommand(_ command: @escaping () -> Void) {
        if connectionStatus == .connected, connection != nil {
            command()
            return
        }

        pendingCompanionCommands.append(command)
        guard ensureCompanionConnectionForPendingCommands() else {
            log.warning("Dropping queued command: no saved device available")
            pendingCompanionCommands.removeAll()
            return
        }
    }

    private func ensureCompanionConnectionForPendingCommands() -> Bool {
        if connectionStatus == .connected, connection != nil {
            return true
        }
        // A connection is under way – a denied one keeps waiting for local network access.
        if connectionStatus == .connecting || connectionStatus == .pairing || connectionStatus == .localNetworkDenied {
            return true
        }

        guard let device = connectedDevice ?? (managedSession == nil ? LastConnectedDeviceStorage.load() : nil) else {
            return false
        }

        connect(to: device, preservingPendingCommands: true)
        return true
    }

    private func flushPendingCompanionCommands() {
        guard !pendingCompanionCommands.isEmpty else { return }

        let commands = pendingCompanionCommands
        pendingCompanionCommands.removeAll()
        for command in commands {
            command()
        }
    }

    private func startMRPViaTunnel() {
        guard !mrpManager.isConnected, power != .asleep else { return }
        let target: ManagedSession.AirPlayEndpoint
        if managedSession != nil {
            guard let airPlay = managedAirPlayEndpoint else { return }
            target = airPlay
        } else {
            guard let device = connectedDevice, !device.host.isEmpty, let credentials = currentCredentials else {
                log.warning("Cannot start MRP: no device host or credentials")
                return
            }
            target = .init(host: device.host, port: 7000, credentials: credentials)
        }
        log.info("Starting MRP via AirPlay tunnel: \(target.host):\(target.port)")
        mrpManager.onStandby = { [weak self] in self?.updatePower(1) }
        mrpManager.onDisplayPower = { [weak self] awake in
            guard let self, self.power == .unknown else { return }
            self.updatePower(awake ? 3 : 1)
        }
        mrpManager.onDisconnect = { [weak self] error in
            guard let self else { return }
            if self.managedSession == nil, self.connectionStatus == .connected {
                if self.mrpRetryCount < Self.maxMRPRetries {
                    self.mrpRetryCount += 1
                    log.info("MRP tunnel lost — retrying (\(self.mrpRetryCount)/\(Self.maxMRPRetries))")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        self?.startMRPViaTunnel()
                    }
                } else {
                    log.info("MRP tunnel lost — max retries reached, disconnecting")
                    self.mrpRetryCount = 0
                    if self.managedSession == nil {
                        self.connectionStatus = .disconnected
                        self.connectedDeviceName = nil
                        self.connectedDevice = nil
                    }
                }
            }
        }
        mrpManager.onReady = { [weak self] in
            self?.mrpRetryCount = 0
        }
        mrpManager.onKeyboardFocusChange = { [weak self] focused in
            DispatchQueue.main.async {
                self?.keyboardFocused = focused
            }
        }
        mrpManager.connect(host: target.host, port: target.port, credentials: target.credentials)
    }

    public func fetchApps() {
        connection?.fetchApps { [weak self] apps in
            DispatchQueue.main.async {
                self?.installedApps = apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
    }

    // MARK: - App ordering

    public var orderedGridItems: [AppGridItem] {
        let saved = connectedDeviceID.flatMap { AppOrderStorage.load(deviceID: $0) }
        return AppOrderStorage.applyOrder(
            savedItems: saved,
            apps: installedApps,
            builtInBundleIDs: BuiltInApps.bundleIDs
        )
    }

    /// Legacy flat ordering (for callers not yet migrated).
    public var orderedApps: [(bundleID: String, name: String)] {
        let savedOrder = connectedDeviceID.flatMap { AppOrderStorage.loadFlat(deviceID: $0) }
        return AppOrderStorage.applyOrder(
            savedOrder: savedOrder,
            apps: installedApps,
            builtInBundleIDs: BuiltInApps.bundleIDs
        )
    }

    public func saveGridItems(_ items: [AppGridItem]) {
        guard let deviceID = connectedDeviceID else { return }
        AppOrderStorage.save(deviceID: deviceID, items: AppOrderStorage.toDTO(items))
    }

    public func saveAppOrder(_ bundleIDs: [String]) {
        guard let deviceID = connectedDeviceID else { return }
        AppOrderStorage.save(deviceID: deviceID, order: bundleIDs)
    }


    private func handleOPACKMessage(_ frame: CompanionFrame) {
        let message: OPACK.Value
        do {
            message = try OPACK.unpack(frame.payload)
        } catch {
            log.warning("Failed to unpack OPACK payload (\(frame.payload.count) bytes): \(error.localizedDescription)")
            return
        }
        let type = message["_t"]?.intValue
        let keys = message.dictValue?.map { String(describing: $0.key) } ?? []
        log.debug("OPACK message: _t=\(type ?? -1) keys=\(keys)")

        switch type {
        case CompanionMessageType.event.rawValue:
            let eventName = message["_i"]?.stringValue
            log.debug("Event: \(eventName ?? "?")")
            switch eventName {
            case "SystemStatus", "TVSystemStatus": updatePower(message["_c"]?["state"]?.intValue)
            case "_iMC":
                if let flags = message["_c"]?["_mcF"]?.intValue { updateMediaControls(flags) }
            case "_tiStart": keyboardFocused = true
            case "_tiStop":
                keyboardFocused = false
                textInputSessionUUID = nil
            default: break
            }

        case CompanionMessageType.response.rawValue:
            let xid = message["_x"]?.intValue ?? -1
            connection?.dispatchResponse(xid: xid, message: message)

        default:
            log.debug("Unhandled OPACK message type: \(type ?? -1)")
        }
    }
}
