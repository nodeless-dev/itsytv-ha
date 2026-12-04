import Foundation
#if canImport(Network)
import Network

typealias EngineTCPConnection = NWConnection

extension NWConnection {
    convenience init(host: String, port: UInt16) {
        self.init(host: .init(host), port: .init(integerLiteral: port), using: .tcp)
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        send(content: data, completion: .contentProcessed { completion($0) })
    }

    func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, eof, error in
            completion(data, eof, error)
        }
    }
}
#else
import NIOCore
import NIOPosix

final class EngineTCPConnection {
    enum State {
        case ready
        case failed(Error)
        case cancelled
    }

    private typealias Read = (Data?, Bool, Error?) -> Void
    private let host: String
    private let port: UInt16
    private var channel: Channel?
    private var queue: DispatchQueue = .main
    private var buffer = Data()
    private var read: (Int, Read)?
    private var terminal: Result<Void, Error>?
    private var cancelled = false
    var stateUpdateHandler: ((State) -> Void)?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// The caller and all callbacks use the same serial queue.
    func start(queue: DispatchQueue) {
        self.queue = queue
        let handler = Receiver(owner: self)
        ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(5))
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }
            .connect(host: host, port: Int(port))
            .whenComplete { result in
                queue.async {
                    guard !self.cancelled else {
                        if case let .success(channel) = result { channel.close(promise: nil) }
                        return
                    }
                    switch result {
                    case let .success(channel):
                        self.channel = channel
                        self.stateUpdateHandler?(.ready)
                    case let .failure(error):
                        self.finish(.failure(error))
                        self.stateUpdateHandler?(.failed(error))
                    }
                }
            }
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        guard let channel, !cancelled, terminal == nil else {
            completion(ChannelError.ioOnClosedChannel)
            return
        }
        let bytes = channel.allocator.buffer(bytes: data)
        channel.writeAndFlush(bytes).whenComplete { result in
            self.queue.async {
                switch result {
                case .success: completion(nil)
                case let .failure(error): completion(error)
                }
            }
        }
    }

    func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        guard read == nil else {
            completion(nil, false, POSIXError(.EBUSY))
            return
        }
        if cancelled {
            completion(nil, true, nil)
            return
        }
        read = (maximumLength, completion)
        drain()
        if read != nil { channel?.read() }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        channel?.close(promise: nil)
        channel = nil
        finish(.success(()))
        stateUpdateHandler?(.cancelled)
    }

    private func drain() {
        guard let (maximumLength, completion) = read else { return }
        if !buffer.isEmpty {
            let count = min(maximumLength, buffer.count)
            let data = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            read = nil
            completion(data, false, nil)
        } else if let terminal {
            read = nil
            switch terminal {
            case .success: completion(nil, true, nil)
            case let .failure(error): completion(nil, false, error)
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        if terminal == nil { terminal = result }
        drain()
    }

    private final class Receiver: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        weak var owner: EngineTCPConnection?

        init(owner: EngineTCPConnection) {
            self.owner = owner
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Data(unwrapInboundIn(data).readableBytesView)
            guard let owner else {
                context.close(promise: nil)
                return
            }
            owner.queue.async {
                guard !owner.cancelled else { return }
                owner.buffer.append(bytes)
                owner.drain()
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            guard let owner else { return }
            owner.queue.async { owner.finish(.success(())) }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            if let owner {
                owner.queue.async { owner.finish(.failure(error)) }
            }
            context.close(promise: nil)
        }
    }
}
#endif
