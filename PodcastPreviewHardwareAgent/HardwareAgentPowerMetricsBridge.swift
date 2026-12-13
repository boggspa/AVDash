import Foundation
import os.log
#if !HARDWARE_JOBBLESS_EMBEDS_CORE
import PodcastPreviewCore
#endif

@objc private protocol HardwareAgentPowerMetricsXPCProtocol {
    func fetchPowerMetricsSample(withReply reply: @escaping (Data?) -> Void)
}

private enum HardwareAgentPowerMetricsConstants {
    static var machServiceName: String {
        if #available(macOS 13.0, *) {
            return "com.chrisizatt.PodcastPreview.PowerMetricsService"
        }
        return "com.chrisizatt.PodcastPreview.PowerMetricsJobBless"
    }

    static let loggingSubsystem = "com.chrisizatt.PodcastPreview.HardwareAgent.PowerMetrics"
}

private final class HardwareAgentPowerMetricsServiceClient: @unchecked Sendable {
    private static let requestTimeout: TimeInterval = 7.0

    private let logger = Logger(
        subsystem: HardwareAgentPowerMetricsConstants.loggingSubsystem,
        category: "Client"
    )
    private let connectionLock = NSLock()
    private var connection: NSXPCConnection?

    deinit {
        invalidate()
    }

    func invalidate() {
        takeConnection()?.invalidate()
    }

    private func takeConnection(ifCurrent expected: NSXPCConnection? = nil) -> NSXPCConnection? {
        connectionLock.withLock {
            if let expected, connection !== expected { return nil }
            defer { connection = nil }
            return connection
        }
    }

    func fetchPowerMetricsSample(completion: @escaping @Sendable (Data?) -> Void) {
        let connection = currentConnection()
        let replyLock = NSLock()
        var pending: (@Sendable (Data?) -> Void)? = completion

        func takeCompletion() -> (@Sendable (Data?) -> Void)? {
            replyLock.withLock {
                defer { pending = nil }
                return pending
            }
        }

        let fail = { [weak self, weak connection] (reason: String) in
            guard let completion = takeCompletion() else { return }
            if let connection {
                self?.takeConnection(ifCurrent: connection)?.invalidate()
            }
            self?.logger.error("Power metrics XPC request \(reason, privacy: .public)")
            completion(nil)
        }

        let timeout = DispatchWorkItem { fail("timed out") }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            timeout.cancel()
            fail("failed: \(error.localizedDescription)")
        }) as? HardwareAgentPowerMetricsXPCProtocol else {
            fail("failed to obtain proxy")
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.requestTimeout, execute: timeout)
        proxy.fetchPowerMetricsSample { data in
            timeout.cancel()
            takeCompletion()?(data)
        }
    }

    private func currentConnection() -> NSXPCConnection {
        connectionLock.withLock {
            if let connection {
                return connection
            }

            let connection = NSXPCConnection(
                machServiceName: HardwareAgentPowerMetricsConstants.machServiceName,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: HardwareAgentPowerMetricsXPCProtocol.self)
            connection.invalidationHandler = { [weak self, weak connection] in
                guard let self, let connection else { return }
                _ = self.takeConnection(ifCurrent: connection)
            }
            connection.interruptionHandler = { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.takeConnection(ifCurrent: connection)?.invalidate()
            }
            connection.resume()
            self.connection = connection
            return connection
        }
    }
}

enum HardwareAgentPowerMetricsProvider {
    private static let client = HardwareAgentPowerMetricsServiceClient()

    static let live = HardwarePowerMetricsProvider { completion in
        client.fetchPowerMetricsSample(completion: completion)
    }
}
