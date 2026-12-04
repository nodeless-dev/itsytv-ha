import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension HAPCredentials {
    public enum ImportError: Error, LocalizedError {
        case invalid
        case unsupportedAuthentication

        public var errorDescription: String? {
            switch self {
            case .invalid: "Invalid HAP pairing credentials"
            case .unsupportedAuthentication: "The stored pairing does not use permanent HAP credentials"
            }
        }
    }

    /// Imports an existing pyatv HAP pairing without registering a new remote.
    /// The format stores the server key, client private key and both identifiers as hex.
    public init(pyatv value: String) throws {
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        if fields.count == 2 || fields.first == "7472616e7369656e74" {
            throw ImportError.unsupportedAuthentication
        }
        guard fields.count == 4,
              let serverKey = Self.hex(fields[0]), serverKey.count == 32,
              let clientKey = Self.hex(fields[1]), clientKey.count == 32,
              let serverIDBytes = Self.hex(fields[2]), let clientIDBytes = Self.hex(fields[3]),
              let serverID = String(data: serverIDBytes, encoding: .utf8), !serverID.isEmpty,
              let clientID = String(data: clientIDBytes, encoding: .utf8), !clientID.isEmpty else {
            throw ImportError.invalid
        }
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: clientKey)
        self.init(
            clientLTSK: clientKey,
            clientLTPK: privateKey.publicKey.rawRepresentation,
            clientID: clientID,
            serverLTPK: serverKey,
            serverID: serverID
        )
    }

    private static func hex(_ value: Substring) -> Data? {
        let bytes = Array(value.utf8)
        guard bytes.count.isMultiple(of: 2), bytes.count <= 1024 else { return nil }
        var result = Data(capacity: bytes.count / 2)
        for offset in stride(from: 0, to: bytes.count, by: 2) {
            guard let high = nibble(bytes[offset]), let low = nibble(bytes[offset + 1]) else { return nil }
            result.append(high << 4 | low)
        }
        return result
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}
