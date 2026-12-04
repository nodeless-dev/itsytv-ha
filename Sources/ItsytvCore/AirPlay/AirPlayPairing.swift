import Foundation

/// AirPlay PIN pairing uses the same SRP messages as Companion, carried over HTTP.
public final class AirPlayPairing {
    private let channel = AirPlayControlChannel()
    private let setup = PairSetup()
    private var challenge: Data?

    public init() {}

    public func begin(host: String, port: UInt16, completion: @escaping (Result<Void, Error>) -> Void) {
        channel.connect(host: host, port: port) { [weak self] connection in
            guard let self else { return }
            switch connection {
            case let .failure(error): completion(.failure(error))
            case .success:
                self.channel.sendPairingRequest(startPIN: true) { [weak self] started in
                    guard let self else { return }
                    switch started {
                    case let .failure(error): completion(.failure(error))
                    case .success:
                        self.channel.sendPairingRequest(body: self.setup.startPairingTLV()) { result in
                            switch result {
                            case let .failure(error): completion(.failure(error))
                            case let .success(data):
                                let fields = TLV8.decode(data)
                                guard TLV8.find(.salt, in: fields) != nil,
                                      TLV8.find(.publicKey, in: fields) != nil else {
                                    completion(.failure(PairSetup.Error.invalidServerResponse))
                                    return
                                }
                                self.challenge = data
                                completion(.success(()))
                            }
                        }
                    }
                }
            }
        }
    }

    public func finish(pin: String, completion: @escaping (Result<HAPCredentials, Error>) -> Void) {
        guard let challenge else {
            completion(.failure(PairSetup.Error.invalidServerResponse))
            return
        }
        self.challenge = nil
        do {
            let proof = try setup.processChallengeAndProve(m2: challenge, pin: pin)
            channel.sendPairingRequest(body: proof) { [weak self] result in
                guard let self else { return }
                do {
                    let (identity, credentials) = try self.setup.verifyAndExchangeIdentity(m4: result.get())
                    self.channel.sendPairingRequest(body: identity) { response in
                        completion(Result {
                            try self.setup.processServerIdentity(m6: response.get(), partialCredentials: credentials)
                        })
                    }
                } catch {
                    completion(.failure(error))
                }
            }
        } catch {
            completion(.failure(error))
        }
    }

    public func close() {
        challenge = nil
        channel.disconnect()
    }
}
