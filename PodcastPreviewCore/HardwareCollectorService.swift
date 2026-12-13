#if os(macOS)
//
//  HardwareCollectorService.swift
//  PodcastPreview
//
//  Created by Chris Izatt on 24/03/2026.
//

import Foundation
import Darwin
import IOKit.ps

// Compare the value snapshot itself. Array and dictionary storage is shared
// until mutation. This also includes changes beyond the first ten processes,
// network settings, and media updates that keep the same session count.
struct HardwareDashboardFrameSignature: Equatable {
    let snapshot: HardwareCollectorPollingSnapshot
}

@MainActor
public final class HardwareStatsDemandToken {
    private var invalidationHandler: (() -> Void)?

    public init(_ invalidationHandler: @escaping () -> Void) {
        self.invalidationHandler = invalidationHandler
    }

    public func invalidate() {
        guard let invalidationHandler else { return }
        self.invalidationHandler = nil
        invalidationHandler()
    }

    deinit {
        invalidationHandler?()
    }
}

@MainActor
public final class HardwareCollectorService {
    public let cpuSampler: CPUStatsSampler
    public let thermalSampler: ThermalStatsSampler
    public let gpuSampler: GPUStatsSampler
    public let gpuIdentityProber: GPUIdentityProber
    public let memoryIdentityProber: MemoryIdentityProber
    public let ramSampler: RAMStatsSampler
    public let storageSampler: StorageStatsSampler
    public let aneSampler: ANEStatsSampler
    public let appSampler: AppStatsSampler
    public let runningAppsSampler: RunningAppsSampler
    public let gpuClientsSampler: GPUClientsSampler
    public let diskIOSampler: DiskIOSampler
    public let networkSampler: NetworkStatsSampler
    public let networkInterfaceSampler: NetworkInterfaceSampler
    public let mediaEngineSampler: MediaEngineStatsSampler
    public let powerStatsSampler: PowerStatsSampler
    public let historyReader: HardwareHistoryReader
    public let processHistoryReader: ProcessHistoryReader
    public let eventReader: HardwareEventReader
    public let insightsService: HardwareInsightsService

    private let historyDatabase: HardwareHistoryDatabase
    private let historyStore: HardwareHistoryStore
    private let processHistoryStore: ProcessHistoryStore
    private let eventStore: HardwareEventStore
    private let environmentObserver: HardwareEnvironmentObserving
    private let trackedProcesses = TrackedProcesses()
    private let trackedAppGPUUsageResolver: TrackedAppGPUUsageResolver
    private var centralSamplingTimer: DispatchSourceTimer?
    private var centralSamplingGeneration: UInt64 = 0
    private var historyPersistenceTimer: DispatchSourceTimer?
    private var collectionRecoveryTimer: DispatchSourceTimer?
    private let samplingQueue = DispatchQueue(label: "com.chrisizatt.PodcastPreview.CollectorHeartbeat", qos: .utility)
    private var baseCollectionProfile: HardwareCollectionProfile = .dashboard
    private var activeCollectionProfile: HardwareCollectionProfile = .dashboard
    private var demandProfiles: [UUID: HardwareCollectionProfile] = [:]
    private var lastSampleTimes: [HardwareCollectorSampleGroup: TimeInterval] = [:]
    private var sampleInFlight = false
    private var isSuspendedForSleep = false
    private var restartAfterSample = false
    private var dashboardFrameSequence: UInt64 = 0
    private var lastDashboardFrameSignature: HardwareDashboardFrameSignature?
    private var reportedStallTimestamp: Date?
    private var lastObservedThermalLabel: String?
    private var lastObservedPowerSource: String?
    private var lastObservedDisplayCount: Int?
    private var lastObservedMediaState: MediaEngineStatsSampler.ActivityState?
    private var lastObservedPowerSampleStatus: PowerSampleStatus?
    private var lastObservedPowerFailureReason: String?
    public private(set) var isHardwareStatsActive = false
    private static let collectionRecoveryWatchdogIntervalSeconds = 30
    private static let collectionStallThresholdMultiplier = 6

    /// App and RAM sampling usually run in the same heartbeat. Reuse one PID
    /// enumeration even if their utility queues race to request it. GPU attribution
    /// uses the most recently completed set and never enumerates on the main actor.
    private final class TrackedProcesses: @unchecked Sendable {
        private let lock = NSLock()
        private var lastRefresh: TimeInterval?
        private var pids: Set<Int32> = []
        private var resolving = false

        func snapshot(refresh: Bool) -> Set<Int32> {
            lock.lock()
            defer { lock.unlock() }
            let now = ProcessInfo.processInfo.systemUptime
            guard refresh, !resolving, lastRefresh.map({ now - $0 >= 0.75 }) ?? true else { return pids }
            resolving = true
            lock.unlock()
            let updated = PodcastPreviewProcessFamilyResolver.processIdentifiers()
            lock.lock()
            pids = updated
            lastRefresh = now
            resolving = false
            return pids
        }
    }

    private final class TrackedAppGPUUsageResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedUsagePercent: Double?

        func replace(usagePercent: Double?) {
            lock.lock()
            defer { lock.unlock() }
            cachedUsagePercent = usagePercent.map { min(max($0, 0), 100) }
        }

        func currentUsagePercent() -> Double? {
            lock.lock()
            defer { lock.unlock() }
            return cachedUsagePercent
        }

        func reset() {
            replace(usagePercent: nil)
        }
    }

    public init(
        powerMetricsProvider: HardwarePowerMetricsProvider? = nil,
        appGPUUsageProvider: HardwareAppGPUUsageProvider? = nil,
        runningApplicationProvider: HardwareRunningApplicationProvider? = nil,
        environmentObserver: HardwareEnvironmentObserving? = nil,
        historyRootURL: URL? = nil
    ) {
        let resolvedHistoryRootURL = historyRootURL ?? Self.preferredHistoryRootURL()
        _ = try? HardwareHistoryDatabase.importAvailableUserHistoryIfNeeded(
            intoRootURL: resolvedHistoryRootURL
        )

        // try! is intentional: failure here means the app support directory is
        // inaccessible, which indicates a fundamental system-level problem.
        let database = try! HardwareHistoryDatabase(
            rootURL: resolvedHistoryRootURL
        )
        let trackedProcessResolver: @Sendable () -> Set<Int32> = { [trackedProcesses] in
            trackedProcesses.snapshot(refresh: true)
        }
        let trackedAppGPUUsageResolver = TrackedAppGPUUsageResolver()
        let resolvedRunningApplicationProvider = runningApplicationProvider ?? HeadlessRunningApplicationProvider.shared
        let resolvedEnvironmentObserver = environmentObserver ?? SystemHardwareEnvironmentObserver()

        let powerStatsSampler = PowerStatsSampler(powerMetricsProvider: powerMetricsProvider)
        self.cpuSampler = CPUStatsSampler()
        self.thermalSampler = ThermalStatsSampler()
        self.gpuSampler = GPUStatsSampler()
        self.gpuIdentityProber = GPUIdentityProber()
        self.memoryIdentityProber = MemoryIdentityProber()
        self.ramSampler = RAMStatsSampler(targetProcessResolver: trackedProcessResolver)
        self.storageSampler = StorageStatsSampler()
        self.aneSampler = ANEStatsSampler(powerSampler: powerStatsSampler)
        self.trackedAppGPUUsageResolver = trackedAppGPUUsageResolver
        self.appSampler = AppStatsSampler(
            targetProcessResolver: trackedProcessResolver,
            targetGPUPercentResolver: { _ in
                trackedAppGPUUsageResolver.currentUsagePercent()
            },
            gpuUsageProvider: appGPUUsageProvider
        )
        self.runningAppsSampler = RunningAppsSampler(runningApplicationProvider: resolvedRunningApplicationProvider)
        self.gpuClientsSampler = GPUClientsSampler(runningApplicationProvider: resolvedRunningApplicationProvider)
        self.diskIOSampler = DiskIOSampler()
        self.networkSampler = NetworkStatsSampler()
        self.networkInterfaceSampler = NetworkInterfaceSampler()
        self.mediaEngineSampler = MediaEngineStatsSampler()
        self.powerStatsSampler = powerStatsSampler
        self.environmentObserver = resolvedEnvironmentObserver
        self.historyDatabase = database
        self.historyStore = HardwareHistoryStore(database: database)
        self.processHistoryStore = ProcessHistoryStore(database: database)
        self.eventStore = HardwareEventStore(database: database)
        self.historyReader = HardwareHistoryReader(database: database)
        self.processHistoryReader = ProcessHistoryReader(database: database)
        self.eventReader = HardwareEventReader(database: database)
        self.insightsService = HardwareInsightsService(historyReader: historyReader)

    }

    public func beginHardwareStatsDemand(_ profile: HardwareCollectionProfile) -> HardwareStatsDemandToken {
        let demandID = UUID()
        demandProfiles[demandID] = profile
        if !isHardwareStatsActive {
            startHardwareStatsMonitoring(profile: .historyOnly)
        }
        refreshActiveCollectionProfile()

        return HardwareStatsDemandToken { [weak self] in
            self?.endHardwareStatsDemand(demandID)
        }
    }

    private func endHardwareStatsDemand(_ demandID: UUID) {
        demandProfiles.removeValue(forKey: demandID)
        refreshActiveCollectionProfile()
    }

    public func startHardwareStatsMonitoring(profile: HardwareCollectionProfile = .dashboard) {
        baseCollectionProfile = profile
        guard !isHardwareStatsActive else {
            refreshActiveCollectionProfile()
            return
        }
        // A stop/start can arrive while a slow probe is still mutating its buffers.
        // Defer reinitialization until that probe has exited the serial queue.
        guard !sampleInFlight else {
            restartAfterSample = true
            return
        }
        refreshActiveCollectionProfile(restartTimer: false)
        isHardwareStatsActive = true
        isSuspendedForSleep = false

        // One-time hardware identity probes (run once on launch, cached for app lifetime)
        gpuIdentityProber.start()
        memoryIdentityProber.start()

        // Samplers with long cadences or independent timer semantics.
        storageSampler.start()
        appSampler.initializeForExternalClock()
        runningAppsSampler.initializeForExternalClock()
        gpuClientsSampler.initializeForExternalClock()
        networkInterfaceSampler.initializeForExternalClock()

        // Samplers that keep their own queues / special-case behavior, but can safely
        // share the collector heartbeat instead of each owning a 1 Hz timer.
        powerStatsSampler.initializeForExternalClock()
        networkSampler.initializeForExternalClock()
        mediaEngineSampler.initializeForExternalClock()

        // Simple-cadence samplers: initialize without individual timers,
        // then drive them from a single shared DispatchSourceTimer below.
        cpuSampler.initialize()
        thermalSampler.initialize()
        gpuSampler.initialize()
        ramSampler.initialize()
        diskIOSampler.initialize()
        aneSampler.initialize()
        // Preserve the initial reading and let the media engine take its first
        // measurement on the next tick after publishing its capability baseline.
        let now = ProcessInfo.processInfo.systemUptime
        lastSampleTimes = Dictionary(uniqueKeysWithValues: HardwareCollectorSampleGroup.allCases.map { ($0, now) })
        lastSampleTimes[.mediaEngine] = nil
        startCollectionRecoveryWatchdog()
        startCentralSamplingTimer()

        startHistoryPersistence()
        startEventMonitoring()
    }

    public func stopHardwareStatsMonitoring() {
        restartAfterSample = false
        guard isHardwareStatsActive else { return }
        isHardwareStatsActive = false
        demandProfiles.removeAll()
        baseCollectionProfile = .historyOnly
        activeCollectionProfile = .historyOnly

        stopEventMonitoring()
        trackedAppGPUUsageResolver.reset()
        stopCollectionRecoveryWatchdog()
        stopCentralSamplingTimer()

        stopHistoryPersistence()
        cpuSampler.stop()
        thermalSampler.stop()
        gpuSampler.stop()
        ramSampler.stop()
        storageSampler.stop()
        aneSampler.stop()
        appSampler.stop()
        runningAppsSampler.stop()
        gpuClientsSampler.stop()
        diskIOSampler.stop()
        networkSampler.stop()
        networkInterfaceSampler.stop()
        mediaEngineSampler.stop()
        powerStatsSampler.stop()
    }

    public var latestTelemetrySnapshot: HardwareSnapshot? {
        var aneSnapshot = aneSampler.latestSnapshot
        // The standalone ANE snapshot is derived from an earlier power sample.
        // The power channel alone owns the current ANE wattage in merged data.
        aneSnapshot?.removeMetric(.anePowerWatts)
        let snapshots: [HardwareSnapshot] = [
            cpuSampler.latestSnapshot,
            ramSampler.latestSnapshot,
            thermalSampler.latestSnapshot,
            diskIOSampler.latestSnapshot,
            networkSampler.telemetrySnapshot,
            mediaEngineSampler.latestSnapshot,
            aneSnapshot,
            powerStatsSampler.latestSnapshot,
            appSampler.latestSnapshot
        ]
        .compactMap { $0 }

        guard var merged = snapshots.first else { return nil }

        for snapshot in snapshots.dropFirst() {
            merged.merge(snapshot)
        }

        return merged
    }

    public var latestDeviceTelemetrySnapshots: [HardwareDeviceSnapshot] {
        gpuSampler.latestDeviceSnapshots
    }

    public var latestTelemetryFrame: HardwareTelemetryFrame {
        let snapshot = latestTelemetrySnapshot
        let deviceSnapshots = latestDeviceTelemetrySnapshots
        let timestamps = ([snapshot?.timestamp].compactMap { $0 } + deviceSnapshots.map(\.timestamp))
        let timestamp = timestamps.max() ?? .distantPast

        return HardwareTelemetryFrame(
            timestamp: timestamp,
            snapshot: snapshot,
            deviceSnapshots: deviceSnapshots
        )
    }

    public var statusSnapshot: HardwareCollectorStatusSnapshot {
        statusSnapshot(for: latestTelemetryFrame)
    }

    private func statusSnapshot(for frame: HardwareTelemetryFrame) -> HardwareCollectorStatusSnapshot {
        HardwareCollectorStatusSnapshot(
            isCollectorInitialized: true,
            isMonitoringActive: isHardwareStatsActive,
            collectorIntervalSeconds: collectorHeartbeatIntervalSeconds(),
            activeProfile: activeCollectionProfile,
            latestFrameTimestamp: frame.isEmpty ? nil : frame.timestamp,
            hasGlobalSnapshot: frame.snapshot != nil,
            deviceSnapshotCount: frame.deviceSnapshots.count
        )
    }

    public var liveSnapshot: HardwareCollectorLiveSnapshot {
        let frame = latestTelemetryFrame
        return HardwareCollectorLiveSnapshot(
            status: statusSnapshot(for: frame),
            latestTelemetryFrame: frame,
            cpu: cpuSampler.liveSnapshot,
            thermal: thermalSampler.liveSnapshot,
            gpu: gpuSampler.liveSnapshot,
            ram: ramSampler.liveSnapshot,
            storage: storageSampler.liveSnapshot,
            ane: aneSampler.liveSnapshot,
            app: appSampler.liveSnapshot,
            runningApps: runningAppsSampler.liveSnapshot,
            gpuClients: gpuClientsSampler.liveSnapshot,
            diskIO: diskIOSampler.liveSnapshot,
            network: networkSampler.liveSnapshot,
            networkInterfaceSnapshot: networkInterfaceSampler.latestSnapshot,
            mediaEngine: mediaEngineSampler.liveSnapshot,
            power: powerStatsSampler.liveSnapshot
        )
    }

    public var pollingSnapshot: HardwareCollectorPollingSnapshot {
        let frame = latestTelemetryFrame
        return HardwareCollectorPollingSnapshot(
            status: statusSnapshot(for: frame),
            latestTelemetryFrame: frame,
            cpu: CPUSamplerPollingSnapshot(
                coreUsages: cpuSampler.coreUsages,
                cpuDisplayName: cpuSampler.cpuDisplayName,
                efficiencyCoreCount: cpuSampler.efficiencyCoreCount,
                performanceCoreCount: cpuSampler.performanceCoreCount,
                latestSnapshot: cpuSampler.latestSnapshot
            ),
            thermal: ThermalStatsSamplerPollingSnapshot(
                latestSnapshot: thermalSampler.latestSnapshot
            ),
            gpu: GPUStatsSamplerPollingSnapshot(
                gpus: gpuSampler.gpus,
                latestDeviceSnapshots: gpuSampler.latestDeviceSnapshots,
                gpuDisplayName: gpuSampler.gpuDisplayName
            ),
            gpuIdentityUnits: gpuIdentityProber.gpuUnits,
            ram: RAMStatsSamplerPollingSnapshot(
                latestMemorySnapshot: ramSampler.latestMemorySnapshot,
                latestSnapshot: ramSampler.latestSnapshot
            ),
            memoryIdentityUnit: memoryIdentityProber.memoryUnit,
            storage: storageSampler.liveSnapshot,
            ane: ANEStatsSamplerPollingSnapshot(
                latestStatusSnapshot: aneSampler.latestStatusSnapshot,
                latestSnapshot: aneSampler.latestSnapshot
            ),
            app: appSampler.pollingSnapshot,
            runningApps: runningAppsSampler.liveSnapshot,
            gpuClients: gpuClientsSampler.liveSnapshot,
            diskIO: DiskIOSamplerPollingSnapshot(
                latestSnapshot: diskIOSampler.latestSnapshot
            ),
            network: NetworkStatsSamplerPollingSnapshot(
                latestSnapshot: networkSampler.telemetrySnapshot,
                sessionUploadMB: networkSampler.sessionUploadMB,
                sessionDownloadMB: networkSampler.sessionDownloadMB,
                pingTargetLabel: networkSampler.pingTargetLabel,
                pingLatencyMilliseconds: networkSampler.pingLatencyMilliseconds,
                pingPacketLossRatio: networkSampler.pingPacketLossRatio,
                lastPingSampleDate: networkSampler.lastPingSampleDate
            ),
            networkInterfaceSnapshot: networkInterfaceSampler.latestSnapshot,
            mediaEngine: MediaEngineStatsSamplerPollingSnapshot(
                latestCapabilityState: mediaEngineSampler.latestCapabilityState,
                latestActivitySummary: mediaEngineSampler.latestActivitySummary,
                recentSessions: mediaEngineSampler.recentSessions,
                sampleDate: mediaEngineSampler.latestSnapshot?.timestamp
            ),
            power: PowerStatsSamplerPollingSnapshot(
                latestSystemSnapshot: powerStatsSampler.latestSystemSnapshot,
                latestReadingsSnapshot: powerStatsSampler.latestReadingsSnapshot,
                latestSnapshot: powerStatsSampler.latestSnapshot,
                sampleStatus: powerStatsSampler.sampleStatus,
                lastPowerSampleDate: powerStatsSampler.lastPowerSampleDate,
                lastUsablePowerSampleDate: powerStatsSampler.lastUsablePowerSampleDate,
                source: powerStatsSampler.powerSampleSource,
                failureReason: powerStatsSampler.powerSampleFailureReason,
                monitoringSessionStartDate: powerStatsSampler.monitoringSessionStartDate,
                hardwareAgentUptimeSeconds: powerStatsSampler.hardwareAgentUptimeSeconds
            )
        )
    }

    public var dashboardFrame: HardwareDashboardFrame {
        let snapshot = pollingSnapshot
        refreshDashboardFrameSequence(for: snapshot)

        return HardwareDashboardFrame(
            sequenceNumber: dashboardFrameSequence,
            generatedAt: Date(),
            pollingSnapshot: snapshot
        )
    }

    private func refreshDashboardFrameSequence(for snapshot: HardwareCollectorPollingSnapshot) {
        let signature = HardwareDashboardFrameSignature(snapshot: snapshot)
        guard signature != lastDashboardFrameSignature else { return }
        lastDashboardFrameSignature = signature
        dashboardFrameSequence &+= 1
    }

    private func refreshActiveCollectionProfile(restartTimer: Bool = true) {
        let resolvedProfile = HardwareCollectionProfile.highest([baseCollectionProfile] + Array(demandProfiles.values))
        guard resolvedProfile != activeCollectionProfile else { return }

        activeCollectionProfile = resolvedProfile

        guard isHardwareStatsActive, restartTimer, !isSuspendedForSleep else { return }
        startCentralSamplingTimer()
        sampleCollectors()
    }

    // MARK: - Central Sampling Timer

    /// Keep scheduling state on the main actor. Dispatch sources coalesce missed
    /// ticks, and the worker never has more than one outstanding batch.
    private func startCentralSamplingTimer() {
        stopCentralSamplingTimer()
        guard isHardwareStatsActive, !isSuspendedForSleep else { return }
        let generation = centralSamplingGeneration
        let interval = DispatchTimeInterval.seconds(collectorHeartbeatIntervalSeconds())
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            guard let self, self.centralSamplingGeneration == generation else { return }
            self.sampleCollectors()
        }
        centralSamplingTimer = timer
        timer.resume()
    }

    private func stopCentralSamplingTimer() {
        centralSamplingGeneration &+= 1
        centralSamplingTimer?.cancel()
        centralSamplingTimer = nil
    }

    private func collectorHeartbeatIntervalSeconds() -> Int {
        HardwareSamplerCadencePolicy.heartbeatIntervalSeconds(for: activeCollectionProfile)
    }

    private func sampleIntervalSeconds(for group: HardwareCollectorSampleGroup) -> TimeInterval {
        HardwareSamplerCadencePolicy.sampleIntervalSeconds(for: group, profile: activeCollectionProfile)
    }

    private func sampleCollectors() {
        guard isHardwareStatsActive, !isSuspendedForSleep, !sampleInFlight else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let due = HardwareCollectorSampleGroup.allCases.filter { group in
            guard let previous = lastSampleTimes[group] else { return true }
            // Allow scheduler jitter on the repeating timer while keeping the
            // power helper strictly rate limited, including across profile changes.
            let tolerance: TimeInterval = group == .power ? 0 : 0.08
            return now - previous + tolerance >= sampleIntervalSeconds(for: group)
        }
        guard !due.isEmpty else { return }
        for group in due { lastSampleTimes[group] = now }
        // These triggers only enqueue work on each sampler's own queue. In
        // particular, never issue a late power trigger from a delayed GPU probe.
        if due.contains(.power) { powerStatsSampler.triggerSample() }
        if due.contains(.app) {
            refreshTrackedAppGPUUsageEstimate()
            appSampler.triggerSample()
        }
        if due.contains(.runningApps) { runningAppsSampler.triggerSample() }
        if due.contains(.gpuClients) { gpuClientsSampler.triggerSample() }
        if due.contains(.networkInterface) { networkInterfaceSampler.triggerSample() }
        if due.contains(.mediaEngine) { mediaEngineSampler.triggerTick() }

        // Take a consistent, main-actor copy. The ANE worker must not race a
        // simultaneous power publication or count a stale fallback as live.
        let anePower = powerStatsSampler.sampleStatus == .live ? powerStatsSampler.anePowerMilliwatts : nil
        sampleInFlight = true
        let batch = DispatchWorkItem { [weak self, cpuSampler, gpuSampler, ramSampler, thermalSampler,
                                       diskIOSampler, aneSampler, networkSampler] in
            if due.contains(.cpu) { cpuSampler.sample() }
            if due.contains(.ram) { ramSampler.sample() }
            if due.contains(.thermal) { thermalSampler.sample() }
            if due.contains(.diskIO) { diskIOSampler.sample() }
            if due.contains(.network) { networkSampler.triggerSample() }
            if due.contains(.gpu) { gpuSampler.sample() }
            if due.contains(.ane) { aneSampler.sample(observedPowerMilliwatts: anePower) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sampleInFlight = false
                if self.restartAfterSample {
                    self.restartAfterSample = false
                    self.startHardwareStatsMonitoring(profile: self.baseCollectionProfile)
                }
            }
        }
        samplingQueue.async(execute: batch)
    }

    private func startCollectionRecoveryWatchdog() {
        stopCollectionRecoveryWatchdog()

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(
            deadline: .now() + .seconds(Self.collectionRecoveryWatchdogIntervalSeconds),
            repeating: .seconds(Self.collectionRecoveryWatchdogIntervalSeconds),
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.checkCollectionHealth()
            }
        }
        timer.resume()
        collectionRecoveryTimer = timer
    }

    private func stopCollectionRecoveryWatchdog() {
        collectionRecoveryTimer?.cancel()
        collectionRecoveryTimer = nil
        reportedStallTimestamp = nil
    }

    private func checkCollectionHealth() {
        guard isHardwareStatsActive, !isSuspendedForSleep else { return }
        let frame = latestTelemetryFrame
        guard !frame.isEmpty else { return }
        let ageSeconds = Date().timeIntervalSince(frame.timestamp)
        let threshold = max(Self.collectionRecoveryWatchdogIntervalSeconds,
                            collectorHeartbeatIntervalSeconds() * Self.collectionStallThresholdMultiplier)
        guard ageSeconds >= Double(threshold), reportedStallTimestamp != frame.timestamp else { return }
        reportedStallTimestamp = frame.timestamp
        // A delayed probe still owns its buffers. Keep the session and its
        // history intact. Re-arm only the heartbeat, with no competing timeout
        // and no extra request if the original batch is still running.
        recordEvent(
            category: .system,
            type: "collector-stall-warning",
            title: "Hardware collection delayed",
            detail: String(format: "Latest sample is %.0f seconds old. Restarting the collection timer.", ageSeconds),
            severity: .caution
        )
        startCentralSamplingTimer()
        sampleCollectors()
    }

    private func refreshTrackedAppGPUUsageEstimate() {
        let trackedPIDs = trackedProcesses.snapshot(refresh: false)
        guard !trackedPIDs.isEmpty else {
            trackedAppGPUUsageResolver.reset()
            return
        }

        let observedUsage = gpuSampler.gpus.compactMap(\.usage)
        guard !observedUsage.isEmpty else {
            trackedAppGPUUsageResolver.reset()
            return
        }
        let totalGPUUsageRatio = min(
            observedUsage.reduce(0.0) { partialResult, usage in
                partialResult + Double(usage)
            },
            1.0
        )
        let totalGPUUsagePercent = totalGPUUsageRatio * 100.0
        let activeApps = gpuClientsSampler.activeApps
        let totalDeltaTime = activeApps.reduce(UInt64(0)) { partialResult, app in
            partialResult &+ (app.gpuDeltaTimeNS ?? 0)
        }
        let trackedDeltaTime = activeApps.reduce(UInt64(0)) { partialResult, app in
            guard trackedPIDs.contains(app.pid) else { return partialResult }
            return partialResult &+ (app.gpuDeltaTimeNS ?? 0)
        }

        let usagePercent: Double
        if totalDeltaTime > 0 {
            usagePercent = totalGPUUsagePercent * (Double(trackedDeltaTime) / Double(totalDeltaTime))
        } else {
            usagePercent = 0
        }

        trackedAppGPUUsageResolver.replace(usagePercent: min(max(usagePercent, 0), 100))
    }

    /// How often we feed the latest telemetry frame into the history store.
    /// The store upserts the active minute bucket on this cadence, while
    /// throttling active hourly bucket rewrites to keep SQLite churn bounded.
    private static let historyPersistenceIntervalSeconds = 10

    private func startHistoryPersistence() {
        stopHistoryPersistence(flushFinalSnapshot: false)

        persistCurrentTelemetryFrame()

        let interval = Self.historyPersistenceIntervalSeconds
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in
            self?.persistCurrentTelemetryFrame()
        }
        timer.resume()
        historyPersistenceTimer = timer
    }

    private func stopHistoryPersistence(flushFinalSnapshot: Bool = true) {
        historyPersistenceTimer?.cancel()
        historyPersistenceTimer = nil

        guard flushFinalSnapshot else { return }
        let frame = latestTelemetryFrame
        let estimatedObservedSeconds = Self.historyPersistenceIntervalSeconds
        let rows = runningAppsSampler.topRows
        let gpuApps = gpuClientsSampler.activeApps
        Task {
            await historyStore.append(frame, estimatedObservedSeconds: estimatedObservedSeconds)
            await processHistoryStore.append(
                timestamp: frame.timestamp,
                apps: rows,
                gpuApps: gpuApps,
                estimatedObservedSeconds: estimatedObservedSeconds
            )
            await historyStore.flush()
            await processHistoryStore.flush()
        }
    }

    private func persistCurrentTelemetryFrame() {
        let frame = latestTelemetryFrame
        let estimatedObservedSeconds = Self.historyPersistenceIntervalSeconds
        recordDerivedEvents(at: frame.timestamp)
        let rows = runningAppsSampler.topRows
        let gpuApps = gpuClientsSampler.activeApps
        Task {
            await historyStore.append(frame, estimatedObservedSeconds: estimatedObservedSeconds)
            await processHistoryStore.append(
                timestamp: frame.timestamp,
                apps: rows,
                gpuApps: gpuApps,
                estimatedObservedSeconds: estimatedObservedSeconds
            )
        }
    }

    private func startEventMonitoring() {
        stopEventMonitoring()

        lastObservedThermalLabel = currentThermalLabel()
        lastObservedPowerSource = Self.currentPowerSourceDescription()
        lastObservedDisplayCount = environmentObserver.currentDisplayCount
        lastObservedMediaState = mediaEngineSampler.latestActivitySummary?.activityState ?? .idle
        lastObservedPowerSampleStatus = powerStatsSampler.sampleStatus
        lastObservedPowerFailureReason = powerStatsSampler.powerSampleFailureReason

        environmentObserver.startObserving { [weak self] event in
            Task { @MainActor [weak self] in
                switch event {
                case .systemWillSleep:
                    self?.recordEvent(
                        category: .system,
                        type: "sleep",
                        title: "System sleeping",
                        detail: "macOS signaled an imminent sleep transition."
                    )
                    self?.suspendCollectionForSleep()
                case .systemDidWake:
                    self?.resumeCollectionAfterWake()
                    self?.recordEvent(
                        category: .system,
                        type: "wake",
                        title: "System woke",
                        detail: "The machine resumed from sleep."
                    )
                }
            }
        }
    }

    private func stopEventMonitoring() {
        environmentObserver.stopObserving()
        lastObservedThermalLabel = nil
        lastObservedPowerSource = nil
        lastObservedDisplayCount = nil
        lastObservedMediaState = nil
        lastObservedPowerSampleStatus = nil
        lastObservedPowerFailureReason = nil
    }

    // MARK: - Sleep / Wake

    /// Flush the latest data to the database and tear down sampling timers so
    /// that no stale frames are produced while the machine is asleep. This
    /// avoids the "sometimes-collects, sometimes-doesn't" inconsistency caused
    /// by GCD timers being frozen at unpredictable points during sleep.
    private func suspendCollectionForSleep() {
        isSuspendedForSleep = true
        // Persist whatever we have right now so the pre-sleep edge is clean.
        stopHistoryPersistence(flushFinalSnapshot: true)
        stopCentralSamplingTimer()
    }

    /// Restart sampling after wake. Because hardware state may have changed
    /// arbitrarily while asleep (e.g. thermals reset, GPU clients gone),
    /// we spin up fresh timers rather than resuming suspended ones.
    private func resumeCollectionAfterWake() {
        guard isHardwareStatsActive else { return }

        isSuspendedForSleep = false
        let lastPower = lastSampleTimes[.power]
        lastSampleTimes.removeAll(keepingCapacity: true)
        lastSampleTimes[.power] = lastPower
        sampleCollectors()
        startCentralSamplingTimer()
        startHistoryPersistence()
    }

    private func recordDerivedEvents(at timestamp: Date) {
        recordPowerChannelEventIfNeeded(at: timestamp)

        if let thermalLabel = currentThermalLabel(),
           let previousThermalLabel = lastObservedThermalLabel,
           thermalLabel != previousThermalLabel {
            recordEvent(
                category: .thermal,
                type: "thermal-state-changed",
                title: "Thermal state changed",
                detail: "\(previousThermalLabel) -> \(thermalLabel)",
                timestamp: timestamp,
                severity: thermalLabel.lowercased().contains("serious") || thermalLabel.lowercased().contains("critical") ? .highlight : .info
            )
        }
        lastObservedThermalLabel = currentThermalLabel()

        let currentPowerSource = Self.currentPowerSourceDescription()
        if let currentPowerSource,
           let previousPowerSource = lastObservedPowerSource,
           currentPowerSource != previousPowerSource {
            recordEvent(
                category: .power,
                type: "power-source-changed",
                title: "Power source changed",
                detail: "\(previousPowerSource) -> \(currentPowerSource)",
                timestamp: timestamp
            )
        }
        lastObservedPowerSource = currentPowerSource

        if let displayCount = environmentObserver.currentDisplayCount {
            if let previousDisplayCount = lastObservedDisplayCount,
               displayCount != previousDisplayCount {
                let direction = displayCount > previousDisplayCount ? "connected" : "disconnected"
                recordEvent(
                    category: .display,
                    type: "display-configuration-changed",
                    title: "Display configuration changed",
                    detail: "\(abs(displayCount - previousDisplayCount)) display \(direction); \(displayCount) online now.",
                    timestamp: timestamp
                )
            }
            lastObservedDisplayCount = displayCount
        }

        let mediaSummary = mediaEngineSampler.latestActivitySummary
        let currentMediaState = mediaSummary?.activityState ?? .idle
        if let previousMediaState = lastObservedMediaState,
           currentMediaState != previousMediaState {
            if currentMediaState == .idle {
                recordEvent(
                    category: .media,
                    type: "media-engines-idle",
                    title: "Media engines went idle",
                    detail: mediaSummary?.lastActiveText == "—" ? nil : "Last active \(mediaSummary?.lastActiveText ?? "")",
                    timestamp: timestamp
                )
            } else {
                var parts: [String] = []
                if let codec = mediaSummary?.codec, !codec.isEmpty {
                    parts.append(codec)
                }
                if let frames = mediaSummary?.recentProcessedFrames, frames > 0 {
                    parts.append("\(frames) recent frames")
                }
                recordEvent(
                    category: .media,
                    type: "media-engines-active",
                    title: "Media engines became active",
                    detail: parts.isEmpty ? nil : parts.joined(separator: " | "),
                    timestamp: timestamp,
                    severity: currentMediaState == .busy ? .highlight : .info
                )
            }
        }
        lastObservedMediaState = currentMediaState
    }

    private func recordPowerChannelEventIfNeeded(at timestamp: Date) {
        let status = powerStatsSampler.sampleStatus
        let failureReason = powerStatsSampler.powerSampleFailureReason
        defer {
            lastObservedPowerSampleStatus = status
            lastObservedPowerFailureReason = failureReason
        }

        guard status != .warmup else { return }
        guard status != lastObservedPowerSampleStatus || failureReason != lastObservedPowerFailureReason else {
            return
        }

        let lastSampleText = powerStatsSampler.lastPowerSampleDate.map {
            String(format: "%.0fs ago", max(0, timestamp.timeIntervalSince($0)))
        }
        let lastUsableText = powerStatsSampler.lastUsablePowerSampleDate.map {
            String(format: "%.0fs ago", max(0, timestamp.timeIntervalSince($0)))
        }
        let detailParts = [
            powerStatsSampler.powerSampleSource.map { "source \($0)" },
            lastSampleText.map { "last sample \($0)" },
            lastUsableText.map { "last usable \($0)" },
            failureReason.map { "reason \($0)" }
        ].compactMap { $0 }

        switch status {
        case .live:
            guard lastObservedPowerSampleStatus == .stale || lastObservedPowerSampleStatus == .unavailable else {
                return
            }
            recordEvent(
                category: .power,
                type: "power-channel-recovered",
                title: "Power Metrics recovered",
                detail: detailParts.isEmpty ? nil : detailParts.joined(separator: "; "),
                timestamp: timestamp,
                severity: .highlight
            )
        case .stale:
            recordEvent(
                category: .power,
                type: "power-channel-stale",
                title: "Power Metrics stale",
                detail: detailParts.isEmpty ? "Displaying the last usable power and CPU frequency sample." : detailParts.joined(separator: "; "),
                timestamp: timestamp,
                severity: .caution
            )
        case .unavailable:
            recordEvent(
                category: .power,
                type: "power-channel-unavailable",
                title: "Power Metrics unavailable",
                detail: detailParts.isEmpty ? "Live power and CPU frequency readings are unavailable." : detailParts.joined(separator: "; "),
                timestamp: timestamp,
                severity: .highlight
            )
        case .warmup:
            break
        }
    }

    private func currentThermalLabel() -> String? {
        thermalSampler.latestSnapshot?.dimension(.thermalState) ?? thermalSampler.thermalLabel
    }

    private func recordEvent(
        category: HardwareEventCategory,
        type: String,
        title: String,
        detail: String? = nil,
        timestamp: Date = Date(),
        severity: HardwareEventSeverity = .info
    ) {
        Task {
            await eventStore.append(
                category: category,
                type: type,
                title: title,
                detail: detail,
                severity: severity,
                timestamp: timestamp
            )
        }
    }

    private static func currentPowerSourceDescription() -> String? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }

        for powerSource in list {
            guard let description = IOPSGetPowerSourceDescription(info, powerSource)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            guard let type = description[kIOPSTypeKey as String] as? String,
                  type == (kIOPSInternalBatteryType as String) else {
                continue
            }

            if let sourceState = description[kIOPSPowerSourceStateKey as String] as? String {
                if sourceState == (kIOPSACPowerValue as String) {
                    return "AC Power"
                }
                if sourceState == (kIOPSBatteryPowerValue as String) {
                    return "Battery"
                }
                return sourceState
            }
        }

        return "AC Power"
    }

    private static func preferredHistoryRootURL() -> URL? {
        guard geteuid() == 0 else { return nil }

        return FileManager.default.urls(for: .applicationSupportDirectory, in: .localDomainMask).first
            ?? URL(fileURLWithPath: "/Library/Application Support", isDirectory: true)
    }
}

#endif
