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
}

@MainActor
final class PerformanceMonitor: ObservableObject {
    static let shared = PerformanceMonitor()
    static let historyLength = 60

    @Published private(set) var snapshot: PerformanceSnapshot?
    @Published private(set) var history: [String: [Double]] = [:]
    @Published private(set) var helperUnavailable = false

    private var viewers = 0
    private var task: Task<Void, Never>?

    /// Called when the page appears / disappears; sampling runs while at least one is visible.
    func begin() {
        viewers += 1
        guard task == nil else { return }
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
        guard let data = await XPCHelperClient.shared.performanceSnapshot(),
              let reading = try? JSONDecoder().decode(PerformanceSnapshot.self, from: data) else {
            helperUnavailable = true
            return
        }
        helperUnavailable = false
        snapshot = reading
        record("cpu", reading.cpu?.total)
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
