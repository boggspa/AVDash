import Foundation
import Combine
import Darwin
#if canImport(libproc)
import libproc
#endif

/// Best-effort sampler for other running apps using libproc.
/// NOTE: This is intended for non-sandboxed builds.
public final class RunningAppsSampler: ObservableObject {
    public static let topProcessLimit: Int = 25
    public static let topProcessCandidateLimit: Int = 60
    private static var samplingIntervalSeconds: Int {
        HardwareCollectionSettings.collectorIntervalSeconds()
    }

    public struct Row: Identifiable, Codable, Equatable, Sendable {
        public let id: Int32
        public let pid: Int32
        public let name: String
        public let bundleIdentifier: String?
        public let cpuPercent: Double
        public let ramPercent: Double
        public let ramMB: Double
        public let uptimeSeconds: Double
        public let uptimeText: String
        public let diskReadMBps: Double
        public let diskWriteMBps: Double

        public var cpuText: String { String(format: "%4.1f%%", cpuPercent) }
        public var ramText: String { String(format: "%4.1f%% %4.0fMB", ramPercent, ramMB) }
        public var diskReadText: String { AppStatsSampler.formatRate(diskReadMBps) }
        public var diskWriteText: String { AppStatsSampler.formatRate(diskWriteMBps) }

        private enum CodingKeys: String, CodingKey {
            case id
            case pid
            case name
            case bundleIdentifier
            case cpuPercent
            case ramPercent
            case ramMB
            case uptimeSeconds
            case uptimeText
            case diskReadMBps
            case diskWriteMBps
        }

        public init(
            id: Int32,
            pid: Int32,
            name: String,
            bundleIdentifier: String?,
            cpuPercent: Double,
            ramPercent: Double,
            ramMB: Double,
            uptimeSeconds: Double,
            uptimeText: String,
            diskReadMBps: Double = 0,
            diskWriteMBps: Double = 0
        ) {
            self.id = id
            self.pid = pid
            self.name = name
            self.bundleIdentifier = bundleIdentifier
            self.cpuPercent = cpuPercent
            self.ramPercent = ramPercent
            self.ramMB = ramMB
            self.uptimeSeconds = uptimeSeconds
            self.uptimeText = uptimeText
            self.diskReadMBps = diskReadMBps
            self.diskWriteMBps = diskWriteMBps
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int32.self, forKey: .id)
            pid = try container.decode(Int32.self, forKey: .pid)
            name = try container.decode(String.self, forKey: .name)
            bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
            cpuPercent = try container.decode(Double.self, forKey: .cpuPercent)
            ramPercent = try container.decode(Double.self, forKey: .ramPercent)
            ramMB = try container.decode(Double.self, forKey: .ramMB)
            uptimeSeconds = try container.decode(Double.self, forKey: .uptimeSeconds)
            uptimeText = try container.decode(String.self, forKey: .uptimeText)
            diskReadMBps = try container.decodeIfPresent(Double.self, forKey: .diskReadMBps) ?? 0
            diskWriteMBps = try container.decodeIfPresent(Double.self, forKey: .diskWriteMBps) ?? 0
        }
    }

    @Published public private(set) var topRows: [Row] = []

    private var timer: DispatchSourceTimer?
    private let sampleGate = HardwareSampleGate()
    private let samplingQueue = DispatchQueue(label: "PodcastPreview.RunningAppsSampler", qos: .utility)
    struct Candidate {
        let pid: Int32
        let cpuPercent: Double
        let ramMB: Double
        let diskReadMBps: Double
        let diskWriteMBps: Double
    }

    private struct SampleState {
        let cpuNS: UInt64
        let diskReadBytes: UInt64?
        let diskWriteBytes: UInt64?
        let time: TimeInterval
    }

    private var lastSample: [Int32: SampleState] = [:]
    private let runningApplicationProvider: HardwareRunningApplicationProvider?

    public init(runningApplicationProvider: HardwareRunningApplicationProvider? = nil) {
        self.runningApplicationProvider = runningApplicationProvider
    }

    public func start() {
        #if os(macOS)
        stop()
        initializeSamplingState()
        triggerSample()

        let interval = Self.samplingIntervalSeconds
        let timer = DispatchSource.makeTimerSource(queue: samplingQueue)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in
            self?.sample()
        }
        timer.resume()
        self.timer = timer
        #endif
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    public func initializeForExternalClock() {
        #if os(macOS)
        stop()
        initializeSamplingState()
        triggerSample()
        #endif
    }

    public func triggerSample() {
        #if os(macOS)
        sampleGate.submit(on: samplingQueue) { [weak self] in
            self?.sample()
        }
        #endif
    }

    private func initializeSamplingState() {
        samplingQueue.async { [weak self] in self?.lastSample = [:] }
        DispatchQueue.main.async {
            self.topRows = []
        }
    }

    private func sample() {
        #if os(macOS)
        let now = ProcessInfo.processInfo.systemUptime
        let selfPID = Int32(ProcessInfo.processInfo.processIdentifier)
        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let logical = Self.sysctlInt("hw.logicalcpu") ?? Self.sysctlInt("hw.logicalcpu_max") ?? 1

        let pids = Self.listAllPIDs()
        guard !pids.isEmpty else {
            DispatchQueue.main.async {
                self.topRows = []
            }
            return
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(pids.count)
        var sampledPIDs = Set<Int32>()

        for pid in pids {
            if pid == 0 || pid == selfPID { continue }
            guard let taskInfo = Self.readTaskInfo(pid: pid) else { continue }

            sampledPIDs.insert(pid)

            let memoryBytes = Double(taskInfo.physicalFootprint)
            let ramMB = memoryBytes / 1_048_576.0

            let cpuNS = taskInfo.userNS &+ taskInfo.systemNS
            let diskCounters = taskInfo.diskCounters
            let previousSample = lastSample[pid]
            var cpuPercent: Double = 0
            if let previousSample {
                let dt = max(0.001, now - previousSample.time)
                let deltaCPUSeconds = Double(cpuNS >= previousSample.cpuNS ? (cpuNS - previousSample.cpuNS) : 0) / 1_000_000_000.0
                cpuPercent = (deltaCPUSeconds / dt) * (100.0 / Double(max(logical, 1)))
            }
            let diskRates: (read: Double, write: Double) = {
                guard let previousSample,
                      let diskCounters,
                      let previousReadBytes = previousSample.diskReadBytes,
                      let previousWriteBytes = previousSample.diskWriteBytes else {
                    return (0, 0)
                }
                let dt = max(0.001, now - previousSample.time)
                let readDelta = diskCounters.readBytes >= previousReadBytes
                    ? diskCounters.readBytes - previousReadBytes
                    : 0
                let writeDelta = diskCounters.writeBytes >= previousWriteBytes
                    ? diskCounters.writeBytes - previousWriteBytes
                    : 0
                return (
                    Double(readDelta) / dt / 1_048_576.0,
                    Double(writeDelta) / dt / 1_048_576.0
                )
            }()
            lastSample[pid] = SampleState(
                cpuNS: cpuNS,
                diskReadBytes: diskCounters?.readBytes,
                diskWriteBytes: diskCounters?.writeBytes,
                time: now
            )

            candidates.append(Candidate(
                pid: pid, cpuPercent: cpuPercent, ramMB: ramMB,
                diskReadMBps: diskRates.read, diskWriteMBps: diskRates.write
            ))
        }
        lastSample = lastSample.filter { sampledPIDs.contains($0.key) }

        // Resolve names, bundles and launch dates only for rows we will send.
        let top = Self.selectCandidates(candidates).map { candidate in
            let pid = candidate.pid
            let info = runningApplicationProvider?.applicationInfo(for: pid)
            let uptime = Self.uptimeSeconds(since: info?.launchDate)
            return Row(
                id: pid, pid: pid,
                name: info?.localizedName ?? info?.bundleIdentifier ?? "PID \(pid)",
                bundleIdentifier: info?.bundleIdentifier,
                cpuPercent: candidate.cpuPercent,
                ramPercent: physicalBytes > 0 ? candidate.ramMB * 1_048_576 / Double(physicalBytes) * 100 : 0,
                ramMB: candidate.ramMB,
                uptimeSeconds: uptime, uptimeText: Self.formatUptime(seconds: uptime),
                diskReadMBps: candidate.diskReadMBps, diskWriteMBps: candidate.diskWriteMBps
            )
        }
        DispatchQueue.main.async {
            self.topRows = top
        }
        #endif
    }

    static func selectCandidates(_ candidates: [Candidate]) -> [Candidate] {
        func memoryOrder(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
            if lhs.ramMB != rhs.ramMB { return lhs.ramMB > rhs.ramMB }
            if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
            return lhs.pid < rhs.pid
        }
        let byMemory = candidates.sorted(by: memoryOrder)
        guard candidates.count > topProcessCandidateLimit else { return byMemory }
        // Reserve room for the CPU leaders even when they have small footprints.
        let byCPU = candidates.sorted {
            $0.cpuPercent != $1.cpuPercent ? $0.cpuPercent > $1.cpuPercent : memoryOrder($0, $1)
        }
        var selected = Set(byCPU.prefix(topProcessLimit).map(\.pid))
        for row in byMemory {
            if selected.count == topProcessCandidateLimit { break }
            selected.insert(row.pid)
        }
        return byMemory.filter { selected.contains($0.pid) }
    }

    private struct TaskInfo {
        var userNS: UInt64
        var systemNS: UInt64
        var physicalFootprint: UInt64
        var diskCounters: (readBytes: UInt64, writeBytes: UInt64)?
    }

    private static func readTaskInfo(pid: Int32) -> TaskInfo? {
        #if os(macOS)
        var taskInfo = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)

        let result = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, size)
        guard result == size else { return nil }

        let rusage = readRUsage(pid: pid)

        let physicalFootprint = rusage?.physicalFootprint ?? 0
        return TaskInfo(
            userNS: UInt64(taskInfo.pti_total_user),
            systemNS: UInt64(taskInfo.pti_total_system),
            physicalFootprint: physicalFootprint > 0
                ? physicalFootprint
                : UInt64(taskInfo.pti_resident_size),
            diskCounters: rusage.map { ($0.readBytes, $0.writeBytes) }
        )
        #else
        return nil
        #endif
    }

    private static func readRUsage(
        pid: Int32
    ) -> (physicalFootprint: UInt64, readBytes: UInt64, writeBytes: UInt64)? {
        #if os(macOS)
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { reboundPointer in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, reboundPointer)
            }
        }
        guard result == 0 else { return nil }
        return (
            physicalFootprint: info.ri_phys_footprint,
            readBytes: info.ri_diskio_bytesread,
            writeBytes: info.ri_diskio_byteswritten
        )
        #else
        return nil
        #endif
    }

    private static func listAllPIDs() -> [Int32] {
        #if os(macOS)
        let bytesNeeded = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        if bytesNeeded <= 0 { return [] }

        let count = bytesNeeded / Int32(MemoryLayout<pid_t>.stride)
        var buffer = Array<pid_t>(repeating: 0, count: Int(count))

        let bytesFilled = buffer.withUnsafeMutableBytes { rawBuffer in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, rawBuffer.baseAddress, bytesNeeded)
        }
        if bytesFilled <= 0 { return [] }

        let filledCount = Int(bytesFilled) / MemoryLayout<pid_t>.stride
        return buffer.prefix(filledCount).map { Int32($0) }
        #else
        return []
        #endif
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int = 0
        var size = MemoryLayout<Int>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    private static func uptimeSeconds(since launchDate: Date?) -> Double {
        guard let launchDate else { return 0 }
        return max(0, Date().timeIntervalSince(launchDate))
    }

    private static func formatUptime(seconds dt: Double) -> String {
        let seconds = Int(max(0, dt))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return String(format: "%dh %dm", hours, minutes) }
        return String(format: "%dm", minutes)
    }
}

extension RunningAppsSampler {
    public var liveSnapshot: RunningAppsSamplerLiveSnapshot {
        RunningAppsSamplerLiveSnapshot(topRows: topRows)
    }

    public func applyRemoteSnapshot(_ snapshot: RunningAppsSamplerLiveSnapshot) {
        topRows = snapshot.topRows
    }
}
