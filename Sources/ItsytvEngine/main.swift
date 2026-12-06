import Foundation
import ItsytvCore

private struct Request: Decodable {
    let id: Int
    let command: String
    let device: AppleTVDevice?
    let companion: String?
    let airPlay: String?
    let airPlayHost: String?
    let airPlayPort: UInt16?
    let pin: String?
    let button: Int64?
    let action: String?
    let text: String?
    let bundle: String?
    let media: MediaCommand?
    let value: Double?
}

private enum EngineError: String, Error {
    case invalidRequest = "invalid_request"
    case invalidPairing = "invalid_pairing"
    case notConnected = "not_connected"
    case unsupported = "unsupported"
    case invalidValue = "invalid_value"
}

private final class Engine {
    private var manager: AppleTVManager?
    private var airPlayOnly: MRPManager?
    private var mrp: MRPManager? { manager?.mrpManager ?? airPlayOnly }
    private var isAirPlaySource: Bool {
        mrp?.activeAppBundleID?.localizedCaseInsensitiveContains("airplay") == true
    }
    private var pairedCredentials: HAPCredentials?
    private var airPlayPairing: AirPlayPairing?

    func accept(_ line: String) {
        guard line.utf8.count <= 64 * 1024,
              let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8)) else {
            send(["error": EngineError.invalidRequest.rawValue])
            return
        }
        if request.command == "airplay_pair_begin" || request.command == "airplay_pair_finish" {
            pairAirPlay(request)
            return
        }
        if let manager, request.command == "media",
           let media = request.media, manager.companionMediaCommands.contains(media),
           !isAirPlaySource {
            manager.sendCompanionMedia(media) { self.reply(to: request.id, error: $0) }
            return
        }
        if let manager, request.command == "volume", manager.volume != nil,
           let value = request.value, (0...1).contains(value) {
            manager.setCompanionVolume(value) { self.reply(to: request.id, error: $0) }
            return
        }
        if request.command == "keyboard" {
            keyboard(request)
            return
        }
        do {
            send(["id": request.id, "result": try handle(request)])
        } catch let error as EngineError {
            send(["id": request.id, "error": error.rawValue])
        } catch is HAPCredentials.ImportError {
            send(["id": request.id, "error": EngineError.invalidPairing.rawValue])
        } catch {
            send(["id": request.id, "error": "engine_error"])
        }
    }

    private func handle(_ request: Request) throws -> [String: Any] {
        switch request.command {
        case "hello":
            return ["version": 1]
        case "connect_airplay":
            guard let host = request.airPlayHost, !host.isEmpty,
                  let port = request.airPlayPort, port > 0, let pairing = request.airPlay else {
                throw EngineError.invalidValue
            }
            let credentials = pairing == "7472616e7369656e74:::" ? nil : try HAPCredentials(pyatv: pairing)
            manager?.disconnect()
            manager = nil
            airPlayOnly?.disconnect()
            let mrp = MRPManager()
            airPlayOnly = mrp
            mrp.connect(host: host, port: port, credentials: credentials)
            return status()
        case "connect":
            guard let device = request.device, !device.host.isEmpty, device.port > 0 else {
                throw EngineError.invalidValue
            }
            let companion = try request.companion.map(HAPCredentials.init(pyatv:))
            let airPlay = try request.airPlay.map { credentials in
                guard let host = request.airPlayHost, !host.isEmpty,
                      let port = request.airPlayPort, port > 0 else { throw EngineError.invalidValue }
                return AppleTVManager.ManagedSession.AirPlayEndpoint(
                    host: host, port: port, credentials: try .init(pyatv: credentials)
                )
            }
            manager?.disconnect()
            airPlayOnly?.disconnect()
            airPlayOnly = nil
            pairedCredentials = nil
            let session = AppleTVManager.ManagedSession(companionCredentials: companion, airPlay: airPlay) { [weak self] pairing in
                self?.pairedCredentials = pairing
            }
            let manager = AppleTVManager(managedSession: session)
            self.manager = manager
            manager.connect(to: device)
            return status()
        case "reopen_airplay":
            guard let manager, case .connected = manager.connectionStatus else {
                throw EngineError.notConnected
            }
            guard let host = request.airPlayHost, !host.isEmpty,
                  let port = request.airPlayPort, port > 0, let credentials = request.airPlay else {
                throw EngineError.invalidValue
            }
            manager.reopenManagedAirPlay(.init(host: host, port: port, credentials: try .init(pyatv: credentials)))
            return status()
        case "status":
            return status()
        case "artwork":
            guard let playing = mrp?.nowPlaying else { return [:] }
            var artwork: [String: String] = [:]
            if let data = playing.artworkData, data.count <= 2 * 1024 * 1024 {
                artwork["data"] = data.base64EncodedString()
            }
            artwork["url"] = playing.artworkURL
            return artwork
        case "disconnect":
            manager?.disconnect()
            manager = nil
            airPlayOnly?.disconnect()
            airPlayOnly = nil
            pairedCredentials = nil
            return status()
        case "pin":
            guard let manager, case .pairing = manager.connectionStatus else { throw EngineError.notConnected }
            guard let pin = request.pin, pin.utf8.count == 4,
                  pin.utf8.allSatisfy({ (48...57).contains($0) }) else { throw EngineError.invalidValue }
            manager.submitPIN(pin)
            return status()
        case "paired_credentials":
            guard let manager, case .connected = manager.connectionStatus,
                  let pairedCredentials else { throw EngineError.notConnected }
            return try encodeCredentials(pairedCredentials)
        case "button", "launch", "text":
            guard let manager, case .connected = manager.connectionStatus else { throw EngineError.notConnected }
            try companion(request, manager: manager)
            return [:]
        case "media", "seek", "volume", "mute":
            guard let mrp, mrp.isReady else { throw EngineError.notConnected }
            try media(request, mrp: mrp)
            return [:]
        default:
            throw EngineError.unsupported
        }
    }

    private func encodeCredentials(_ pairing: HAPCredentials) throws -> [String: Any] {
        let data = try JSONEncoder().encode(pairing)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.invalidPairing
        }
        return value
    }

    private func pairAirPlay(_ request: Request) {
        if request.command == "airplay_pair_begin" {
            guard let host = request.airPlayHost, !host.isEmpty,
                  let port = request.airPlayPort, port > 0 else {
                send(["id": request.id, "error": EngineError.invalidValue.rawValue])
                return
            }
            airPlayPairing?.close()
            let pairing = AirPlayPairing()
            airPlayPairing = pairing
            pairing.begin(host: host, port: port) { result in
                switch result {
                case .success: self.reply(to: request.id, error: nil)
                case .failure:
                    self.airPlayPairing?.close()
                    self.airPlayPairing = nil
                    self.send(["id": request.id, "error": "airplay_pairing_failed"])
                }
            }
            return
        }
        guard let pairing = airPlayPairing, let pin = request.pin, pin.utf8.count == 4,
              pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            send(["id": request.id, "error": EngineError.invalidValue.rawValue])
            return
        }
        pairing.finish(pin: pin) { result in
            pairing.close()
            self.airPlayPairing = nil
            do {
                self.send(["id": request.id, "result": try self.encodeCredentials(result.get())])
            } catch {
                self.send(["id": request.id, "error": "airplay_pairing_failed"])
            }
        }
    }

    private func reply(to id: Int, error: Error?) {
        if error == nil {
            send(["id": id, "result": [String: String]()])
        } else {
            send(["id": id, "error": "command_failed"])
        }
    }

    private func keyboard(_ request: Request) {
        guard let manager, case .connected = manager.connectionStatus else {
            send(["id": request.id, "error": EngineError.notConnected.rawValue])
            return
        }
        let operation: AppleTVManager.KeyboardOperation
        switch (request.action, request.text) {
        case let ("set"?, text?): operation = .replace(text)
        case let ("append"?, text?): operation = .append(text)
        case ("clear"?, _): operation = .replace("")
        default:
            send(["id": request.id, "error": EngineError.invalidValue.rawValue])
            return
        }
        manager.performKeyboardOperation(operation) { error in
            if let error {
                let code = (error as? POSIXError)?.code == .ENODATA ? "keyboard_not_focused" : "keyboard_error"
                self.send(["id": request.id, "error": code])
            } else {
                self.send(["id": request.id, "result": [String: String]()])
            }
        }
    }

    private func companion(_ request: Request, manager: AppleTVManager) throws {
        switch request.command {
        case "button":
            guard let raw = request.button, let button = CompanionButton(rawValue: raw) else { throw EngineError.invalidValue }
            let action: InputAction
            switch request.action {
            case nil, "click": action = .click
            case "double_click": action = .doubleClick
            case "hold": action = .hold
            default: throw EngineError.invalidValue
            }
            manager.pressButton(button, action: action)
        case "launch":
            guard let bundle = request.bundle, !bundle.isEmpty else { throw EngineError.invalidValue }
            manager.launchApp(bundleID: bundle)
        case "text":
            guard let text = request.text else { throw EngineError.invalidValue }
            manager.updateRemoteText(text)
        default:
            throw EngineError.unsupported
        }
    }

    private func media(_ request: Request, mrp: MRPManager) throws {
        switch request.command {
        case "media":
            guard let command = request.media else { throw EngineError.invalidValue }
            guard mrp.supportedCommands.contains(command) else { throw EngineError.unsupported }
            mrp.sendCommand(command)
        case "seek":
            guard let value = request.value, value.isFinite, value >= 0 else { throw EngineError.invalidValue }
            guard mrp.supportedCommands.contains(.seekToPlaybackPosition) else { throw EngineError.unsupported }
            mrp.seekToPosition(value)
        case "volume":
            guard let value = request.value, value.isFinite, (0...1).contains(value) else { throw EngineError.invalidValue }
            mrp.setVolume(Float(value))
        case "mute":
            mrp.toggleMute()
        default:
            throw EngineError.unsupported
        }
    }

    private func status() -> [String: Any] {
        guard let mrp else { return ["companion": "disconnected", "mrp": false] }
        let connection: String
        switch manager?.connectionStatus ?? .disconnected {
        case .connected: connection = "connected"
        case .connecting: connection = "connecting"
        case .pairing: connection = "pairing"
        case .disconnected: connection = "disconnected"
        case .localNetworkDenied, .error: connection = "error"
        }
        var state: [String: Any] = [
            "companion": connection,
            "mrp": mrp.isReady,
            "mrp_connecting": mrp.isConnected && !mrp.isReady,
            "keyboard_focused": manager?.keyboardFocused ?? false,
            "apps": (manager?.installedApps ?? []).map { ["id": $0.bundleID, "name": $0.name] },
            "commands": mrp.supportedCommands.union(isAirPlaySource ? [] : (manager?.companionMediaCommands ?? [])).map(\.rawValue).sorted(),
            "power": manager?.power.rawValue ?? "unknown",
        ]
        state["volume"] = manager?.volume
        state["os_version"] = manager?.osVersion
        state["active_app"] = mrp.activeAppBundleID
        state["active_app_name"] = mrp.activeAppName
        if isAirPlaySource {
            state["playback_source"] = "AirPlay"
        }
        if manager != nil, !mrp.homePodOutputs.isEmpty { state["audio_outputs"] = mrp.homePodOutputs }
        if let playing = mrp.nowPlaying {
            var playback: [String: Any] = [
                "playing": playing.isPlaying,
                "updated_at": playing.timestamp.timeIntervalSince1970,
            ]
            playback["title"] = playing.title
            playback["artist"] = playing.artist
            playback["album"] = playing.album
            playback["content_type"] = playing.mediaType
            if let artwork = playing.artworkData, artwork.count <= 2 * 1024 * 1024 {
                playback["artwork"] = String(artwork.hashValue)
            } else if let url = playing.artworkURL {
                playback["artwork"] = String(url.hashValue)
            }
            if let duration = playing.duration, duration.isFinite { playback["duration"] = duration }
            if let position = playing.elapsedTime, position.isFinite { playback["position"] = position }
            state["playing"] = playback
        }
        return state
    }

    private func send(_ response: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: response) else { return }
        data.append(0x0A)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}

private let engine = Engine()
DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        DispatchQueue.main.sync { engine.accept(line) }
    }
    exit(EXIT_SUCCESS)
}
dispatchMain()
