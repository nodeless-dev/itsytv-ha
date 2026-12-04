import Foundation
import NIOCore
import NIOPosix
import XCTest
@testable import ItsytvCore

final class TCPConnectionTests: XCTestCase {
    func testReadsAllBytesBeforeEOFAndRespectsReadLimit() throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let server = try ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandler(EchoAndClose()) }
            .bind(host: "127.0.0.1", port: 0).wait()
        defer { try? server.close().wait() }

        let port = try XCTUnwrap(server.localAddress?.port)
        let connection = EngineTCPConnection(host: "127.0.0.1", port: UInt16(port))
        let completed = expectation(description: "Complete TCP exchange")
        let bytes = Data("apple-tv".utf8)
        var received = Data()

        func receiveMore() {
            connection.receive(maximumLength: 3) { data, eof, error in
                XCTAssertNil(error)
                if let data {
                    XCTAssertLessThanOrEqual(data.count, 3)
                    received.append(data)
                }
                if eof || error != nil {
                    XCTAssertEqual(received, bytes)
                    completed.fulfill()
                } else {
                    receiveMore()
                }
            }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(bytes) { error in
                    XCTAssertNil(error)
                    receiveMore()
                }
            case .failed(let error):
                XCTFail(error.localizedDescription)
                completed.fulfill()
            default:
                break
            }
        }
        connection.start(queue: .main)
        wait(for: [completed], timeout: 8)
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private final class EchoAndClose: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
            context.close(promise: nil)
        }
    }
}
