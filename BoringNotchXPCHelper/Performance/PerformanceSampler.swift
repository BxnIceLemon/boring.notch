//
//  PerformanceSampler.swift
//  BoringNotchXPCHelper
//
//  System performance readings for the notch's Performance page, following the approach of
//  exelban/stats (MIT): CPU from host_processor_info, memory from host_statistics64, GPU from
//  the IOAccelerator's PerformanceStatistics, network from getifaddrs counters, disk activity
//  from IOBlockStorageDriver statistics, temperatures from the HID sensor hub and fans from
//  the SMC. Runs in the helper because the sandboxed app can't open the SMC or HID services.
//
//  Rates (CPU load, bytes per second) are deltas against the previous call, so the first
//  call after the helper starts reports them as 0.
//

import Foundation
import IOKit
import SystemConfiguration

final class PerformanceSampler {
    static let shared = PerformanceSampler()

    private let lock = NSLock()
    private var lastTime: Date?
    private var lastCPUTicks: [[UInt32]] = []          // per core: user, system, idle, nice
    private var lastNet: (down: UInt64, up: UInt64)?
    private var lastDisk: (read: UInt64, write: UInt64)?
    private var processCache: (at: Date, list: [JSONObject])?
    private(set) lazy var coreTypes: [Int: String] = Self.readCoreTypes()
    private(set) lazy var smc = SMCReader()
    private(set) lazy var hid = HIDSensorReader(page: 0xff00, usage: 5, eventType: HIDSensorReader.temperature)
    private lazy var details = PerformanceDetails(sampler: self)

    /// One reading of everything, as JSON-friendly values. `detail` ("cpu", "memory", "gpu",
    /// "network", "disk", "sensors") adds that section's detail page data under "detail".
    func snapshot(detail: String? = nil) -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let elapsed = lastTime.map { now.timeIntervalSince($0) } ?? 0
        lastTime = now

        var result: JSONObject = ["time": now.timeIntervalSince1970]
        result["cpu"] = cpu()
        result["memory"] = memory()
        result["gpu"] = gpu() ?? NSNull()
        result["network"] = network(elapsed: elapsed)
        result["disk"] = disk(elapsed: elapsed)
        result["sensors"] = sensors()
        result["processes"] = topProcesses(now: now)
        if let detail { result["detail"] = details.read(detail, base: result, elapsed: elapsed) }
        return result
    }

    // MARK: - CPU

    private func cpu() -> JSONObject {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [:] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }

        var ticks: [[UInt32]] = []
        for core in 0..<Int(count) {
            let base = Int(CPU_STATE_MAX) * core
            ticks.append([CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE, CPU_STATE_NICE]
                .map { UInt32(bitPattern: info[base + Int($0)]) })
        }
        defer { lastCPUTicks = ticks }
        guard lastCPUTicks.count == ticks.count else {
            return ["total": 0, "user": 0, "system": 0, "perCore": [Double](repeating: 0, count: ticks.count)]
        }

        var perCore: [Double] = []
        var user: UInt64 = 0, system: UInt64 = 0, all: UInt64 = 0
        for (now, before) in zip(ticks, lastCPUTicks) {
            let d = zip(now, before).map { UInt64($0 &- $1) }   // wrapping counters
            let busy = d[0] + d[1] + d[3]
            let total = busy + d[2]
            perCore.append(total > 0 ? Double(busy) / Double(total) : 0)
            user += d[0] + d[3]; system += d[1]; all += total
        }
        var out: JSONObject = [
            "total": all > 0 ? Double(user + system) / Double(all) : 0,
            "user": all > 0 ? Double(user) / Double(all) : 0,
            "system": all > 0 ? Double(system) / Double(all) : 0,
            "perCore": perCore,
        ]
        // Apple silicon: average the performance and efficiency clusters separately.
        for (type, key) in [("P", "performance"), ("E", "efficiency")] {
            let ids = coreTypes.filter { $0.value == type }.map(\.key).filter { $0 < perCore.count }
            if !ids.isEmpty {
                out[key] = ids.map { perCore[$0] }.reduce(0, +) / Double(ids.count)
                out[key + "Cores"] = ids.count
            }
        }
        return out
    }

    /// logical CPU id → "P" / "E", from IODeviceTree:/cpus (cluster-type), like Stats' SystemKit.
    private static func readCoreTypes() -> [Int: String] {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return [:] }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var types: [Int: String] = [:]
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let props = ioProperties(entry),
                  let cluster = props["cluster-type"] as? Data,
                  let type = String(data: cluster, encoding: .ascii)?.trimmingCharacters(in: .controlCharacters) else { continue }
            // A number on current chips; raw bytes on some older device trees.
            if let id = props["logical-cpu-id"] as? NSNumber {
                types[id.intValue] = type
            } else if let data = props["logical-cpu-id"] as? Data, data.count >= 4 {
                types[Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })] = type
            }
        }
        return types
    }

    // MARK: - Memory

    private func memory() -> JSONObject {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        } == KERN_SUCCESS
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard ok else { return ["total": total] }

        let page = Double(vm_kernel_page_size)
        let active = Double(stats.active_count) * page
        let inactive = Double(stats.inactive_count) * page
        let speculative = Double(stats.speculative_count) * page
        let wired = Double(stats.wire_count) * page
        let compressed = Double(stats.compressor_page_count) * page
        let purgeable = Double(stats.purgeable_count) * page
        let external = Double(stats.external_page_count) * page
        // Same formula as Stats (and Activity Monitor's "Memory Used").
        let used = active + inactive + speculative + wired + compressed - purgeable - external

        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var pressurePercent: Double?
        if sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0, (0...100).contains(level) {
            pressurePercent = Double(100 - level) / 100
        }
        var pressureLevel: Int32 = 0
        size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &size, nil, 0)
        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)

        return [
            "total": total,
            "used": max(0, used),
            "app": max(0, used - wired - compressed),
            "wired": wired,
            "compressed": compressed,
            "cached": purgeable + external,
            "pressure": pressurePercent ?? NSNull(),
            "pressureLevel": pressureLevel == 4 ? "critical" : pressureLevel == 2 ? "warning" : "normal",
            "swapUsed": Double(swap.xsu_used),
            "swapTotal": Double(swap.xsu_total),
        ]
    }

    // MARK: - GPU

    private func gpu() -> JSONObject? {
        var best: JSONObject?
        for props in Self.services("IOAccelerator") {
            guard let stats = props["PerformanceStatistics"] as? [String: Any] else { continue }
            let utilization = (stats["Device Utilization %"] ?? stats["GPU Activity(%)"]) as? NSNumber
            guard let utilization else { continue }
            var gpu: JSONObject = ["utilization": min(1, utilization.doubleValue / 100)]
            if let renderer = stats["Renderer Utilization %"] as? NSNumber { gpu["renderer"] = renderer.doubleValue / 100 }
            if let tiler = stats["Tiler Utilization %"] as? NSNumber { gpu["tiler"] = tiler.doubleValue / 100 }
            if let model = props["model"] as? String { gpu["name"] = model }
            else if let model = props["model"] as? Data { gpu["name"] = String(decoding: model, as: UTF8.self).trimmingCharacters(in: .controlCharacters) }
            // Several accelerators (e.g. a discrete GPU): show the busiest.
            if (best?["utilization"] as? Double ?? -1) < (gpu["utilization"] as? Double ?? 0) { best = gpu }
        }
        return best
    }

    // MARK: - Network

    private func network(elapsed: TimeInterval) -> JSONObject {
        let primary = Self.primaryInterface()
        var down: UInt64 = 0, up: UInt64 = 0
        var addrs: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&addrs) == 0, let first = addrs {
            defer { freeifaddrs(addrs) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ifa = cursor {
                defer { cursor = ifa.pointee.ifa_next }
                guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                      let data = ifa.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
                let name = String(cString: ifa.pointee.ifa_name)
                // The primary interface only (Stats' default): summing every interface counts VPN
                // and bridged traffic twice. Without one, fall back to all physical interfaces.
                if let primary { guard name == primary else { continue } }
                else { guard name.hasPrefix("en") else { continue } }
                down += UInt64(data.pointee.ifi_ibytes)
                up += UInt64(data.pointee.ifi_obytes)
            }
        }
        var out: JSONObject = ["interface": primary ?? NSNull(), "downTotal": Double(down), "upTotal": Double(up),
                               "down": 0.0, "up": 0.0]
        // if_data counters are 32-bit and wrap; a wrap or an interface change shows as a drop.
        if let last = lastNet, elapsed > 0, down >= last.down, up >= last.up {
            out["down"] = Double(down - last.down) / elapsed
            out["up"] = Double(up - last.up) / elapsed
        }
        lastNet = (down, up)
        return out
    }

    static func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "BoringNotch.performance" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return global["PrimaryInterface"] as? String
    }

    // MARK: - Disk

    private func disk(elapsed: TimeInterval) -> JSONObject {
        var out: JSONObject = ["read": 0.0, "write": 0.0]
        let root = URL(fileURLWithPath: "/")
        if let values = try? root.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            if let total = values.volumeTotalCapacity { out["total"] = Double(total) }
            if let free = values.volumeAvailableCapacityForImportantUsage { out["free"] = Double(free) }
        }
        var read: UInt64 = 0, write: UInt64 = 0
        for props in Self.services("IOBlockStorageDriver") {
            guard let stats = props["Statistics"] as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        if let last = lastDisk, elapsed > 0, read >= last.read, write >= last.write {
            out["read"] = Double(read - last.read) / elapsed
            out["write"] = Double(write - last.write) / elapsed
        }
        lastDisk = (read, write)
        return out
    }

    // MARK: - Sensors

    private func sensors() -> JSONObject {
        var out: JSONObject = [:]
        let temps = hid.read()
        // Apple silicon die sensors ("PMU tdie…", "PMU2 tdie…"); the hottest one, like the
        // "CPU" reading of most monitors.
        let dies = temps.filter { $0.name.contains("tdie") }.map(\.value)
        if let hottest = (dies.isEmpty ? temps.map(\.value) : dies).max() { out["soc"] = hottest }
        if !dies.isEmpty { out["socAverage"] = dies.reduce(0, +) / Double(dies.count) }
        if let battery = temps.first(where: { $0.name.localizedCaseInsensitiveContains("battery") || $0.name.hasPrefix("gas gauge") }) {
            out["battery"] = battery.value
        }

        var fans: [JSONObject] = []
        let count = Int(smc.value("FNum") ?? 0)
        for i in 0..<min(count, 4) {
            guard let rpm = smc.value("F\(i)Ac") else { continue }
            var fan: JSONObject = ["rpm": rpm]
            if let min = smc.value("F\(i)Mn") { fan["min"] = min }
            if let max = smc.value("F\(i)Mx") { fan["max"] = max }
            fans.append(fan)
        }
        out["fans"] = fans
        return out
    }

    // MARK: - Processes

    /// The busiest processes by CPU, from `ps` like Stats' ProcessReader. Cached for 3 seconds.
    private func topProcesses(now: Date) -> [JSONObject] {
        if let cache = processCache, now.timeIntervalSince(cache.at) < 3 { return cache.list }
        guard let result = try? Subprocess.run("/bin/ps", ["-Aceo", "pid,pcpu,rss,comm", "-r"], timeout: 3),
              result.status == 0 else { return processCache?.list ?? [] }
        var list: [JSONObject] = []
        for line in result.stdoutText.split(separator: "\n").dropFirst().prefix(5) {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int(parts[0]), let cpu = Double(parts[1]), let rss = Double(parts[2]) else { continue }
            list.append(["pid": pid, "cpu": cpu, "memory": rss * 1024, "name": String(parts[3])])
        }
        processCache = (now, list)
        return list
    }

    // MARK: - IOKit helpers

    static func services(_ className: String) -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var list: [[String: Any]] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            if let props = ioProperties(entry) { list.append(props) }
            IOObjectRelease(entry)
        }
        return list
    }

    static func ioProperties(_ entry: io_registry_entry_t) -> [String: Any]? {
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return props?.takeRetainedValue() as? [String: Any]
    }
}

// MARK: - SMC (fans)

/// Minimal read-only AppleSMC client (Stats' SMC.swift, reading only).
final class SMCReader {
    private struct KeyData {
        typealias Bytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                           UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                           UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                           UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
        struct Vers { var major: UInt8 = 0; var minor: UInt8 = 0; var build: UInt8 = 0; var reserved: UInt8 = 0; var release: UInt16 = 0 }
        struct LimitData { var version: UInt16 = 0; var length: UInt16 = 0; var cpu: UInt32 = 0; var gpu: UInt32 = 0; var mem: UInt32 = 0 }
        struct KeyInfo { var dataSize: IOByteCount32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }
        var key: UInt32 = 0
        var vers = Vers()
        var limit = LimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private var connection: io_connect_t = 0

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        if IOServiceOpen(service, mach_task_self_, 0, &connection) != kIOReturnSuccess { connection = 0 }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    func value(_ key: String) -> Double? {
        guard connection != 0, key.utf8.count == 4 else { return nil }
        var input = KeyData()
        var output = KeyData()
        input.key = key.utf8.reduce(0) { $0 << 8 | UInt32($1) }
        input.data8 = 9                                    // read key info
        guard call(&input, &output), output.result == 0 else { return nil }
        let info = output.keyInfo
        input.keyInfo.dataSize = info.dataSize
        input.data8 = 5                                    // read bytes
        output = KeyData()
        guard call(&input, &output), output.result == 0 else { return nil }

        let bytes = withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(min(info.dataSize, 32)))) }
        let type = String(bytes: withUnsafeBytes(of: info.dataType.bigEndian) { Array($0) }, encoding: .ascii) ?? ""
        switch type {
        case "flt ": return bytes.count >= 4 ? Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float32.self) }) : nil
        case "ui8 ": return bytes.first.map(Double.init)
        case "ui16": return bytes.count >= 2 ? Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) : nil
        case "ui32": return bytes.count >= 4 ? Double(bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) : nil
        case "fpe2": return bytes.count >= 2 ? Double(Int(bytes[0]) << 6 + Int(bytes[1]) >> 2) : nil
        case "sp78": return bytes.count >= 2 ? Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256 : nil
        default: return nil
        }
    }

    private func call(_ input: inout KeyData, _ output: inout KeyData) -> Bool {
        var size = MemoryLayout<KeyData>.stride
        return IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<KeyData>.stride, &output, &size) == kIOReturnSuccess
    }
}

// MARK: - HID temperature sensors (Apple silicon)

/// Reads the HID sensor hub's services of one kind (the private IOHIDEventSystemClient API that
/// Stats' reader.m uses), resolved at run time so a missing symbol only disables those sensors.
/// Temperatures: page 0xff00 usage 5; voltages: page 0xff08 usage 3 (power events).
final class HIDSensorReader {
    static let temperature: Int64 = 15                    // kIOHIDEventTypeTemperature
    static let power: Int64 = 25                          // kIOHIDEventTypePower

    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias FloatValueFn = @convention(c) (AnyObject, Int32) -> Double

    private let client: AnyObject?
    private let copyServices: CopyServicesFn?
    private let copyProperty: CopyPropertyFn?
    private let copyEvent: CopyEventFn?
    private let floatValue: FloatValueFn?

    private let eventType: Int64

    init(page: Int, usage: Int, eventType: Int64) {
        self.eventType = eventType
        let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        func load<T>(_ name: String, _: T.Type) -> T? {
            dlsym(iokit, name).map { unsafeBitCast($0, to: T.self) }
        }
        copyServices = load("IOHIDEventSystemClientCopyServices", CopyServicesFn.self)
        copyProperty = load("IOHIDServiceClientCopyProperty", CopyPropertyFn.self)
        copyEvent = load("IOHIDServiceClientCopyEvent", CopyEventFn.self)
        floatValue = load("IOHIDEventGetFloatValue", FloatValueFn.self)
        guard let create = load("IOHIDEventSystemClientCreate", CreateFn.self),
              let setMatching = load("IOHIDEventSystemClientSetMatching", SetMatchingFn.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue() else {
            self.client = nil
            return
        }
        _ = setMatching(client, ["PrimaryUsagePage": page, "PrimaryUsage": usage] as CFDictionary)
        self.client = client
    }

    func read() -> [(name: String, value: Double)] {
        guard let client, let copyServices, let copyProperty, let copyEvent, let floatValue,
              let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] else { return [] }
        let field = Int32(eventType << 16)                // IOHIDEventFieldBase(type)
        var readings: [(String, Double)] = []
        for service in services {
            guard let name = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  let event = copyEvent(service, eventType, 0, 0)?.takeRetainedValue() else { continue }
            let value = floatValue(event, field)
            if eventType == Self.temperature {
                if value > 0, value < 150 { readings.append((name, value)) }
            } else if value.isFinite {
                readings.append((name, value))
            }
        }
        return readings
    }
}
