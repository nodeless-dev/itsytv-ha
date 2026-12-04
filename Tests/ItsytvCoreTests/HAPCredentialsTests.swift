import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import ItsytvCore

final class HAPCredentialsTests: XCTestCase {

    // MARK: - JSON roundtrip

    func testEncodeDecodeRoundtrip() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let serverKey = Curve25519.Signing.PrivateKey()

        let original = HAPCredentials(
            clientLTSK: signingKey.rawRepresentation,
            clientLTPK: signingKey.publicKey.rawRepresentation,
            clientID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            serverLTPK: serverKey.publicKey.rawRepresentation,
            serverID: "Apple TV Living Room"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(HAPCredentials.self, from: data)

        XCTAssertEqual(decoded.clientLTSK, original.clientLTSK)
        XCTAssertEqual(decoded.clientLTPK, original.clientLTPK)
        XCTAssertEqual(decoded.clientID, original.clientID)
        XCTAssertEqual(decoded.serverLTPK, original.serverLTPK)
        XCTAssertEqual(decoded.serverID, original.serverID)
    }

    func testKeySizesAreCorrect() {
        let signingKey = Curve25519.Signing.PrivateKey()
        let serverKey = Curve25519.Signing.PrivateKey()

        let creds = HAPCredentials(
            clientLTSK: signingKey.rawRepresentation,
            clientLTPK: signingKey.publicKey.rawRepresentation,
            clientID: "test",
            serverLTPK: serverKey.publicKey.rawRepresentation,
            serverID: "server"
        )

        XCTAssertEqual(creds.clientLTSK.count, 32)
        XCTAssertEqual(creds.clientLTPK.count, 32)
        XCTAssertEqual(creds.serverLTPK.count, 32)
    }

    func testDecodingCorruptedDataThrows() {
        let garbage = Data("not json".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HAPCredentials.self, from: garbage))
    }

    func testDecodingMissingFieldThrows() {
        // JSON with missing serverID
        let json = """
        {"clientLTSK":"AA==","clientLTPK":"AA==","clientID":"id","serverLTPK":"AA=="}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(HAPCredentials.self, from: json))
    }

    // MARK: - Reconstructing keys from stored data

    func testStoredKeysCanReconstructSigningKey() throws {
        let original = Curve25519.Signing.PrivateKey()
        let creds = HAPCredentials(
            clientLTSK: original.rawRepresentation,
            clientLTPK: original.publicKey.rawRepresentation,
            clientID: "test",
            serverLTPK: Data(count: 32),
            serverID: "server"
        )

        let restored = try Curve25519.Signing.PrivateKey(rawRepresentation: creds.clientLTSK)
        XCTAssertEqual(restored.publicKey.rawRepresentation, creds.clientLTPK)
    }

    func testStoredServerKeyCanReconstructPublicKey() throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let creds = HAPCredentials(
            clientLTSK: Data(count: 32),
            clientLTPK: Data(count: 32),
            clientID: "test",
            serverLTPK: serverKey.publicKey.rawRepresentation,
            serverID: "server"
        )

        let restored = try Curve25519.Signing.PublicKey(rawRepresentation: creds.serverLTPK)
        XCTAssertEqual(restored.rawRepresentation, serverKey.publicKey.rawRepresentation)
    }
}

extension HAPCredentialsTests {
    func testImportExistingPyatvPairingPreservesIdentitiesAndDerivesPublicKey() throws {
        let clientKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x13, count: 32))
        let imported = try HAPCredentials(
            pyatv: "\(String(repeating: "AB", count: 32)):\(String(repeating: "13", count: 32)):5456:436C69656E74"
        )
        XCTAssertEqual(imported.clientLTSK, clientKey.rawRepresentation)
        XCTAssertEqual(imported.clientLTPK, clientKey.publicKey.rawRepresentation)
        XCTAssertEqual(imported.serverLTPK, Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(imported.serverID, "TV")
        XCTAssertEqual(imported.clientID, "Client")
    }

    func testImportRejectsPairingsWithoutLongTermIdentity() {
        for value in ["00:00", "7472616e7369656e74:::", "zz:00:00:00", ""] {
            XCTAssertThrowsError(try HAPCredentials(pyatv: value))
        }
    }
}
