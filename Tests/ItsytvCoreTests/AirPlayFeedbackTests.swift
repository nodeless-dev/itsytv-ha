import Foundation
import NIOCore
import NIOPosix
import XCTest
@testable import ItsytvCore

final class AirPlayFeedbackTests: XCTestCase {
    func testFeedbackWaitsForOutstandingRequestAndReportsTimeout() throws {
        let v = expectation(description: "Feedback times out")
        let requests = expectation(description: "Only one request before timeout")
        requests.assertForOverFulfill = true
        let server = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(SilentReceiver(requests)) }
            .bind(host: "127.0.0.1", port: 0).wait()
        defer { try? server.close().wait() }
        let port = UInt16(try XCTUnwrap(server.localAddress?.port))
        let control = AirPlayControlChannel()
        defer {
            control.onDisconnect = nil
            control.disconnect()
        }
        control.onDisconnect = { error in
            guard case .timeout? = error as? AirPlayControlChannel.Error else {
                XCTFail("Expected a feedback timeout, received \(String(describing: error))")
                return
            }
            v.fulfill()
        }
        control.connect(host: "127.0.0.1", port: port) { result in
            switch result {
            case .success:
                control.startFeedback(interval: 0.02, timeout: 0.2)
            case let .failure(error):
                XCTFail(error.localizedDescription)
            }
        }
        wait(for: [requests, v], timeout: 3, enforceOrder: true)
    }

    private final class SilentReceiver: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let requests: XCTestExpectation
        private var headers = ""

        init(_ requests: XCTestExpectation) {
            self.requests = requests
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            headers += String(decoding: unwrapInboundIn(data).readableBytesView, as: UTF8.self)
            while let end = headers.range(of: "\r\n\r\n") {
                XCTAssertTrue(headers[..<end.lowerBound].hasPrefix("POST /feedback "))
                headers.removeSubrange(..<end.upperBound)
                requests.fulfill()
            }
        }
    }
}
