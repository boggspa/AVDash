// File: PowerMetricsServiceClient.swift
// PodcastPreview
// App-side XPC client used to talk to the privileged helper via Mach service.

import Foundation
import os.log

public final class PowerMetricsServiceClient {
    private static let requestTimeout: TimeInterval = 7.0

    private let logger = Logger(subsystem: PowerMetricsServiceConstants.mainAppBundleID, category: "PowerMetricsServiceClient")
    private let connections = ConnectionState()

    public init() {}

    deinit {
        invalidate()
    }

    public var isSupportedAndAvailable: Bool {
        PowerMetricsServiceAvailability.isSupportedOS
    }

    public nonisolated func invalidate() {
        connections.take()?.invalidate()
    }

    /// Connects to the helper and fetches one sample.
    public func fetchPowerMetricsSample(completion: @escaping (Data?) -> Void) {
        performRequest("request", failure: nil, completion: completion) { proxy, reply in
            proxy.fetchPowerMetricsSample(withReply: reply)
        }
    }

    public func ping(completion: @escaping (Bool) -> Void) {
        performRequest("ping", failure: false, completion: completion) { proxy, reply in
            proxy.ping { reply($0 == "pong") }
        }
    }

    public func fetchHealth(completion: @escaping (PowerMetricsHealthSnapshot?) -> Void) {
        performRequest("health", failure: nil, completion: completion) { proxy, reply in
            proxy.fetchHealth { data in
                reply(data.flatMap { try? PropertyListDecoder().decode(PowerMetricsHealthSnapshot.self, from: $0) })
            }
        }
    }

    private func performRequest<Value>(
        _ name: String,
        failure: Value,
        completion: @escaping (Value) -> Void,
        send: (PowerMetricsXPCProtocol, @escaping (Value) -> Void) -> Void
    ) {
        guard isSupportedAndAvailable else {
            completion(failure)
            return
        }

        let connection = connections.current(machServiceName: PowerMetricsServiceConstants.activeMachServiceName, logger: logger)
        let replyLock = NSLock()
        var pending: ((Value) -> Void)? = completion

        func takeCompletion() -> ((Value) -> Void)? {
            replyLock.withLock {
                defer { pending = nil }
                return pending
            }
        }

        let fail = { [weak connections, weak connection, logger] (reason: String) in
            guard let completion = takeCompletion() else { return }
            if let connection {
                connections?.take(ifCurrent: connection)?.invalidate()
            }
            logger.error("PowerMetrics XPC \(name, privacy: .public) \(reason, privacy: .public)")
            completion(failure)
        }

        let timeout = DispatchWorkItem { fail("timed out") }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            timeout.cancel()
            fail("failed: \(error.localizedDescription)")
        }) as? PowerMetricsXPCProtocol else {
            fail("failed to obtain proxy")
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.requestTimeout, execute: timeout)
        send(proxy) { value in
            timeout.cancel()
            takeCompletion()?(value)
        }
    }

    private nonisolated final class ConnectionState: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: NSXPCConnection?

        func take(ifCurrent expected: NSXPCConnection? = nil) -> NSXPCConnection? {
            lock.withLock {
                if let expected, connection !== expected { return nil }
                defer { connection = nil }
                return connection
            }
        }

        func current(machServiceName: String, logger: Logger) -> NSXPCConnection {
            lock.lock()
            defer { lock.unlock() }
            if let connection {
                return connection
            }

            let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: PowerMetricsXPCProtocol.self)
            connection.invalidationHandler = { [weak self, weak connection] in
                guard let connection, self?.take(ifCurrent: connection) != nil else { return }
                logger.error("PowerMetrics XPC connection invalidated")
            }
            connection.interruptionHandler = { [weak self, weak connection] in
                guard let connection, let interrupted = self?.take(ifCurrent: connection) else { return }
                interrupted.invalidate()
                logger.error("PowerMetrics XPC connection interrupted")
            }
            connection.resume()
            self.connection = connection
            return connection
        }
    }
}
