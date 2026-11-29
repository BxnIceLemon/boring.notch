//
//  PerformanceMonitor.swift
//  boringNotch
//
//  Feeds the Performance page: asks the helper's PerformanceSampler for a reading at the
//  configured interval while the page is on screen, and keeps a short history for the
//  sparklines. Nothing is sampled while the page is closed.
//

import Defaults
import Foundation

extension Defaults.Keys {
    static let showPerformanceTab = Key<Bool>("showPerformanceTab", default: true)
    /// Seconds between readings while the Performance page is open.
    static let performanceRefreshInterval = Key<Double>("performanceRefreshInterval", default: 2)
}

struct PerformanceSnapshot: Decodable {
    struct CPU: Decodable {
        var total: Double?
        var user: Double?
        var system: Double?
        var performance: Double?
        var efficiency: Double?
        var performanceCores: Int?
        var efficiencyCores: Int?
        var perCore: [Double]?
    }
    struct Memory: Decodable {
        var total: Double?
        var used: Double?
        var app: Double?
        var wired: Double?
        var compressed: Double?
        var cached: Double?
        var pressure: Double?
        var pressureLevel: String?
        var swapUsed: Double?
        var swapTotal: Double?
    }
    struct GPU: Decodable {
        var utilization: Double?
        var renderer: Double?
        var tiler: Double?
        var name: String?
    }
    struct Network: Decodable {
        var interface: String?
        var down: Double?
        var up: Double?
        var downTotal: Double?
        var upTotal: Double?
    }
    struct Disk: Decodable {
        var total: Double?
        var free: Double?
        var read: Double?
        var write: Double?
    }
    struct Fan: Decodable {
        var rpm: Double?
        var min: Double?
        var max: Double?
    }
    struct Sensors: Decodable {
        var soc: Double?
        var socAverage: Double?
        var battery: Double?
        var fans: [Fan]?
    }
    struct Process: Decodable, Identifiable {
        var pid: Int
        var name: String
        var cpu: Double
        var memory: Double
        var id: Int { pid }
    }

    var cpu: CPU?
    var memory: Memory?
    var gpu: GPU?
    var network: Network?
    var disk: Disk?
    var sensors: Sensors?
    var processes: [Process]?
    var detail: PerformanceDetail?
}

enum PerformanceSection: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, network, disk, sensors
    var id: String { rawValue }
}

/// The open detail page's data (PerformanceDetails in the helper); only that section's fields are set.
struct PerformanceDetail: Decodable {
    struct Frequency: Decodable { var all: Double?; var performance: Double?; var efficiency: Double? }
    struct Limits: Decodable { var scheduler: Int?; var cpus: Int?; var speed: Int? }
    struct WiFi: Decodable {
        var ssid: String?
        var standard: String?
        var band: String?
        var channel: Int?
        var width: Int?
        var transmitRate: Double?
        var rssi: Double?
        var noise: Double?
    }
    struct Volume: Decodable, Identifiable {
        var name: String
        var path: String
        var format: String?
        var total: Double
        var free: Double
        var isInternal: Bool?
        var removable: Bool?
        var root: Bool?
        var id: String { path }
        enum CodingKeys: String, CodingKey {
            case name, path, format, total, free, removable, root
            case isInternal = "internal"
        }
    }
    struct Reading: Decodable, Identifiable {
        var name: String
        var key: String
        var value: Double
        var id: String { key }
    }
    struct Fan: Decodable {
        var rpm: Double?
        var min: Double?
        var max: Double?
        var target: Double?
        var mode: String?
    }
    struct Process: Decodable, Identifiable {
        var pid: Int
        var name: String
        var cpu: Double?
        var memory: Double?
        var gpu: Double?
        var down: Double?
        var up: Double?
        var read: Double?
        var write: Double?
        var id: Int { pid }
    }

    // CPU
    var loadAverage: [Double]?
    var uptime: Double?
    var coreTypes: [String]?
    var model: String?
    var frequency: Frequency?
    var limits: Limits?
    // Memory
    var active: Double?
    var inactive: Double?
    var freePages: Double?
    var swapins: Double?
    var swapouts: Double?
    // GPU
    var memoryUsed: Double?
    var memoryAllocated: Double?
    var cores: Int?
    var anePower: Double?
    var aneUtilization: Double?
    // Network
    var online: Bool?
    var interface: String?
    var displayName: String?
    var type: String?
    var mac: String?
    var ipv4: [String]?
    var ipv6: [String]?
    var dns: [String]?
    var linkSpeed: Double?
    var wifi: WiFi?
    // Disk
    var volumes: [Volume]?
    var totalRead: Double?
    var totalWritten: Double?
    // Sensors
    var temperatures: [Reading]?
    var voltages: [Reading]?
    var power: [Reading]?
    var fans: [Fan]?
    // Every section: its top processes
    var processes: [Process]?
}

@MainActor
final class PerformanceMonitor: ObservableObject {
    static let shared = PerformanceMonitor()
    static let historyLength = 60

    @Published private(set) var snapshot: PerformanceSnapshot?
    @Published private(set) var history: [String: [Double]] = [:]
    @Published private(set) var helperUnavailable = false
    /// The detail page on screen (nil: the card grid). Changing it reads that section right away.
    @Published var section: PerformanceSection? {
        didSet {
            guard section != oldValue else { return }
            detail = nil
            if task != nil { restart() }
        }
    }
    @Published private(set) var detail: PerformanceDetail?

    private var viewers = 0
    private var task: Task<Void, Never>?

    /// Called when the page appears / disappears; sampling runs while at least one is visible.
    func begin() {
        viewers += 1
        guard task == nil else { return }
        restart()
    }

    private func restart() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sample()
                let interval = max(1, Defaults[.performanceRefreshInterval])
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func end() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        task?.cancel()
        task = nil
    }

    private func sample() async {
        let requested = section
        guard let data = await XPCHelperClient.shared.performanceSnapshot(detail: requested?.rawValue),
              let reading = try? JSONDecoder().decode(PerformanceSnapshot.self, from: data) else {
            helperUnavailable = true
            return
        }
        helperUnavailable = false
        snapshot = reading
        if requested == section { detail = reading.detail }
        record("cpu", reading.cpu?.total)
        record("cpuUser", reading.cpu?.user)
        record("cpuSystem", reading.cpu?.system)
        record("pressure", reading.memory?.pressure)
        if let detail = reading.detail {
            record("gpuMemory", detail.memoryUsed)
            record("ane", detail.aneUtilization)
        }
        record("gpu", reading.gpu?.utilization)
        if let used = reading.memory?.used, let total = reading.memory?.total, total > 0 { record("memory", used / total) }
        record("down", reading.network?.down)
        record("up", reading.network?.up)
        record("read", reading.disk?.read)
        record("write", reading.disk?.write)
        record("temperature", reading.sensors?.soc)
    }

    private func record(_ key: String, _ value: Double?) {
        guard let value, value.isFinite else { return }
        var series = history[key, default: []]
        series.append(value)
        if series.count > Self.historyLength { series.removeFirst(series.count - Self.historyLength) }
        history[key] = series
    }
}
