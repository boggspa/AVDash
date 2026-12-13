import Foundation
import Darwin
#if !POWER_METRICS_XPC_TESTS && !POWER_METRICS_DAEMON_TESTS && !POWER_METRICS_REGISTRATION_TESTS
@testable import PodcastPreviewCore
#endif

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else {
        throw TestFailure.failed(message)
    }
}

#if POWER_METRICS_XPC_TESTS
// Run from the repository root in bash or zsh. A single input lets the stand-ins
// below replace Foundation's XPC types for both clients without contacting a helper.
// cat PodcastPreview/PowerMetricsService/{PowerMetricsServiceConstants,PowerMetricsServiceAvailability,PowerMetricsXPCProtocol,PowerMetricsServiceClient}.swift \
//     PodcastPreviewCore/HardwarePowerMetricsProvider.swift PodcastPreviewHardwareAgent/HardwareAgentPowerMetricsBridge.swift \
//     Scripts/power_metrics_hardening_tests.swift | xcrun swift -swift-version 5 -warnings-as-errors -D HARDWARE_JOBBLESS_EMBEDS_CORE -D POWER_METRICS_XPC_TESTS -
private struct NSXPCInterface {
    init(with _: Any.Type) {}
}

private final class TestProxy: NSObject, PowerMetricsXPCProtocol, HardwareAgentPowerMetricsXPCProtocol {
    let fail: (Error) -> Void
    var reply: ((Data?) -> Void)?
    var pingReply: ((String) -> Void)?

    init(fail: @escaping (Error) -> Void) { self.fail = fail }
    func fetchPowerMetricsSample(withReply reply: @escaping (Data?) -> Void) { self.reply = reply }
    func fetchHealth(withReply reply: @escaping (Data?) -> Void) { self.reply = reply }
    func ping(withReply reply: @escaping (String) -> Void) { pingReply = reply }
    func sendError() { fail(TestFailure.failed("Simulated XPC failure")) }
}

private final class NSXPCConnection {
    static var latest: NSXPCConnection!
    var remoteObjectInterface: NSXPCInterface?
    var invalidationHandler: (() -> Void)?
    var interruptionHandler: (() -> Void)?
    var missingProxy = false
    var invalidations = 0
    var proxy: TestProxy!

    init(machServiceName: String, options: Foundation.NSXPCConnection.Options) {
        Self.latest = self
    }

    func resume() {}
    func invalidate() {
        invalidations += 1
        invalidationHandler?()
    }

    func remoteObjectProxyWithErrorHandler(_ fail: @escaping (Error) -> Void) -> Any {
        proxy = TestProxy(fail: fail)
        if missingProxy { return NSObject() }
        return proxy!
    }
}

private final class SampleResults: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = [Data?]()
    var values: [Data?] { lock.withLock { stored } }
    func record(_ data: Data?) { lock.withLock { stored.append(data) } }
}

private func checkClient(
    fetch: @escaping (@escaping @Sendable (Data?) -> Void) -> Void,
    invalidate: () -> Void
) throws {
    let payload = Data([1, 2, 3])
    let results = SampleResults()
    fetch { results.record($0) }
    let old = NSXPCConnection.latest!
    invalidate()
    fetch { value in
        results.record(value)
        NSXPCConnection.latest.proxy.sendError()
    }
    let current = NSXPCConnection.latest!
    old.proxy.sendError()
    old.proxy.reply?(payload)
    old.interruptionHandler?()
    old.invalidationHandler?()
    current.proxy.reply?(payload)
    current.proxy.sendError()
    try require(results.values == [nil, payload], "Each request must deliver only its winning result")
    try require(old !== current && old.invalidations == 1 && current.invalidations == 0, "Stale failures must not reset a replacement")

    current.missingProxy = true
    fetch { value in
        results.record(value)
        current.missingProxy = false
        fetch { results.record($0) }
    }
    let retry = NSXPCConnection.latest!
    try require(retry !== current && current.invalidations == 1, "Failure must detach before a reentrant retry")
    current.proxy.sendError()
    retry.proxy.reply?(payload)
    try require(results.values == [nil, payload, nil, payload] && retry.invalidations == 0, "A late proxy error must not affect the retry")
    retry.interruptionHandler?()
    try require(retry.invalidations == 1, "An interruption must retire its connection")

    for _ in 0..<200 {
        let race = SampleResults()
        fetch { race.record($0) }
        let connection = NSXPCConnection.latest!
        let proxy = connection.proxy!
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            if index.isMultiple(of: 2) { proxy.reply?(payload) } else { proxy.sendError() }
        }
        try require(race.values.count == 1, "Concurrent replies and errors must complete exactly once")
        try require(connection.invalidations == (race.values[0] == nil ? 1 : 0), "Only a winning failure may invalidate")
    }
    invalidate()
}

private func runPowerMetricsHardeningTests() throws {
    var temporary: PowerMetricsServiceClient? = PowerMetricsServiceClient()
    let released = { [weak temporary] in temporary == nil }
    temporary?.ping { _ in temporary = nil }
    let closing = NSXPCConnection.latest!
    DispatchQueue(label: "test.XPC.reply").sync { closing.proxy.pingReply?("pong") }
    try require(released() && closing.invalidations == 1, "Last release in a reply must tear down without retaining the client")

    let app = PowerMetricsServiceClient()
    let agent = HardwareAgentPowerMetricsServiceClient()
    try checkClient(fetch: app.fetchPowerMetricsSample, invalidate: app.invalidate)
    try checkClient(fetch: agent.fetchPowerMetricsSample, invalidate: agent.invalidate)

    let done = DispatchGroup()
    let results = SampleResults()
    let start = ProcessInfo.processInfo.systemUptime
    done.enter()
    app.fetchPowerMetricsSample { results.record($0); done.leave() }
    let old = NSXPCConnection.latest!
    app.invalidate()
    var pings = [Bool]()
    app.ping { pings.append($0) }
    let replacement = NSXPCConnection.latest!
    replacement.proxy.pingReply?("pong")
    replacement.proxy.sendError()
    let snapshot = PowerMetricsHealthSnapshot(isSampling: true)
    let encodedSnapshot = try PropertyListEncoder().encode(snapshot)
    var fields = try PropertyListSerialization.propertyList(from: encodedSnapshot, format: nil) as! [String: Any]
    func decodeHealth() throws -> PowerMetricsHealthSnapshot {
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        return try PropertyListDecoder().decode(PowerMetricsHealthSnapshot.self, from: data)
    }
    try require(!snapshot.requiresHelperUpdate, "A current, busy helper must remain registered")
    fields.removeValue(forKey: "helperRevision")
    let legacy = try decodeHealth()
    try require(legacy.isSampling && legacy.requiresHelperUpdate, "A reachable pre-revision daemon needs an upgrade")
    fields["helperRevision"] = PowerMetricsHealthSnapshot.currentHelperRevision + 1
    let newer = try decodeHealth()
    try require(!newer.requiresHelperUpdate, "Do not downgrade a newer daemon")
    var health = [PowerMetricsHealthSnapshot?]()
    app.fetchHealth { health.append($0) }
    replacement.proxy.reply?(try PropertyListEncoder().encode(snapshot))
    app.fetchHealth { health.append($0) }
    replacement.proxy.reply?(Data())
    try require(pings == [true] && health == [snapshot, nil], "Ping and health must preserve their reply semantics")

    done.enter()
    agent.fetchPowerMetricsSample { results.record($0); done.leave() }
    let live = NSXPCConnection.latest!
    try require(done.wait(timeout: .now() + 12) == .success, "Both timeouts must deliver a result")
    try require(ProcessInfo.processInfo.systemUptime - start >= 6.99, "Requests must keep their seven-second timeout")
    old.proxy.reply?(Data())
    live.proxy.reply?(Data())
    try require(results.values == [nil, nil], "A timeout must win over a late reply")
    try require(old.invalidations == 1 && replacement.invalidations == 0 && live.invalidations == 1, "Timeout must only retire its original connection")
}
#elseif POWER_METRICS_REGISTRATION_TESTS
private final class SMAppService {
    enum Status { case enabled, notRegistered, requiresApproval }
    static let instance = SMAppService()
    static func daemon(plistName: String) -> SMAppService { instance }
    var status: Status = .enabled
    var registrations = 0
    var removals = 0

    func unregister() throws {
        removals += 1
        status = .notRegistered
    }

    func register() throws {
        registrations += 1
        if registrations < 3 { throw TestFailure.failed("Old job is still exiting") }
        status = .enabled
    }
}

private final class PowerMetricsServiceClient {
    static var healthChecks = 0
    static var pending: ((PowerMetricsHealthSnapshot?) -> Void)?
    static let ready = DispatchSemaphore(value: 0)

    func invalidate() {}
    func ping(completion: @escaping (Bool) -> Void) { preconditionFailure("Unexpected ping") }
    func fetchHealth(completion: @escaping (PowerMetricsHealthSnapshot?) -> Void) {
        Self.healthChecks += 1
        if Self.healthChecks == 1 {
            Self.pending = completion
            Self.ready.signal()
        } else {
            completion(PowerMetricsHealthSnapshot(isSampling: true))
        }
    }
}

private func runPowerMetricsHardeningTests() throws {
    let service = SMAppService.instance
    let done = DispatchSemaphore(value: 0)
    let previous = try JSONDecoder().decode(PowerMetricsHealthSnapshot.self, from: Data(
        #"{"isSampling":true,"consecutiveFailureCount":0,"lastPayloadTopLevelKeys":[]}"#.utf8
    ))
    func start(expectSuccess: Bool) {
        PowerMetricsServiceRegistrar().registerIfNeeded { result in
            precondition(((try? result.get()) != nil) == expectSuccess)
            done.signal()
        }
    }
    start(expectSuccess: true)
    try require(PowerMetricsServiceClient.ready.wait(timeout: .now() + 2) == .success, "Missing initial health check")
    start(expectSuccess: true)
    PowerMetricsServiceClient.pending?(previous)
    PowerMetricsServiceClient.pending = nil
    for _ in 0..<2 {
        try require(done.wait(timeout: .now() + 4) == .success, "Registration did not finish for both callers")
    }
    try require(service.removals == 1 && service.registrations == 3, "Retry registration without repeating removal")
    try require(PowerMetricsServiceClient.healthChecks == 2, "Use a single pre- and post-upgrade health check")
    service.status = .requiresApproval
    start(expectSuccess: false)
    try require(done.wait(timeout: .now() + 2) == .success, "Approval requirement must stop retries")
    try require(service.removals == 1 && service.registrations == 3, "Do not modify a service awaiting approval")
}
#elseif POWER_METRICS_DAEMON_TESTS
private enum PowerMetricsServiceConstants {
    static let activeHelperBundleID = "local.powerFixture"
    static let powermetricsPath = "/bin/sh"
    private static let lock = NSLock()
    private static var runs = 0
    static var runCount: Int { lock.withLock { runs } }
    static var powermetricsArgs: [String] {
        let run = lock.withLock { runs += 1; return runs }
        let script = #"""
        /bin/sleep 0.2
        printf '%s' '<plist version="1.0"><dict><key>processor</key><dict><key>combined_power</key><real>12000</real></dict><key>thermal</key><dict><key>pad</key><string>'
        for part in a b c d; do
            printf '%65536s' '' | /usr/bin/tr ' ' "$part"
            printf '%65536s' '' | /usr/bin/tr ' ' y >&2
        done
        printf '%s' 'END</string></dict></dict></plist>'
        printf 'stderr-%s-END' "$1" >&2
        if [ "$1" = 2 ]; then exit 42; fi
        """#
        return ["-c", script, "fixture", String(run)]
    }
}

private func runPowerMetricsHardeningTests() throws {
    let daemon = PowerMetricsServiceDaemon()
    func health() throws -> PowerMetricsHealthSnapshot {
        let ready = DispatchSemaphore(value: 0)
        var payload: Data?
        daemon.fetchHealth { payload = $0; ready.signal() }
        try require(ready.wait(timeout: .now() + 2) == .success, "Health read timed out")
        return try PropertyListDecoder().decode(PowerMetricsHealthSnapshot.self, from: payload ?? Data())
    }

    var previousID: String?
    for run in 1...3 {
        if run > 1 { Thread.sleep(forTimeInterval: 4.55) }
        let prior = try health()
        try require(!prior.requiresHelperUpdate, "Live daemon must advertise its revision before and after sampling")
        let done = DispatchGroup()
        var replies = [Data?]()
        for _ in 0..<32 {
            done.enter()
            daemon.fetchPowerMetricsSample { replies.append($0); done.leave() }
        }
        var sampling = prior
        sampling.isSampling = true
        for _ in 0..<100 {
            if done.wait(timeout: .now() + 0.005) == .success { break }
            let observed = try health()
            if !observed.isSampling { break }
            try require(observed == sampling, "Health must not mix diagnostics from different runs")
        }
        try require(done.wait(timeout: .now() + 2) == .success, "Sample delivery timed out")
        let result = try health()
        let data = replies.first.flatMap { $0 } ?? Data()
        let cached = DispatchSemaphore(value: 0)
        daemon.fetchPowerMetricsSample { replies.append($0); cached.signal() }
        try require(cached.wait(timeout: .now() + 1) == .success && PowerMetricsServiceConstants.runCount == run, "Cache hit must not start another process")
        let cachedHealth = try health()
        try require(cachedHealth == result && !result.isSampling, "Cache hits must not advance health or count another failure")
        try require(replies.count == 33 && replies.allSatisfy { $0 == data }, "Coalesced and cached callers must get identical data")
        let tail = "stderr-\(run)-END"
        try require(result.lastStderrSuffix == String(repeating: "y", count: 4096 - tail.count) + tail, "Stderr must drain through EOF")
        let payload = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let processor = payload?["processor"] as? [String: Any]
        if run == 2 {
            try require(processor?.isEmpty == true && (payload?["diagnostic"] as? [String: String])?["reason"] == "powermetrics-exit-42", "Failed refresh must not replay prior watts")
            try require(result.consecutiveFailureCount == 1 && result.lastFailureReason == "powermetrics-exit-42" && result.lastUsableSampleDate == prior.lastUsableSampleDate, "Failure must preserve the last usable date")
        } else {
            let sampleID = payload?["sample_id"] as? String
            try require(sampleID != nil && sampleID != previousID && processor?["combined_power"] as? Double == 12_000, "Distinct successful runs must have distinct IDs even at equal power")
            previousID = sampleID
            let pad = ["a", "b", "c", "d"].map { String(repeating: $0, count: 65536) }.joined() + "END"
            try require((payload?["thermal"] as? [String: String])?["pad"] == pad, "Stdout must drain in order through EOF")
            try require(result.consecutiveFailureCount == 0 && result.lastFailureReason == nil && result.lastUsableSampleDate == result.lastSampleDate, "Successful refresh must reset diagnostics")
        }
    }
}
#else
private func requireApprox(_ actual: Double?, _ expected: Double, accuracy: Double = 0.0001, _ message: String) throws {
    guard let actual, abs(actual - expected) <= accuracy else {
        throw TestFailure.failed("\(message) expected \(expected), got \(String(describing: actual))")
    }
}

private func plistData(_ root: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
}

private final class DelayedPowerProvider: @unchecked Sendable {
    typealias Reply = @Sendable (Data?) -> Void
    private let lock = NSLock()
    private var requests = [Reply]()

    func fetch(_ reply: @escaping Reply) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(reply)
    }

    var replies: [Reply] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private func waitFor(_ description: String, until condition: () -> Bool) throws {
    let limit = ProcessInfo.processInfo.systemUptime + 5
    while !condition() {
        try require(ProcessInfo.processInfo.systemUptime < limit, "Timed out waiting for \(description)")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

private func checkDelayedPowerRequests(payload: Data) throws {
    let provider = DelayedPowerProvider()
    let sampler = PowerStatsSampler(powerMetricsProvider: .init { provider.fetch($0) })
    sampler.initializeForExternalClock()
    defer { sampler.stop() }
    try waitFor("first request") { provider.replies.count == 1 }
    sampler.stop()
    sampler.initializeForExternalClock()
    try waitFor("new session") { provider.replies.count == 2 }
    provider.replies[0](payload)
    for _ in 0..<50 { sampler.triggerSample() }
    provider.replies[1](payload)
    provider.replies[1](nil)
    try waitFor("live reading") { sampler.sampleStatus == .live }
    try require(provider.replies.count == 2, "Overlapping ticks should share the in-flight request")
    try require(sampler.combinedPowerSeries.samples.count == 1, "Late and duplicate replies must be ignored")
    sampler.triggerSample()
    try waitFor("failed request") { provider.replies.count == 3 }
    provider.replies[2](nil)
    try waitFor("stale reading") { sampler.sampleStatus == .stale }
    try require(sampler.latestSnapshot?.metric(.combinedPowerWatts) == nil, "Do not store stale power as a measurement")
    try require(sampler.combinedPowerSeries.latestSample?.value == nil, "A failed sample is a gap")
    sampler.triggerSample()
    try waitFor("recovery request") { provider.replies.count == 4 }
    provider.replies[3](payload)
    try waitFor("recovered reading") { sampler.sampleStatus == .live }
    try require(sampler.cumulativeCombinedEnergyWh == 0, "Do not integrate energy across failed samples")
}

private func checkHelperSampleReuse() throws {
    let provider = DelayedPowerProvider()
    let sampler = PowerStatsSampler(powerMetricsProvider: .init { provider.fetch($0) })
    sampler.initializeForExternalClock()
    defer { sampler.stop() }

    func reading(_ id: String) throws -> Data {
        try plistData([
            "sample_id": id,
            "processor": ["combined_power": 12_000.0, "per_core_frequencies_hz": [2_000_000_000.0]],
            "gpu": ["freq_hz": 1_200_000_000.0]
        ])
    }

    var index = 0
    func deliver(_ payload: Data) throws {
        if index > 0 { sampler.triggerSample() }
        try waitFor("power request \(index)") { provider.replies.count == index + 1 }
        let previous = sampler.latestSnapshot?.timestamp
        provider.replies[index](payload)
        try waitFor("power reply \(index)") { sampler.latestSnapshot?.timestamp != previous }
        index += 1
    }

    let first = try reading("first")
    try deliver(first)
    let initial = sampler.latestReadingsSnapshot
    try deliver(first)
    try require(sampler.sampleStatus == .live && sampler.latestReadingsSnapshot == initial, "Reuse must preserve the original reading and its dates")
    try require(sampler.combinedPowerSeries.samples.count == 1 && sampler.cumulativeEnergySeries.samples.count == 1, "Cache hits must not add power or energy samples")
    try require(sampler.perCoreFrequencySeries.first?.samples.count == 1 && sampler.gpuFrequencySeries.samples.count == 1, "Cache hits must not add frequency samples")
    try require(sampler.latestSnapshot?.metric(.combinedPowerWatts) == nil && sampler.cumulativeCombinedEnergyWh == 0, "A replay must not publish watts or accrue energy")

    let second = try reading("second")
    try deliver(second)
    let energy = sampler.cumulativeCombinedEnergyWh
    let lastGood = sampler.lastUsablePowerSampleDate
    try require(sampler.combinedPowerSeries.observedValues() == [12, 12] && energy > 0, "Equal watts from distinct runs are new measurements")
    let failure = try plistData(["processor": [:], "gpu": [:], "diagnostic": ["reason": "powermetrics-exit-1"]])
    try require(!PowerStatsSampler.hasUsableReadings(inPowerMetricsPayload: failure), "A failed refresh must be unusable")
    try deliver(failure)
    try require(sampler.sampleStatus == .stale && sampler.latestReadingsSnapshot?.combinedPowerWatts == 12, "A failed refresh should keep the last watts for display")
    try require(sampler.powerSampleFailureReason == "powermetrics-exit-1" && sampler.lastUsablePowerSampleDate == lastGood, "A failure must preserve the last good date and report its reason")
    try require(sampler.latestSnapshot?.metric(.combinedPowerWatts) == nil && sampler.combinedPowerSeries.latestSample?.value == nil, "A failed refresh must leave a gap")
    try deliver(second)
    try require(sampler.sampleStatus == .stale && sampler.combinedPowerSeries.samples.count == 3, "An old reply cannot recover a failed refresh")
    try deliver(reading("recovered"))
    try require(sampler.sampleStatus == .live && sampler.powerSampleFailureReason == nil, "A successful refresh must restore live power")
    try require(sampler.combinedPowerSeries.samples.map(\.value) == [12, 12, nil, 12] && sampler.cumulativeCombinedEnergyWh == energy, "Recovery must not integrate through a gap")

    let legacy = try plistData(["generated_by": "PowerMetricsServiceDaemon normalized", "processor": ["cpu_power": 6_000.0]])
    try deliver(legacy)
    let legacyReading = sampler.latestReadingsSnapshot
    try deliver(legacy)
    try require(legacyReading?.combinedPowerWatts == 6 && sampler.latestReadingsSnapshot == legacyReading, "An identical cached legacy helper payload should count once")
    try require(sampler.combinedPowerSeries.observedValues() == [12, 12, 12, 6], "Legacy helper reuse must not append another measurement")
}

private func runPowerMetricsHardeningTests() throws {
    let appleSilicon = try plistData([
        "processor": [
            "cpu_power": 12_600.0,
            "gpu_power": 2_300.0,
            "ane_power": 400.0,
            "combined_power": 15_300.0,
            "clusters": [
                ["cpus": [["cpu": 0, "freq_hz": 2_064_000_000.0], ["cpu": 1, "freq_hz": 2_150_000_000.0]]],
                ["cpus": [["cpu": 2, "freq_hz": 3_220_000_000.0]]]
            ]
        ],
        "gpu": ["freq_hz": 1_200_000_000.0]
    ])
    let appleReadings = PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: appleSilicon, source: "apple-fixture")
    try requireApprox(appleReadings?.cpuPowerWatts, 12.6, "Apple Silicon CPU power should decode from milliwatts")
    try requireApprox(appleReadings?.gpuPowerWatts, 2.3, "Apple Silicon GPU power should decode from milliwatts")
    try requireApprox(appleReadings?.anePowerWatts, 0.4, "Apple Silicon ANE power should decode from milliwatts")
    try requireApprox(appleReadings?.combinedPowerWatts, 15.3, "Apple Silicon combined power should decode from milliwatts")
    try requireApprox(appleReadings?.gpuFrequencyMHz, 1_200, "GPU freq_hz should be converted to MHz")
    try require(appleReadings?.perCoreFrequenciesHz == [2_064_000_000.0, 2_150_000_000.0, 3_220_000_000.0], "Cluster per-core frequencies should preserve CPU indexes")
    try require(appleReadings?.sampleStatus == .live, "Parsed usable payloads should be live")
    try require(appleReadings?.source == "apple-fixture", "Parsed payload should preserve source")
    try checkDelayedPowerRequests(payload: appleSilicon)
    try checkHelperSampleReuse()

    let intelPackage = try plistData([
        "processor": [
            "package_watts": 42.5,
            "packages": [
                ["cores": [
                    ["cpus": [["cpu": 0, "freq_hz": 3_200_000_000.0]]],
                    ["cpus": [["cpu": 1, "freq_hz": 3_180_000_000.0]]]
                ]]
            ]
        ],
        "gpu": [:]
    ])
    let intelReadings = PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: intelPackage, source: "intel-fixture")
    try requireApprox(intelReadings?.cpuPowerWatts, 42.5, "Intel package watts should backfill CPU watts")
    try requireApprox(intelReadings?.combinedPowerWatts, 42.5, "Intel package watts should backfill combined watts")
    try require(intelReadings?.perCoreFrequenciesHz == [3_200_000_000.0, 3_180_000_000.0], "Intel package frequencies should decode")

    let allZero = try plistData([
        "processor": [
            "cpu_power": 0.0,
            "gpu_power": 0.0,
            "ane_power": 0.0,
            "combined_power": 0.0,
            "per_core_frequencies_hz": [0.0, 0.0]
        ],
        "gpu": ["freq_hz": 0.0]
    ])
    try require(PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: allZero) == nil, "All-zero diagnostic payloads should be unusable")
    try require(!PowerStatsSampler.hasUsableReadings(inPowerMetricsPayload: allZero), "All-zero diagnostic payloads should not be usable")

    let sparseFrequencies = try plistData([
        "processor": [
            "per_core_frequencies_hz": [0.0, 2_000_000_000.0, -1.0, 11_000_000_000.0]
        ],
        "gpu": [:]
    ])
    let sparseReadings = PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: sparseFrequencies)
    try require(sparseReadings?.perCoreFrequenciesHz == [0.0, 2_000_000_000.0, 0.0, 0.0], "Sparse per-core frequencies should keep usable values and zero invalid slots")

    var nulTerminated = appleSilicon
    nulTerminated.append(contentsOf: [0, 0, 0])
    try require(PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: nulTerminated) != nil, "Trailing NUL bytes should be ignored")

    let outliers = try plistData([
        "processor": [
            "cpu_power": -1.0,
            "combined_power": 1_500_000.0,
            "per_core_frequencies_hz": [Double.infinity, Double.nan, 11_000_000_000.0]
        ],
        "gpu": ["freq_hz": 11_000_000_000.0]
    ])
    try require(PowerStatsSampler._testReadingsSnapshot(fromPowerMetricsPayload: outliers) == nil, "NaN, inf, negative, impossible GHz, and watt outliers should be rejected")

    let legacySnapshot = try plistData([
        "cpuPowerWatts": 3.4,
        "combinedPowerWatts": 5.6,
        "peakCombinedPowerWatts": 7.8,
        "cumulativeCombinedEnergyWh": 0.12,
        "perCoreFrequenciesHz": [2_000_000_000.0]
    ])
    let decodedLegacySnapshot = try PropertyListDecoder().decode(PowerStatsSampler.ReadingsSnapshot.self, from: legacySnapshot)
    try require(decodedLegacySnapshot.sampleStatus == .live, "Older readings snapshots should decode as live by default")
    try requireApprox(decodedLegacySnapshot.combinedPowerWatts, 5.6, "Older readings snapshots should preserve power values")
}
#endif

do {
    try runPowerMetricsHardeningTests()
    print("Power Metrics hardening tests passed")
} catch {
    fputs("Power Metrics hardening tests failed: \(error)\n", stderr)
    exit(1)
}
