//
//  PerformanceDetails.swift
//  BoringNotchXPCHelper
//
//  Detail-page data for the Performance tab, at the granularity of exelban/stats' popups:
//  CPU (system/user/idle, cluster load and frequency, load average, uptime, limits, top
//  processes), memory (breakdown, swap, pressure, top processes), GPU (utilization, memory,
//  cores, Neural Engine, top processes), network (interface, addresses, DNS, Wi-Fi, totals, top
//  processes), disk (volumes, totals, top processes) and sensors (every temperature, voltage,
//  current and power reading, fans). Only the open page's section is read, so the per-process
//  scans run only while someone looks at them.
//

import AppKit
import CoreWLAN
import Foundation
import IOKit
import SystemConfiguration

final class PerformanceDetails {
    private unowned let sampler: PerformanceSampler

    private lazy var frequency = CPUFrequencyReader()
    private lazy var ane = ANEPowerReader()
    private lazy var hidVoltage = HIDSensorReader(page: 0xff08, usage: 3, eventType: HIDSensorReader.power)

    private var limitsCache: (at: Date, value: JSONObject)?
    private var gpuClients: (time: UInt64, clients: [UInt64: GPUClient])?
    private var netProcesses: (time: Date, bytes: [Int: (name: String, down: UInt64, up: UInt64)])?
    private var diskIO: (time: Date, bytes: [Int32: (read: UInt64, write: UInt64)])?

    static let processLimit = 8

    init(sampler: PerformanceSampler) { self.sampler = sampler }

    func read(_ section: String, base: JSONObject, elapsed: TimeInterval) -> JSONObject {
        switch section {
        case "cpu": return cpu()
        case "memory": return memory()
        case "gpu": return gpu(base: base)
        case "network": return network()
        case "disk": return disk()
        case "sensors": return sensors()
        default: return [:]
        }
    }

    // MARK: - CPU

    private func cpu() -> JSONObject {
        var out: JSONObject = [:]
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 { out["loadAverage"] = loads }
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 {
            out["uptime"] = Date().timeIntervalSince1970 - Double(boot.tv_sec)
        }
        let types = sampler.coreTypes
        if let last = types.keys.max() { out["coreTypes"] = (0...last).map { types[$0] ?? "" } }
        if let model = Self.sysctlString("machdep.cpu.brand_string") { out["model"] = model }
        if let freq = frequency.read() { out["frequency"] = freq }
        out["limits"] = limits()
        out["processes"] = Self.psTop(sortFlag: "-r")
        return out
    }

    /// `pmset -g therm` (Stats' LimitReader): scheduler / available CPUs / speed limit, when the
    /// system reports them. Cached for 10 seconds.
    private func limits() -> JSONObject {
        if let cache = limitsCache, Date().timeIntervalSince(cache.at) < 10 { return cache.value }
        var value: JSONObject = [:]
        if let result = try? Subprocess.run("/usr/bin/pmset", ["-g", "therm"], timeout: 3), result.status == 0 {
            for line in result.stdoutText.split(separator: "\n") {
                let digits = line.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
                guard let number = Int(digits) else { continue }
                if line.contains("Scheduler") { value["scheduler"] = number }
                else if line.contains("CPUs") { value["cpus"] = number }
                else if line.contains("Speed") { value["speed"] = number }
            }
        }
        limitsCache = (Date(), value)
        return value
    }

    // MARK: - Memory

    private func memory() -> JSONObject {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var out: JSONObject = [:]
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        } == KERN_SUCCESS
        if ok {
            let page = Double(vm_kernel_page_size)
            out["active"] = Double(stats.active_count) * page
            out["inactive"] = Double(stats.inactive_count) * page
            out["freePages"] = Double(stats.free_count) * page
            out["swapins"] = Double(stats.swapins)
            out["swapouts"] = Double(stats.swapouts)
        }
        out["processes"] = Self.psTop(sortFlag: "-m")
        return out
    }

    // MARK: - GPU

    private struct GPUClient { let pid: Int; let name: String; let time: UInt64; let queues: Int }

    private func gpu(base: JSONObject) -> JSONObject {
        var out: JSONObject = [:]
        for props in PerformanceSampler.services("IOAccelerator") {
            guard let stats = props["PerformanceStatistics"] as? [String: Any] else { continue }
            if let used = stats["In use system memory"] as? NSNumber { out["memoryUsed"] = used.doubleValue }
            if let alloc = stats["Alloc system memory"] as? NSNumber { out["memoryAllocated"] = alloc.doubleValue }
            if let cores = props["gpu-core-count"] as? NSNumber { out["cores"] = cores.intValue }
            break
        }
        if let power = ane.read() {
            out["anePower"] = power
            out["aneUtilization"] = min(1, power / Self.maxANEPower())
        }
        out["processes"] = gpuProcesses() ?? NSNull()
        return out
    }

    /// Per-process GPU time from the accelerator's user clients (Stats' GPU ProcessReader).
    /// nil on the first call (no baseline yet); [] when nothing used the GPU.
    private func gpuProcesses() -> [JSONObject]? {
        var clients: [UInt64: GPUClient] = [:]
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        while case let accelerator = IOIteratorNext(iterator), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS,
                      let props = PerformanceSampler.ioProperties(child),
                      let creator = props["IOUserClientCreator"] as? String, creator.hasPrefix("pid "),
                      let queues = props["AppUsage"] as? [[String: Any]] else { continue }
                let parts = creator.dropFirst(4).split(separator: ",", maxSplits: 1)
                guard let pid = parts.first.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), pid > 0 else { continue }
                let times = queues.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }
                guard !times.isEmpty else { continue }
                let name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "\(pid)"
                clients[id] = GPUClient(pid: pid, name: name, time: times.reduce(0, +), queues: times.count)
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        defer { gpuClients = (now, clients) }
        guard let previous = gpuClients, now > previous.time else { return nil }
        let elapsed = Double(now - previous.time)
        var usage: [Int: (name: String, value: Double)] = [:]
        for (id, client) in clients {
            guard let before = previous.clients[id], before.pid == client.pid, before.queues == client.queues,
                  client.time >= before.time else { continue }
            usage[client.pid, default: (client.name, 0)].value += Double(client.time - before.time) / elapsed
        }
        return usage.sorted { $0.value.value > $1.value.value }.prefix(Self.processLimit).map { pid, item in
            ["pid": pid, "name": Self.processName(pid) ?? item.name, "gpu": min(1, item.value)]
        }
    }

    /// Stats' table of the Neural Engine's peak power, used to turn power into a load figure.
    private static func maxANEPower() -> Double {
        let brand = sysctlString("machdep.cpu.brand_string") ?? ""
        let generation = Int(brand.split(separator: " ").first { $0.hasPrefix("M") }?.dropFirst() ?? "") ?? 0
        let ultra = brand.contains("Ultra")
        switch generation {
        case 1: return ultra ? 4 : 2
        case 2: return ultra ? 5 : 2.5
        case 3: return ultra ? 6 : 3
        case 4: return 6
        case 5: return ultra ? 16 : 8
        case 6: return 16
        default: return 8
        }
    }

    // MARK: - Network

    private func network() -> JSONObject {
        var out: JSONObject = [:]
        guard let name = PerformanceSampler.primaryInterface() else {
            out["online"] = false
            return out
        }
        out["online"] = true
        out["interface"] = name

        if let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface],
           let match = all.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == name }) {
            if let display = SCNetworkInterfaceGetLocalizedDisplayName(match) as String? { out["displayName"] = display }
            if let type = SCNetworkInterfaceGetInterfaceType(match) as String? {
                out["type"] = type == (kSCNetworkInterfaceTypeIEEE80211 as String) ? "wifi"
                    : type == (kSCNetworkInterfaceTypeEthernet as String) ? "ethernet" : type
            }
        }

        var ipv4: [String] = [], ipv6: [String] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&addrs) == 0, let first = addrs {
            defer { freeifaddrs(addrs) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ifa = cursor {
                defer { cursor = ifa.pointee.ifa_next }
                guard String(cString: ifa.pointee.ifa_name) == name, let addr = ifa.pointee.ifa_addr else { continue }
                switch Int32(addr.pointee.sa_family) {
                case AF_INET, AF_INET6:
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let text = String(cString: host)
                        if addr.pointee.sa_family == UInt8(AF_INET) { ipv4.append(text) } else if !text.hasPrefix("fe80") { ipv6.append(text) }
                    }
                case AF_LINK:
                    addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl in
                        let length = Int(dl.pointee.sdl_alen)
                        guard length == 6 else { return }
                        let offset = Int(dl.pointee.sdl_nlen)
                        let bytes = withUnsafeBytes(of: dl.pointee.sdl_data) { Array($0) }
                        if bytes.count >= offset + length {
                            out["mac"] = bytes[offset..<offset + length].map { String(format: "%02x", $0) }.joined(separator: ":")
                        }
                    }
                    if let data = ifa.pointee.ifa_data?.assumingMemoryBound(to: if_data.self), data.pointee.ifi_baudrate > 0 {
                        out["linkSpeed"] = Double(data.pointee.ifi_baudrate)       // bits per second
                    }
                default: break
                }
            }
        }
        out["ipv4"] = ipv4
        out["ipv6"] = ipv6

        if let store = SCDynamicStoreCreate(nil, "BoringNotch.performance" as CFString, nil, nil),
           let dns = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
           let servers = dns["ServerAddresses"] as? [String] {
            out["dns"] = servers
        }

        if let wifi = CWWiFiClient.shared().interface(withName: name), wifi.powerOn() {
            var w: JSONObject = [:]
            if let ssid = wifi.ssid() { w["ssid"] = ssid }       // nil without Location Services access
            w["standard"] = Self.phyMode(wifi.activePHYMode())
            if let channel = wifi.wlanChannel() {
                w["channel"] = channel.channelNumber
                w["band"] = switch channel.channelBand {
                case .band2GHz: "2.4 GHz"
                case .band5GHz: "5 GHz"
                case .band6GHz: "6 GHz"
                default: ""
                }
                w["width"] = switch channel.channelWidth {
                case .width20MHz: 20
                case .width40MHz: 40
                case .width80MHz: 80
                case .width160MHz: 160
                default: 0
                }
            }
            let rate = wifi.transmitRate()
            if rate > 0 { w["transmitRate"] = rate }               // Mbps
            let rssi = wifi.rssiValue()
            if rssi != 0 { w["rssi"] = rssi; w["noise"] = wifi.noiseMeasurement() }
            out["wifi"] = w
        }

        out["processes"] = networkProcesses() ?? NSNull()
        return out
    }

    private static func phyMode(_ mode: CWPHYMode) -> String {
        switch mode {
        case .mode11a: return "802.11a"
        case .mode11b: return "802.11b"
        case .mode11g: return "802.11g"
        case .mode11n: return "Wi-Fi 4 (802.11n)"
        case .mode11ac: return "Wi-Fi 5 (802.11ac)"
        case .mode11ax: return "Wi-Fi 6 (802.11ax)"
        default:
            // Wi-Fi 7 (802.11be) is newer than some SDKs' enum.
            return mode.rawValue == 7 ? "Wi-Fi 7 (802.11be)" : ""
        }
    }

    /// Per-process bytes from `nettop` (Stats' Net ProcessReader), as rates against the last call.
    private func networkProcesses() -> [JSONObject]? {
        let columns = "time,interface,state,rx_dupe,rx_ooo,re-tx,rtt_avg,rcvsize,tx_win,tc_class,tc_mgt,cc_algo,P,C,R,W,arch"
        guard let result = try? Subprocess.run("/usr/bin/nettop", ["-P", "-L", "1", "-n", "-k", columns],
                                               environment: ["LC_ALL": "en_US.UTF-8", "NSUnbufferedIO": "YES"], timeout: 5),
              result.status == 0 else { return [] }
        var bytes: [Int: (name: String, down: UInt64, up: UInt64)] = [:]
        for line in result.stdoutText.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { continue }
            let label = fields[0].split(separator: ".")
            guard let pid = label.last.flatMap({ Int($0) }),
                  let down = UInt64(fields[1]), let up = UInt64(fields[2]) else { continue }
            bytes[pid] = (label.dropLast().joined(separator: "."), down, up)
        }
        let now = Date()
        defer { netProcesses = (now, bytes) }
        guard let previous = netProcesses else { return nil }
        let elapsed = max(now.timeIntervalSince(previous.time), 0.5)
        var rows: [(pid: Int, name: String, down: Double, up: Double)] = []
        for (pid, item) in bytes {
            guard let before = previous.bytes[pid], item.down >= before.down, item.up >= before.up else { continue }
            let down = Double(item.down - before.down) / elapsed, up = Double(item.up - before.up) / elapsed
            if down > 0 || up > 0 { rows.append((pid, item.name, down, up)) }
        }
        return rows.sorted { $0.down + $0.up > $1.down + $1.up }.prefix(Self.processLimit).map {
            ["pid": $0.pid, "name": Self.processName($0.pid) ?? $0.name, "down": $0.down, "up": $0.up]
        }
    }

    // MARK: - Disk

    private func disk() -> JSONObject {
        var out: JSONObject = [:]
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeLocalizedFormatDescriptionKey, .volumeTotalCapacityKey,
                                      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
                                      .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        var volumes: [JSONObject] = []
        for url in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == true,
                  let total = values.volumeTotalCapacity, total > 0 else { continue }
            let free = values.volumeAvailableCapacityForImportantUsage.map(Double.init) ?? values.volumeAvailableCapacity.map(Double.init) ?? 0
            volumes.append([
                "name": values.volumeName ?? url.lastPathComponent,
                "path": url.path,
                "format": values.volumeLocalizedFormatDescription ?? "",
                "total": Double(total),
                "free": free,
                "internal": values.volumeIsInternal ?? false,
                "removable": values.volumeIsRemovable ?? false,
                "root": values.volumeIsRootFileSystem ?? false,
            ])
        }
        out["volumes"] = volumes

        var read: UInt64 = 0, written: UInt64 = 0
        for props in PerformanceSampler.services("IOBlockStorageDriver") {
            guard let stats = props["Statistics"] as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            written += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        out["totalRead"] = Double(read)
        out["totalWritten"] = Double(written)
        out["processes"] = diskProcesses() ?? NSNull()
        return out
    }

    /// Per-process disk I/O from proc_pid_rusage (Stats' Disk ProcessReader), as rates.
    private func diskProcesses() -> [JSONObject]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        var bytes: [Int32: (read: UInt64, write: UInt64)] = [:]
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            var usage = rusage_info_current()
            let ok = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
            }
            if ok == 0 { bytes[pid] = (usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten) }
        }
        let now = Date()
        defer { diskIO = (now, bytes) }
        guard let previous = diskIO else { return nil }
        let elapsed = max(now.timeIntervalSince(previous.time), 0.5)
        var rows: [(pid: Int32, read: Double, write: Double)] = []
        for (pid, item) in bytes {
            guard let before = previous.bytes[pid], item.read >= before.read, item.write >= before.write else { continue }
            let r = Double(item.read - before.read) / elapsed, w = Double(item.write - before.write) / elapsed
            if r > 0 || w > 0 { rows.append((pid, r, w)) }
        }
        return rows.sorted { $0.read + $0.write > $1.read + $1.write }.prefix(Self.processLimit).map {
            ["pid": Int($0.pid), "name": Self.processName(Int($0.pid)) ?? "\($0.pid)", "read": $0.read, "write": $0.write]
        }
    }

    // MARK: - Sensors

    private func sensors() -> JSONObject {
        var out: JSONObject = [:]
        out["temperatures"] = Self.named(sampler.hid.read().filter { $0.value < 110 }).map { ["name": $0.name, "key": $0.key, "value": $0.value] }
        // Like Stats: HID temperatures and voltages only (its HID current readings are unusable),
        // and the same plausibility limits (temperatures below 110 °C, voltages below 300 V).
        out["voltages"] = Self.named(hidVoltage.read().filter { $0.value >= 0 && $0.value < 300 })
            .map { ["name": $0.name, "key": $0.key, "value": $0.value] }

        // SMC power keys Stats lists for Apple silicon (watts); only those this Mac reports.
        let powerKeys: [(String, String)] = [("PSTR", "System total"), ("PDTR", "DC in"), ("PPBR", "Battery"),
                                             ("PCPC", "CPU package"), ("PCTR", "CPU total"), ("PC0C", "CPU core"),
                                             ("PMTR", "Memory total"), ("PGTR", "GPU total")]
        out["power"] = powerKeys.compactMap { key, name -> JSONObject? in
            guard let value = sampler.smc.value(key), value > 0, value < 1000 else { return nil }
            return ["name": name, "key": key, "value": value]
        }

        var fans: [JSONObject] = []
        for i in 0..<min(Int(sampler.smc.value("FNum") ?? 0), 4) {
            var fan: JSONObject = [:]
            if let v = sampler.smc.value("F\(i)Ac") { fan["rpm"] = v }
            if let v = sampler.smc.value("F\(i)Mn") { fan["min"] = v }
            if let v = sampler.smc.value("F\(i)Mx") { fan["max"] = v }
            if let v = sampler.smc.value("F\(i)Tg") { fan["target"] = v }
            fan["mode"] = Int(sampler.smc.value("F\(i)Md") ?? sampler.smc.value("F\(i)md") ?? 0) == 1 ? "forced" : "automatic"
            if !fan.isEmpty { fans.append(fan) }
        }
        out["fans"] = fans
        return out
    }

    /// Stats' HID sensor names ("%" is the sensor's number), so e.g. "PMU tdie3" reads
    /// "Power management unit die 3". Unknown names are shown as reported.
    private static let sensorNames: [(prefix: String, suffix: String, name: String)] = [
        ("pACC MTR Temp Sensor", "", "CPU performance core %"),
        ("eACC MTR Temp Sensor", "", "CPU efficiency core %"),
        ("GPU MTR Temp Sensor", "", "GPU core %"),
        ("SOC MTR Temp Sensor", "", "SOC core %"),
        ("ANE MTR Temp Sensor", "", "Neural engine %"),
        ("ISP MTR Temp Sensor", "", "Image signal processor %"),
        ("PMGR SOC Die Temp Sensor", "", "Power manager die %"),
        ("PMU tdev", "", "Power management unit dev %"),
        ("PMU tdie", "", "Power management unit die %"),
        ("PMU2 tdev", "", "Power management unit 2 dev %"),
        ("PMU2 tdie", "", "Power management unit 2 die %"),
        ("NAND CH", " temp", "Disk %"),
    ]

    private static func named(_ readings: [(name: String, value: Double)]) -> [(key: String, name: String, value: Double)] {
        readings.map { reading -> (String, String, Double) in
            if reading.name == "gas gauge battery" { return (reading.name, "Battery", reading.value) }
            for entry in sensorNames where reading.name.hasPrefix(entry.prefix) && reading.name.hasSuffix(entry.suffix) {
                let number = reading.name.dropFirst(entry.prefix.count).dropLast(entry.suffix.count)
                guard number.isEmpty || Int(number) != nil else { continue }
                return (reading.name, entry.name.replacingOccurrences(of: "%", with: String(number)).trimmingCharacters(in: .whitespaces), reading.value)
            }
            return (reading.name, reading.name, reading.value)
        }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    // MARK: - Helpers

    /// Top processes from `ps` sorted by CPU ("-r") or memory ("-m"), with app names.
    private static func psTop(sortFlag: String) -> [JSONObject] {
        guard let result = try? Subprocess.run("/bin/ps", ["-Aceo", "pid,pcpu,rss,comm", sortFlag], timeout: 3),
              result.status == 0 else { return [] }
        return result.stdoutText.split(separator: "\n").dropFirst().prefix(processLimit).compactMap { line -> JSONObject? in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int(parts[0]), let cpu = Double(parts[1]), let rss = Double(parts[2]) else { return nil }
            return ["pid": pid, "cpu": cpu, "memory": rss * 1024, "name": processName(pid) ?? String(parts[3])]
        }
    }

    static func processName(_ pid: Int) -> String? {
        if let app = NSRunningApplication(processIdentifier: pid_t(pid)), let name = app.localizedName { return name }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(Int32(pid), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

// MARK: - IOReport (private, resolved at run time)

private enum IOReport {
    typealias CopyChannelsFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    typealias MergeFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Void
    typealias SubscribeFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> OpaquePointer?
    typealias SamplesFn = @convention(c) (OpaquePointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias DeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias StringFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    typealias CountFn = @convention(c) (CFDictionary) -> Int32
    typealias NameFn = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    typealias ResidencyFn = @convention(c) (CFDictionary, Int32) -> Int64

    static let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW)
    static func load<T>(_ name: String, _: T.Type) -> T? { dlsym(handle, name).map { unsafeBitCast($0, to: T.self) } }

    static let copyChannels = load("IOReportCopyChannelsInGroup", CopyChannelsFn.self)
    static let merge = load("IOReportMergeChannels", MergeFn.self)
    static let subscribe = load("IOReportCreateSubscription", SubscribeFn.self)
    static let samples = load("IOReportCreateSamples", SamplesFn.self)
    static let delta = load("IOReportCreateSamplesDelta", DeltaFn.self)
    static let group = load("IOReportChannelGetGroup", StringFn.self)
    static let channelName = load("IOReportChannelGetChannelName", StringFn.self)
    static let unit = load("IOReportChannelGetUnitLabel", StringFn.self)
    static let stateCount = load("IOReportStateGetCount", CountFn.self)
    static let stateName = load("IOReportStateGetNameForIndex", NameFn.self)
    static let residency = load("IOReportStateGetResidency", ResidencyFn.self)
    static let integerValue = load("IOReportSimpleGetIntegerValue", ResidencyFn.self)

    /// A subscription to the channels of `groups` ([(group, subgroup)]).
    static func subscription(_ groups: [(String, String?)]) -> (OpaquePointer, CFMutableDictionary)? {
        guard let copyChannels, let merge, let subscribe else { return nil }
        let lists = groups.compactMap { copyChannels($0.0 as CFString, $0.1 as CFString?, 0, 0, 0)?.takeRetainedValue() }
        guard let first = lists.first else { return nil }
        for other in lists.dropFirst() { merge(first, other, nil) }
        guard let channels = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, CFDictionaryGetCount(first), first),
              (channels as? [String: Any])?["IOReportChannels"] != nil else { return nil }
        var unused: Unmanaged<CFMutableDictionary>?
        guard let sub = subscribe(nil, channels, &unused, 0, nil) else { return nil }
        unused?.release()
        return (sub, channels)
    }

    static func items(_ sample: CFDictionary) -> [CFDictionary] {
        guard let list = (sample as? [String: Any])?["IOReportChannels"] as? NSArray else { return [] }
        let array = list as CFArray
        return (0..<CFArrayGetCount(array)).map { unsafeBitCast(CFArrayGetValueAtIndex(array, $0), to: CFDictionary.self) }
    }
}

/// Average cluster frequencies from IOReport "CPU Stats" residencies and the DVFS tables in the
/// pmgr node (Stats' FrequencyReader). Each call measures the interval since the previous call.
final class CPUFrequencyReader {
    private let subscription: (OpaquePointer, CFMutableDictionary)?
    private var previous: CFDictionary?
    private let eTable: [Double], pTable: [Double]

    init() {
        subscription = IOReport.subscription([("CPU Stats", "CPU Complex Performance States"),
                                              ("CPU Stats", "CPU Core Performance States")])
        let brand = PerformanceDetails.sysctlString("machdep.cpu.brand_string") ?? ""
        let generation = Int(brand.split(separator: " ").first { $0.hasPrefix("M") }?.dropFirst() ?? "") ?? 0
        var e: [Double] = [], p: [Double] = []
        for props in Self.pmgrProperties() {
            if let data = props["voltage-states1-sram"] as? Data { e = Self.table(data, m4OrLater: generation >= 4) }
            if let data = props[generation >= 5 ? "voltage-states22-sram" : "voltage-states5-sram"] as? Data {
                p = Self.table(data, m4OrLater: generation >= 4)
            }
        }
        eTable = e; pTable = p
    }

    /// {"efficiency": MHz, "performance": MHz, "all": MHz}, nil on the first call or without data.
    func read() -> JSONObject? {
        guard let (sub, channels) = subscription, let samples = IOReport.samples, let deltaFn = IOReport.delta,
              let next = samples(sub, channels, nil)?.takeRetainedValue() else { return nil }
        defer { previous = next }
        guard let previous, let delta = deltaFn(previous, next, nil)?.takeRetainedValue() else { return nil }
        var e: [Double] = [], p: [Double] = []
        for item in IOReport.items(delta) {
            guard IOReport.group?(item)?.takeUnretainedValue() as String? == "CPU Stats",
                  let name = IOReport.channelName?(item)?.takeUnretainedValue() as String? else { continue }
            if name.contains("ECPU"), let f = frequency(item, eTable) { e.append(f) }
            if name.contains("PCPU"), let f = frequency(item, pTable) { p.append(f) }
        }
        var out: JSONObject = [:]
        let eAvg = e.isEmpty ? nil : max(e.reduce(0, +) / Double(e.count), eTable.min() ?? 0)
        let pAvg = p.isEmpty ? nil : max(p.reduce(0, +) / Double(p.count), pTable.min() ?? 0)
        if let eAvg { out["efficiency"] = eAvg }
        if let pAvg { out["performance"] = pAvg }
        let eCount = Double(PerformanceDetails.sysctlInt("hw.perflevel1.logicalcpu") ?? 0)
        let pCount = Double(PerformanceDetails.sysctlInt("hw.perflevel0.logicalcpu") ?? 0)
        let weight = (eAvg != nil ? eCount : 0) + (pAvg != nil ? pCount : 0)
        if weight > 0 { out["all"] = ((eAvg ?? 0) * eCount + (pAvg ?? 0) * pCount) / weight }
        return out.isEmpty ? nil : out
    }

    private func frequency(_ item: CFDictionary, _ table: [Double]) -> Double? {
        guard !table.isEmpty, let count = IOReport.stateCount?(item), let nameFn = IOReport.stateName,
              let residencyFn = IOReport.residency else { return nil }
        let states = (0..<count).map { (name: nameFn(item, $0)?.takeUnretainedValue() as String? ?? "", value: residencyFn(item, $0)) }
        guard let offset = states.firstIndex(where: { !["IDLE", "DOWN", "OFF"].contains($0.name) }),
              states.count - offset == table.count else { return nil }
        let active = states.dropFirst(offset).reduce(0.0) { $0 + Double($1.value) }
        guard active > 0 else { return nil }
        return zip(states.dropFirst(offset), table).reduce(0.0) { $0 + Double($1.0.value) / active * $1.1 }
    }

    private static func pmgrProperties() -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("pmgr"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var list: [[String: Any]] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            if let props = PerformanceSampler.ioProperties(entry) { list.append(props) }
            IOObjectRelease(entry)
        }
        return list
    }

    /// DVFS table: 8-byte entries whose first 4 bytes are the frequency (Hz, kHz from M4 on), in MHz.
    private static func table(_ data: Data, m4OrLater: Bool) -> [Double] {
        let divisor: Double = m4OrLater ? 1000 : 1_000_000
        return stride(from: 0, to: data.count - 3, by: 8).map { i in
            let v = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
            return (Double(v) / divisor).rounded()
        }
    }
}

/// Neural Engine power from the IOReport "Energy Model" ANE channels (Stats' GPU reader), in watts.
final class ANEPowerReader {
    private let subscription: (OpaquePointer, CFMutableDictionary)?
    private var previous: (energy: Double, at: Date)?

    init() { subscription = IOReport.subscription([("Energy Model", nil)]) }

    func read() -> Double? {
        guard let (sub, channels) = subscription, let samples = IOReport.samples, let integerValue = IOReport.integerValue,
              let sample = samples(sub, channels, nil)?.takeRetainedValue() else { return nil }
        var energy = 0.0
        var found = false
        for item in IOReport.items(sample) {
            guard IOReport.group?(item)?.takeUnretainedValue() as String? == "Energy Model",
                  let name = IOReport.channelName?(item)?.takeUnretainedValue() as String?, name.hasPrefix("ANE") else { continue }
            let raw = Double(integerValue(item, 0))
            let unit = (IOReport.unit?(item)?.takeUnretainedValue() as String?)?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            let joules: Double = switch unit {
            case "mj": raw / 1e3
            case "uj", "µj": raw / 1e6
            case "pj": raw / 1e12
            default: raw / 1e9                                   // nJ
            }
            energy += joules
            found = true
        }
        guard found else { return nil }
        let now = Date()
        defer { previous = (energy, now) }
        guard let previous, now > previous.at, energy >= previous.energy else { return nil }
        return (energy - previous.energy) / now.timeIntervalSince(previous.at)
    }
}

extension PerformanceDetails {
    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
    }
}
