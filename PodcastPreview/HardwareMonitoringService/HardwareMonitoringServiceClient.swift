import Foundation
import PodcastPreviewCore
import ServiceManagement
import os.log

final class HardwareMonitoringServiceClient {
    private static let liveRequestTimeout: TimeInterval = 4.0
    private static let collectorSnapshotRequestTimeout: TimeInterval = 12.0
    private static let historyRequestTimeout: TimeInterval = 20.0

    private let logger = Logger(
        subsystem: HardwareMonitoringServiceConstants.mainAppBundleID,
        category: "HardwareMonitoringServiceClient"
    )
    private let connections = ConnectionState()

    private var activeMachServiceName: String {
        if HardwareMonitoringServiceAvailability.usesSMAppServiceDaemon {
            return HardwareMonitoringServiceConstants.modernMachServiceName
        }
        if HardwareMonitoringServiceAvailability.usesLegacyPrivilegedHelper {
            return HardwareMonitoringServiceConstants.legacyMachServiceName
        }
        return HardwareMonitoringServiceConstants.legacyLaunchAgentLabel
    }

    var isSupportedPlatform: Bool {
        HardwareMonitoringServiceAvailability.isSupportedOS
    }

    var isSupportedAndAvailable: Bool {
        HardwareMonitoringServiceAvailability.isSupportedOS
    }

    func isServiceReachableSynchronously(timeout: TimeInterval = 0.5) -> Bool {
        guard isSupportedAndAvailable else {
            return false
        }

        let semaphore = DispatchSemaphore(value: 0)
        var reachable = false
        fetchStatus { snapshot in
            reachable = snapshot != nil
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return false }
        return reachable
    }

    deinit {
        invalidate()
    }

    nonisolated func invalidate() {
        connections.take()?.invalidate()
    }

    func fetchStatus(completion: @escaping (HardwareCollectorStatusSnapshot?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.fetchStatus(reply)
        }
    }

    func startMonitoring(completion: @escaping (HardwareCollectorStatusSnapshot?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.startMonitoring(reply)
        }
    }

    func stopMonitoring(completion: @escaping (HardwareCollectorStatusSnapshot?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.stopMonitoring(reply)
        }
    }

    func setCollectionProfile(
        _ profile: HardwareCollectionProfile,
        completion: @escaping (HardwareCollectorStatusSnapshot?) -> Void
    ) {
        let request = HardwareCollectionProfileRequest(profile: profile)
        send(request, timeout: Self.liveRequestTimeout, completion: completion) { proxy, data, reply in
            proxy.setCollectionProfile(data, reply: reply)
        }
    }

    func fetchLatestTelemetryFrame(completion: @escaping (HardwareTelemetryFrame?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.fetchLatestTelemetryFrame(reply)
        }
    }

    func fetchCollectorSnapshot(completion: @escaping (HardwareCollectorLiveSnapshot?) -> Void) {
        performDecodedRequest(timeout: Self.collectorSnapshotRequestTimeout, completion: completion) { proxy, reply in
            proxy.fetchCollectorSnapshot(reply)
        }
    }

    func fetchPollingSnapshot(completion: @escaping (HardwareCollectorPollingSnapshot?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.fetchPollingSnapshot(reply)
        }
    }

    func fetchDashboardFrame(completion: @escaping (HardwareDashboardFrame?) -> Void) {
        performDecodedRequest(completion: completion) { proxy, reply in
            proxy.fetchDashboardFrame(reply)
        }
    }

    func fetchAvailableDevices(
        deviceKind: HardwareDeviceKind? = nil,
        in range: DateInterval,
        completion: @escaping ([HardwareHistoryDeviceIdentity]?) -> Void
    ) {
        let request = HardwareAvailableDevicesRequest(
            deviceKind: deviceKind,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end)
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchAvailableDevices(data, reply: reply)
        }
    }

    func fetchMetricTimeline(
        for key: HardwareMetricKey,
        in range: DateInterval,
        bucketIntervalSeconds: Int = 60,
        completion: @escaping ([HardwareHistoryMetricBucket]?) -> Void
    ) {
        let request = HardwareMetricTimelineRequest(
            key: key,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            bucketIntervalSeconds: bucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchMetricTimeline(data, reply: reply)
        }
    }

    func fetchDeviceMetricTimeline(
        for key: HardwareDeviceMetricKey,
        deviceID: String,
        deviceKind: HardwareDeviceKind,
        in range: DateInterval,
        bucketIntervalSeconds: Int = 60,
        completion: @escaping ([HardwareHistoryMetricBucket]?) -> Void
    ) {
        let request = HardwareDeviceMetricTimelineRequest(
            key: key,
            deviceID: deviceID,
            deviceKind: deviceKind,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            bucketIntervalSeconds: bucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchDeviceMetricTimeline(data, reply: reply)
        }
    }

    func fetchMetricInsight(
        for key: HardwareMetricKey,
        in range: DateInterval,
        summaryBucketIntervalSeconds: Int = 3600,
        completion: @escaping (HardwareMetricInsight?) -> Void
    ) {
        let request = HardwareMetricInsightRequest(
            key: key,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            summaryBucketIntervalSeconds: summaryBucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchMetricInsight(data, reply: reply)
        }
    }

    /// Uses the same tiered summary bucket widths as ``HardwareInsightsService`` (via ``HardwareInsightWindow/insightSummaryBucketIntervalSeconds``).
    func fetchMetricInsight(
        for key: HardwareMetricKey,
        window: HardwareInsightWindow,
        anchorDate: Date = Date(),
        completion: @escaping (HardwareMetricInsight?) -> Void
    ) {
        let range = window.range(anchoredAt: anchorDate)
        fetchMetricInsight(
            for: key,
            in: range,
            summaryBucketIntervalSeconds: window.insightSummaryBucketIntervalSeconds,
            completion: completion
        )
    }

    func fetchDeviceMetricInsight(
        for key: HardwareDeviceMetricKey,
        deviceID: String,
        deviceKind: HardwareDeviceKind,
        in range: DateInterval,
        summaryBucketIntervalSeconds: Int = 3600,
        completion: @escaping (HardwareMetricInsight?) -> Void
    ) {
        let request = HardwareDeviceMetricInsightRequest(
            key: key,
            deviceID: deviceID,
            deviceKind: deviceKind,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            summaryBucketIntervalSeconds: summaryBucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchDeviceMetricInsight(data, reply: reply)
        }
    }

    func fetchDeviceMetricInsight(
        for key: HardwareDeviceMetricKey,
        deviceID: String,
        deviceKind: HardwareDeviceKind,
        window: HardwareInsightWindow,
        anchorDate: Date = Date(),
        completion: @escaping (HardwareMetricInsight?) -> Void
    ) {
        let range = window.range(anchoredAt: anchorDate)
        fetchDeviceMetricInsight(
            for: key,
            deviceID: deviceID,
            deviceKind: deviceKind,
            in: range,
            summaryBucketIntervalSeconds: window.insightSummaryBucketIntervalSeconds,
            completion: completion
        )
    }

    func fetchProcessTimeline(
        for identity: PersistedProcessIdentity,
        in range: DateInterval,
        bucketIntervalSeconds: Int = 3600,
        completion: @escaping ([ProcessHistoryBucket]?) -> Void
    ) {
        let request = HardwareProcessTimelineRequest(
            identity: identity,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            bucketIntervalSeconds: bucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchProcessTimeline(data, reply: reply)
        }
    }

    func fetchProcessSummary(
        for identity: PersistedProcessIdentity,
        in range: DateInterval,
        bucketIntervalSeconds: Int = 3600,
        completion: @escaping (ProcessHistorySummary?) -> Void
    ) {
        let request = HardwareProcessSummaryRequest(
            identity: identity,
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            bucketIntervalSeconds: bucketIntervalSeconds
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchProcessSummary(data, reply: reply)
        }
    }

    func fetchEvents(
        in range: DateInterval,
        categories: [HardwareEventCategory]? = nil,
        limit: Int = 96,
        completion: @escaping ([HardwareTimelineEvent]?) -> Void
    ) {
        let request = HardwareEventsRequest(
            range: HardwareMonitoringQueryRange(start: range.start, end: range.end),
            categories: categories,
            limit: limit
        )
        send(request, completion: completion) { proxy, data, reply in
            proxy.fetchEvents(data, reply: reply)
        }
    }

    private func send<Request: Encodable, Reply: Decodable>(
        _ request: Request,
        timeout: TimeInterval = HardwareMonitoringServiceClient.historyRequestTimeout,
        completion: @escaping (Reply?) -> Void,
        operation: (HardwareMonitoringXPCProtocol, Data, @escaping (Data?) -> Void) -> Void
    ) {
        guard isSupportedAndAvailable else {
            completion(nil)
            return
        }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(request) else {
            completion(nil)
            return
        }

        performDecodedRequest(timeout: timeout, completion: completion) { proxy, reply in
            operation(proxy, data, reply)
        }
    }

    private func performDecodedRequest<Reply: Decodable>(
        timeout: TimeInterval = HardwareMonitoringServiceClient.liveRequestTimeout,
        completion: @escaping (Reply?) -> Void,
        operation: (HardwareMonitoringXPCProtocol, @escaping (Data?) -> Void) -> Void
    ) {
        guard isSupportedAndAvailable else {
            completion(nil)
            return
        }

        let privileged = HardwareMonitoringServiceAvailability.usesSMAppServiceDaemon
            || HardwareMonitoringServiceAvailability.usesLegacyPrivilegedHelper
        let connection = connections.current(name: activeMachServiceName, privileged: privileged, logger: logger)
        let lock = NSLock()
        var pending: ((Reply?) -> Void)? = completion

        func takeCompletion() -> ((Reply?) -> Void)? {
            lock.withLock {
                defer { pending = nil }
                return pending
            }
        }

        let timeoutTask = DispatchWorkItem { [logger] in
            guard let completion = takeCompletion() else { return }
            logger.error("Hardware monitoring XPC request timed out after \(timeout, format: .fixed(precision: 1))s")
            completion(nil)
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak connections, weak connection, logger] error in
            guard let completion = takeCompletion() else { return }
            timeoutTask.cancel()
            if let connection { connections?.take(ifCurrent: connection)?.invalidate() }
            logger.error("Hardware monitoring XPC error: \(String(describing: error as NSError))")
            completion(nil)
        }) as? HardwareMonitoringXPCProtocol else {
            connections.take(ifCurrent: connection)?.invalidate()
            takeCompletion()?(nil)
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutTask)
        operation(proxy) { data in
            let decoded = data.flatMap { try? PropertyListDecoder().decode(Reply.self, from: $0) }
            guard let completion = takeCompletion() else { return }
            timeoutTask.cancel()
            completion(decoded)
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

        func current(name: String, privileged: Bool, logger: Logger) -> NSXPCConnection {
            lock.withLock {
                if let connection { return connection }
                let connection = NSXPCConnection(machServiceName: name, options: privileged ? .privileged : [])
                connection.remoteObjectInterface = NSXPCInterface(with: HardwareMonitoringXPCProtocol.self)
                connection.invalidationHandler = { [weak self, weak connection] in
                    guard let connection, self?.take(ifCurrent: connection) != nil else { return }
                    logger.error("Hardware monitoring XPC connection invalidated")
                }
                connection.interruptionHandler = { [weak self, weak connection] in
                    guard let connection, let stale = self?.take(ifCurrent: connection) else { return }
                    stale.invalidate()
                    logger.error("Hardware monitoring XPC connection interrupted")
                }
                connection.resume()
                self.connection = connection
                return connection
            }
        }
    }
}
