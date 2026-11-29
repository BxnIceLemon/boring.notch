//
//  PerformanceView.swift
//  boringNotch
//
//  The Performance page of the open notch: CPU, GPU, memory, network, disk and temperature
//  cards, each with its current value, a one-minute sparkline and a detail line. Hovering a
//  card shows the full breakdown (top processes on the CPU card); clicking it opens that
//  section's detail page (PerformanceDetailView). Backed by PerformanceMonitor.
//

import SwiftUI

struct PerformanceView: View {
    @ObservedObject private var monitor = PerformanceMonitor.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        Group {
            if let section = monitor.section, let snapshot = monitor.snapshot {
                PerformanceDetailView(section: section, snapshot: snapshot, monitor: monitor)
                    .transition(.opacity)
            } else if let snapshot = monitor.snapshot {
                LazyVGrid(columns: columns, spacing: 6) {
                    cpuCard(snapshot).onTapGesture { open(.cpu) }
                    gpuCard(snapshot).onTapGesture { open(.gpu) }
                    memoryCard(snapshot).onTapGesture { open(.memory) }
                    networkCard(snapshot).onTapGesture { open(.network) }
                    diskCard(snapshot).onTapGesture { open(.disk) }
                    sensorsCard(snapshot).onTapGesture { open(.sensors) }
                }
                .transition(.opacity)
            } else {
                Text(monitor.helperUnavailable ? "The helper process is not responding." : "Reading system performance…")
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 2)
        .onAppear { monitor.begin() }
        .onDisappear { monitor.end() }
    }

    private func open(_ section: PerformanceSection) {
        withAnimation(.smooth(duration: 0.2)) { monitor.section = section }
    }

    // MARK: Cards

    private func cpuCard(_ s: PerformanceSnapshot) -> some View {
        let cpu = s.cpu
        var detail = String(localized: "User \(Format.percent(cpu?.user)) · System \(Format.percent(cpu?.system))")
        if let p = cpu?.performance, let e = cpu?.efficiency {
            detail = String(localized: "P \(Format.percent(p)) · E \(Format.percent(e))")
        }
        var help = [String(localized: "User \(Format.percent(cpu?.user)) · System \(Format.percent(cpu?.system))")]
        if let p = cpu?.performanceCores, let e = cpu?.efficiencyCores {
            help.append(String(localized: "\(p) performance cores, \(e) efficiency cores"))
        }
        if let processes = s.processes, !processes.isEmpty {
            help.append(String(localized: "Top processes:"))
            help += processes.map { "\($0.name)  \(Format.number($0.cpu))%  \(Format.bytes($0.memory))" }
        }
        return PerformanceCard(
            title: "CPU", icon: "cpu",
            value: Format.percent(cpu?.total), level: cpu?.total,
            detail: detail, series: [monitor.history["cpu"] ?? []], maximum: 1,
            help: help.joined(separator: "\n"))
    }

    private func gpuCard(_ s: PerformanceSnapshot) -> some View {
        let gpu = s.gpu
        var help: [String] = []
        if let name = gpu?.name { help.append(name) }
        if let renderer = gpu?.renderer { help.append(String(localized: "Renderer \(Format.percent(renderer))")) }
        if let tiler = gpu?.tiler { help.append(String(localized: "Tiler \(Format.percent(tiler))")) }
        return PerformanceCard(
            title: "GPU", icon: "display",
            value: Format.percent(gpu?.utilization), level: gpu?.utilization,
            detail: gpu?.name ?? "—", series: [monitor.history["gpu"] ?? []], maximum: 1,
            help: help.joined(separator: "\n"))
    }

    private func memoryCard(_ s: PerformanceSnapshot) -> some View {
        let m = s.memory
        let ratio = (m?.used).flatMap { used in (m?.total).map { $0 > 0 ? used / $0 : 0 } }
        let pressureColor: Color? = switch m?.pressureLevel {
        case "critical": .red
        case "warning": .yellow
        default: nil
        }
        var detail = "\(Format.bytes(m?.used)) / \(Format.bytes(m?.total))"
        if let pressure = m?.pressure { detail += " · " + String(localized: "Pressure \(Format.percent(pressure))") }
        let help = [
            String(localized: "App memory \(Format.bytes(m?.app))"),
            String(localized: "Wired \(Format.bytes(m?.wired))"),
            String(localized: "Compressed \(Format.bytes(m?.compressed))"),
            String(localized: "Cached files \(Format.bytes(m?.cached))"),
            String(localized: "Swap \(Format.bytes(m?.swapUsed)) / \(Format.bytes(m?.swapTotal))"),
        ]
        return PerformanceCard(
            title: "Memory", icon: "memorychip",
            value: Format.percent(ratio), level: ratio, levelColor: pressureColor,
            detail: detail, series: [monitor.history["memory"] ?? []], maximum: 1,
            help: help.joined(separator: "\n"))
    }

    private func networkCard(_ s: PerformanceSnapshot) -> some View {
        let n = s.network
        var detail = "↑ " + Format.speed(n?.up)
        if let interface = n?.interface { detail += " · \(interface)" }
        let help = [
            String(localized: "Received \(Format.bytes(n?.downTotal, style: .file)) since the interface came up"),
            String(localized: "Sent \(Format.bytes(n?.upTotal, style: .file))"),
        ]
        return PerformanceCard(
            title: "Network", icon: "network",
            value: "↓ " + Format.speed(n?.down), level: nil,
            detail: detail, series: [monitor.history["down"] ?? [], monitor.history["up"] ?? []], maximum: nil,
            help: help.joined(separator: "\n"))
    }

    private func diskCard(_ s: PerformanceSnapshot) -> some View {
        let d = s.disk
        let used = (d?.total).flatMap { total in (d?.free).map { total - $0 } }
        let ratio = used.flatMap { u in (d?.total).map { $0 > 0 ? u / $0 : 0 } }
        let detail = String(localized: "R \(Format.speed(d?.read)) · W \(Format.speed(d?.write))")
        let help = String(localized: "\(Format.bytes(d?.free, style: .file)) free of \(Format.bytes(d?.total, style: .file))")
        return PerformanceCard(
            title: "Disk", icon: "internaldrive",
            value: Format.percent(ratio), level: ratio,
            detail: detail, series: [monitor.history["read"] ?? [], monitor.history["write"] ?? []], maximum: nil,
            help: help)
    }

    private func sensorsCard(_ s: PerformanceSnapshot) -> some View {
        let sensors = s.sensors
        let fans = sensors?.fans ?? []
        var detail = "—"
        if let fan = fans.first?.rpm {
            detail = String(localized: "Fan \(Format.number(fan, digits: 0)) rpm")
        } else if let battery = sensors?.battery {
            detail = String(localized: "Battery \(Format.temperature(battery))")
        }
        var help: [String] = []
        if let average = sensors?.socAverage { help.append(String(localized: "Average \(Format.temperature(average))")) }
        for (i, fan) in fans.enumerated() {
            if let rpm = fan.rpm, let min = fan.min, let max = fan.max {
                help.append(String(localized: "Fan \(i + 1): \(Format.number(rpm, digits: 0)) rpm (\(Format.number(min, digits: 0))–\(Format.number(max, digits: 0)))"))
            }
        }
        // 50 °C and below reads as idle, 100 °C as full scale.
        let level = sensors?.soc.map { min(1, max(0, ($0 - 50) / 50)) }
        return PerformanceCard(
            title: "Temperature", icon: "thermometer.medium",
            value: sensors?.soc.map(Format.temperature) ?? "—", level: level,
            detail: detail, series: [monitor.history["temperature"] ?? []], maximum: nil,
            help: help.joined(separator: "\n"))
    }
}

// MARK: - Card

private struct PerformanceCard: View {
    let title: LocalizedStringKey
    let icon: String
    let value: String
    /// 0…1, colours the value (green → yellow → red); nil keeps it white.
    let level: Double?
    var levelColor: Color?
    let detail: String
    /// One or two series; the second is drawn as a thinner line (upload, writes).
    let series: [[Double]]
    /// Fixed top of the sparkline scale (1 for ratios); nil scales to the largest value shown.
    let maximum: Double?
    let help: String
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
                Text(title).font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.gray)
            Text(value)
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(.system(size: 9))
                .monospacedDigit()
                .foregroundStyle(.gray)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
        .background(alignment: .bottom) {
            Sparkline(series: series, maximum: maximum)
                .frame(height: 30)
                .padding(.horizontal, 1)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(hovering ? 0.1 : 0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
        .help(help)
    }

    private var valueColor: Color {
        if let levelColor { return levelColor }
        guard let level else { return .white }
        switch level {
        case ..<0.6: return .white
        case ..<0.85: return .yellow
        default: return .red
        }
    }
}

private struct Sparkline: View {
    let series: [[Double]]
    let maximum: Double?

    var body: some View {
        GeometryReader { geo in
            let top = maximum ?? max(series.flatMap { $0 }.max() ?? 0, 1)
            ZStack {
                ForEach(Array(series.enumerated()), id: \.offset) { index, values in
                    if values.count > 1 {
                        let line = path(values, in: geo.size, top: top)
                        if index == 0 {
                            area(values, in: geo.size, top: top)
                                .fill(LinearGradient(colors: [Color.effectiveAccent.opacity(0.35), Color.effectiveAccent.opacity(0.02)],
                                                     startPoint: .top, endPoint: .bottom))
                            line.stroke(Color.effectiveAccent.opacity(0.9), lineWidth: 1.2)
                        } else {
                            line.stroke(Color.white.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Points right-aligned on a fixed one-minute width, so a short history grows from the right.
    private func points(_ values: [Double], in size: CGSize, top: Double) -> [CGPoint] {
        let step = size.width / CGFloat(PerformanceMonitor.historyLength - 1)
        let start = size.width - step * CGFloat(values.count - 1)
        return values.enumerated().map { i, v in
            CGPoint(x: start + step * CGFloat(i),
                    y: size.height - size.height * CGFloat(min(1, max(0, v / top))))
        }
    }

    private func path(_ values: [Double], in size: CGSize, top: Double) -> Path {
        Path { p in p.addLines(points(values, in: size, top: top)) }
    }

    private func area(_ values: [Double], in size: CGSize, top: Double) -> Path {
        let pts = points(values, in: size, top: top)
        return Path { p in
            guard let first = pts.first, let last = pts.last else { return }
            // addLines would start a new subpath at the first point and drop the bottom-left
            // corner, so the area closed diagonally. Connect each point to the same subpath.
            p.move(to: CGPoint(x: first.x, y: size.height))
            for point in pts { p.addLine(to: point) }
            p.addLine(to: CGPoint(x: last.x, y: size.height))
            p.closeSubpath()
        }
    }
}

// MARK: - Formatting

private enum Format {
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(Int((value * 100).rounded()))%"
    }

    static func number(_ value: Double, digits: Int = 1) -> String {
        value.formatted(.number.precision(.fractionLength(0...digits)))
    }

    static func bytes(_ value: Double?, style: ByteCountFormatter.CountStyle = .memory) -> String {
        guard let value, value.isFinite else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: style)
    }

    static func speed(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file) + "/s"
    }

    static func temperature(_ celsius: Double) -> String {
        Measurement(value: celsius, unit: UnitTemperature.celsius)
            .formatted(.measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
    }
}

// MARK: - Detail pages

/// One section's detail page, at the granularity of Stats' popups. Scrolls when it doesn't fit.
struct PerformanceDetailView: View {
    let section: PerformanceSection
    let snapshot: PerformanceSnapshot
    @ObservedObject var monitor: PerformanceMonitor

    private var detail: PerformanceDetail? { monitor.detail }
    private func history(_ key: String) -> [Double] { monitor.history[key] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    switch section {
                    case .cpu: cpu
                    case .gpu: gpu
                    case .memory: memory
                    case .network: network
                    case .disk: disk
                    case .sensors: sensors
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { monitor.section = nil }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 20)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(.gray)
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            if let subtitle { Text(subtitle).font(.system(size: 10)).foregroundStyle(.gray).lineLimit(1) }
            Spacer()
            if detail == nil { ProgressView().controlSize(.mini) }
        }
    }

    private var title: LocalizedStringKey {
        switch section {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "Memory"
        case .network: "Network"
        case .disk: "Disk"
        case .sensors: "Sensors"
        }
    }

    private var icon: String {
        switch section {
        case .cpu: "cpu"
        case .gpu: "display"
        case .memory: "memorychip"
        case .network: "network"
        case .disk: "internaldrive"
        case .sensors: "thermometer.medium"
        }
    }

    private var subtitle: String? {
        switch section {
        case .cpu: detail?.model
        case .gpu: snapshot.gpu?.name
        case .network: detail?.displayName.map { name in detail?.interface.map { "\(name) (\($0))" } ?? name }
        default: nil
        }
    }

    // MARK: CPU

    @ViewBuilder private var cpu: some View {
        let c = snapshot.cpu
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Usage history", series: [history("cpu"), history("cpuSystem")], maximum: 1,
                        legend: [("Usage", Color.effectiveAccent), ("System", .white.opacity(0.6))])
            InfoGrid(items: cpuItems)
        }
        if let perCore = c?.perCore, !perCore.isEmpty {
            SectionTitle("Cores")
            CoreBars(values: perCore, types: detail?.coreTypes ?? [])
        }
        processes(columns: ["CPU", "Memory"]) { [Format.number($0.cpu ?? 0) + "%", Format.bytes($0.memory)] }
    }

    private var cpuItems: [InfoGrid.Item] {
        let c = snapshot.cpu
        let items: [InfoGrid.Item] = [
            .init("System", Format.percent(c?.system)),
            .init("User", Format.percent(c?.user)),
            .init("Idle", Format.percent(c?.total.map { 1 - $0 })),
            .init("Performance cores", Format.percent(c?.performance)),
            .init("Efficiency cores", Format.percent(c?.efficiency)),
            .init("Temperature", snapshot.sensors?.soc.map(Format.temperature) ?? "—"),
            .init("Frequency", Format.frequency(detail?.frequency?.all)),
            .init("P / E frequency", "\(Format.frequency(detail?.frequency?.performance)) / \(Format.frequency(detail?.frequency?.efficiency))"),
            .init("Average load", detail?.loadAverage.map { $0.map { Format.number($0, digits: 2) }.joined(separator: " · ") } ?? "—"),
            .init("Uptime", Format.duration(detail?.uptime)),
        ] + limitItems
        return items
    }

    private var gpuItems: [InfoGrid.Item] {
        let g = snapshot.gpu
        let items: [InfoGrid.Item] = [
            .init("GPU utilization", Format.percent(g?.utilization)),
            .init("Renderer", Format.percent(g?.renderer)),
            .init("Tiler", Format.percent(g?.tiler)),
            .init("Cores", detail?.cores.map(String.init) ?? "—"),
            .init("Memory usage", Format.bytes(detail?.memoryUsed)),
            .init("Allocated memory", Format.bytes(detail?.memoryAllocated)),
            .init("ANE utilization", Format.percent(detail?.aneUtilization)),
            .init("ANE power", detail?.anePower.map { Format.number($0, digits: 2) + " W" } ?? "—"),
        ]
        return items
    }

    private var memoryItems: [InfoGrid.Item] {
        let m = snapshot.memory
        let free = (m?.total).flatMap { total in (m?.used).map { max(0, total - $0) } }
        let items: [InfoGrid.Item] = [
            .init("Used", "\(Format.bytes(m?.used)) / \(Format.bytes(m?.total))"),
            .init("App", Format.bytes(m?.app)),
            .init("Wired", Format.bytes(m?.wired)),
            .init("Compressed", Format.bytes(m?.compressed)),
            .init("Cached files", Format.bytes(m?.cached)),
            .init("Free", Format.bytes(free)),
            .init("Active memory", Format.bytes(detail?.active)),
            .init("Inactive", Format.bytes(detail?.inactive)),
            .init("Memory pressure", pressureText(m)),
            .init("Swap", "\(Format.bytes(m?.swapUsed)) / \(Format.bytes(m?.swapTotal))"),
            .init("Swap ins / outs", "\(Format.count(detail?.swapins)) / \(Format.count(detail?.swapouts))"),
        ]
        return items
    }

    private var networkItems: [InfoGrid.Item] {
        let n = snapshot.network
        let items: [InfoGrid.Item] = [
            .init("Downloading", Format.speed(n?.down)),
            .init("Uploading", Format.speed(n?.up)),
            .init("Total download", Format.bytes(n?.downTotal, style: .file)),
            .init("Total upload", Format.bytes(n?.upTotal, style: .file)),
            .init("Status", detail?.online == false ? String(localized: "Offline") : String(localized: "Online")),
            .init("Local IP", detail?.ipv4?.first ?? "—"),
            .init("IPv6", detail?.ipv6?.first ?? "—"),
            .init("Physical address", detail?.mac ?? "—"),
            .init("DNS Server", detail?.dns?.prefix(2).joined(separator: ", ") ?? "—"),
            .init("Link speed", detail?.linkSpeed.map { Format.number($0 / 1_000_000, digits: 0) + " Mbps" } ?? "—"),
        ] + wifiItems
        return items
    }

    private var diskItems: [InfoGrid.Item] {
        let d = snapshot.disk
        let items: [InfoGrid.Item] = [
            .init("Read", Format.speed(d?.read)),
            .init("Write", Format.speed(d?.write)),
            .init("Total read", Format.bytes(detail?.totalRead, style: .file)),
            .init("Total written", Format.bytes(detail?.totalWritten, style: .file)),
        ]
        return items
    }

    private var sensorItems: [InfoGrid.Item] {
        let s = snapshot.sensors
        let items: [InfoGrid.Item] = [
            .init("Hottest", s?.soc.map(Format.temperature) ?? "—"),
            .init("Average", s?.socAverage.map(Format.temperature) ?? "—"),
        ] + (detail?.power ?? []).map { .init(LocalizedStringKey($0.name), Format.number($0.value, digits: 1) + " W") }
          + fanItems
        return items
    }

    private var limitItems: [InfoGrid.Item] {
        guard let limits = detail?.limits else { return [] }
        var items: [InfoGrid.Item] = []
        if let v = limits.scheduler { items.append(.init("Scheduler limit", "\(v)%")) }
        if let v = limits.speed { items.append(.init("Speed limit", "\(v)%")) }
        if let v = limits.cpus { items.append(.init("Available CPUs", "\(v)")) }
        return items
    }

    // MARK: GPU

    @ViewBuilder private var gpu: some View {
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Usage history", series: [history("gpu"), history("ane")], maximum: 1,
                        legend: [("GPU", Color.effectiveAccent), ("Neural Engine", .white.opacity(0.6))])
            InfoGrid(items: gpuItems)
        }
        processes(columns: ["GPU"]) { [Format.percent($0.gpu)] }
    }

    // MARK: Memory

    @ViewBuilder private var memory: some View {
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Usage history", series: [history("memory"), history("pressure")], maximum: 1,
                        legend: [("Usage", Color.effectiveAccent), ("Memory pressure", .white.opacity(0.6))])
            InfoGrid(items: memoryItems)
        }
        processes(columns: ["Memory", "CPU"]) { [Format.bytes($0.memory), Format.number($0.cpu ?? 0) + "%"] }
    }

    private func pressureText(_ m: PerformanceSnapshot.Memory?) -> String {
        let level: String = switch m?.pressureLevel {
        case "critical": String(localized: "Critical")
        case "warning": String(localized: "Warning")
        default: String(localized: "Normal")
        }
        return "\(level) · \(Format.percent(m?.pressure))"
    }

    // MARK: Network

    @ViewBuilder private var network: some View {
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Usage history", series: [history("down"), history("up")], maximum: nil,
                        legend: [("Down", Color.effectiveAccent), ("Up", .white.opacity(0.6))])
            InfoGrid(items: networkItems)
        }
        processes(columns: ["Down", "Up"]) { [Format.speed($0.down), Format.speed($0.up)] }
    }

    private var wifiItems: [InfoGrid.Item] {
        guard let w = detail?.wifi else { return [] }
        var items: [InfoGrid.Item] = []
        if let ssid = w.ssid { items.append(.init("Network name", ssid)) }
        if let standard = w.standard, !standard.isEmpty { items.append(.init("Wi-Fi standard", standard)) }
        if let channel = w.channel {
            var text = "\(channel)"
            if let band = w.band, !band.isEmpty { text += " · \(band)" }
            if let width = w.width, width > 0 { text += " · \(width) MHz" }
            items.append(.init("Channel", text))
        }
        if let rate = w.transmitRate { items.append(.init("Transmit rate", Format.number(rate, digits: 0) + " Mbps")) }
        if let rssi = w.rssi, let noise = w.noise {
            items.append(.init("Signal / noise", "\(Format.number(rssi, digits: 0)) / \(Format.number(noise, digits: 0)) dBm"))
        }
        return items
    }

    // MARK: Disk

    @ViewBuilder private var disk: some View {
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Usage history", series: [history("read"), history("write")], maximum: nil,
                        legend: [("Read", Color.effectiveAccent), ("Write", .white.opacity(0.6))])
            InfoGrid(items: diskItems)
        }
        if let volumes = detail?.volumes, !volumes.isEmpty {
            SectionTitle("Disks")
            ForEach(volumes) { VolumeRow(volume: $0) }
        }
        processes(columns: ["Read", "Write"]) { [Format.speed($0.read), Format.speed($0.write)] }
    }

    // MARK: Sensors

    @ViewBuilder private var sensors: some View {
        HStack(alignment: .top, spacing: 10) {
            DetailChart(title: "Temperature", series: [history("temperature")], maximum: nil,
                        legend: [("Hottest", Color.effectiveAccent)])
            InfoGrid(items: sensorItems)
        }
        if let temps = detail?.temperatures, !temps.isEmpty {
            SectionTitle("Temperature")
            ReadingGrid(readings: temps) { Format.temperature($0) }
        }
        if let volts = detail?.voltages, !volts.isEmpty {
            SectionTitle("Voltage")
            ReadingGrid(readings: volts) { Format.number($0, digits: 2) + " V" }
        }
    }

    private var fanItems: [InfoGrid.Item] {
        (detail?.fans ?? []).enumerated().flatMap { i, fan -> [InfoGrid.Item] in
            let n = (detail?.fans?.count ?? 0) > 1 ? " \(i + 1)" : ""
            var items: [InfoGrid.Item] = [.init(LocalizedStringKey(String(localized: "Fan") + n),
                                                fan.rpm.map { Format.number($0, digits: 0) + " rpm" } ?? "—")]
            if let min = fan.min, let max = fan.max {
                items.append(.init("Min / Max", "\(Format.number(min, digits: 0)) / \(Format.number(max, digits: 0)) rpm"))
            }
            if let mode = fan.mode {
                items.append(.init("Mode", mode == "forced" ? String(localized: "Manual") : String(localized: "Automatic")))
            }
            return items
        }
    }

    // MARK: Processes

    @ViewBuilder
    private func processes(columns: [LocalizedStringKey],
                           values: @escaping (PerformanceDetail.Process) -> [String]) -> some View {
        if let detail {
            SectionTitle("Top processes")
            // Rates need two readings: nil until the second one, then [] when nothing was active.
            if let list = detail.processes, !list.isEmpty {
                ProcessTable(rows: list, columns: columns, values: values)
            } else {
                Text(detail.processes == nil ? "Measuring…" : "No activity")
                    .font(.system(size: 10)).foregroundStyle(.gray)
            }
        }
    }
}

// MARK: - Detail components

private struct SectionTitle: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(.gray)
    }
}

/// A sparkline with a title and legend, sized for the detail pages.
private struct DetailChart: View {
    let title: LocalizedStringKey
    let series: [[Double]]
    let maximum: Double?
    let legend: [(LocalizedStringKey, Color)]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 9, weight: .semibold)).foregroundStyle(.gray)
                Spacer(minLength: 4)
                ForEach(Array(legend.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 3) {
                        Circle().fill(item.1).frame(width: 5, height: 5)
                        Text(item.0).font(.system(size: 8)).foregroundStyle(.gray)
                    }
                }
            }
            Sparkline(series: series, maximum: maximum)
                .frame(height: 64)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(width: 210)
    }
}

/// Label / value pairs in two columns.
private struct InfoGrid: View {
    struct Item: Identifiable {
        let label: LocalizedStringKey
        let value: String
        let id = UUID()
        init(_ label: LocalizedStringKey, _ value: String) { self.label = label; self.value = value }
    }
    let items: [Item]

    var body: some View {
        let rows = stride(from: 0, to: items.count, by: 2).map { Array(items[$0..<min($0 + 2, items.count)]) }
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 3) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(row) { item in
                        Text(item.label).font(.system(size: 9)).foregroundStyle(.gray).lineLimit(1)
                        Text(item.value).font(.system(size: 10, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One bar per logical core; performance cores in the accent colour, efficiency cores lighter.
private struct CoreBars: View {
    let values: [Double]
    let types: [String]

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(values.enumerated()), id: \.offset) { i, value in
                let isP = i < types.count && types[i] == "P"
                VStack(spacing: 2) {
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.08))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(isP ? Color.effectiveAccent : Color.effectiveAccent.opacity(0.5))
                            .frame(height: max(1, 26 * value))
                    }
                    .frame(height: 26)
                    Text(i < types.count && !types[i].isEmpty ? types[i] : "\(i)")
                        .font(.system(size: 7)).foregroundStyle(.gray)
                }
                .frame(maxWidth: 22)
                .help("\(i): \(Format.percent(value))")
            }
            Spacer(minLength: 0)
        }
    }
}

/// Top processes: app icon (when it is an app), name and the section's columns.
private struct ProcessTable: View {
    let rows: [PerformanceDetail.Process]
    let columns: [LocalizedStringKey]
    let values: (PerformanceDetail.Process) -> [String]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
            GridRow {
                Text("Process").gridColumnAlignment(.leading)
                ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                    Text(column).gridColumnAlignment(.trailing)
                }
            }
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.gray)
            ForEach(rows) { row in
                GridRow {
                    HStack(spacing: 4) {
                        if let icon = NSRunningApplication(processIdentifier: pid_t(row.pid))?.icon {
                            Image(nsImage: icon).resizable().frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "gearshape").font(.system(size: 8)).foregroundStyle(.gray).frame(width: 12, height: 12)
                        }
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(Array(values(row).enumerated()), id: \.offset) { _, value in
                        Text(value).monospacedDigit()
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.white)
            }
        }
    }
}

private struct VolumeRow: View {
    let volume: PerformanceDetail.Volume

    var body: some View {
        let used = max(0, volume.total - volume.free)
        let ratio = volume.total > 0 ? used / volume.total : 0
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: volume.isInternal == true ? "internaldrive" : "externaldrive")
                    .font(.system(size: 9)).foregroundStyle(.gray)
                Text(volume.name).font(.system(size: 10, weight: .medium)).foregroundStyle(.white)
                if let format = volume.format, !format.isEmpty {
                    Text(format).font(.system(size: 8)).foregroundStyle(.gray)
                }
                Spacer()
                Text(String(localized: "\(Format.bytes(used, style: .file)) used · \(Format.bytes(volume.free, style: .file)) free · \(Format.bytes(volume.total, style: .file))"))
                    .font(.system(size: 9)).monospacedDigit().foregroundStyle(.gray)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule().fill(ratio > 0.9 ? Color.red : Color.effectiveAccent).frame(width: geo.size.width * ratio)
                }
            }
            .frame(height: 4)
        }
    }
}

/// Sensor readings in three columns.
private struct ReadingGrid: View {
    let readings: [PerformanceDetail.Reading]
    let format: (Double) -> String

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3)
        LazyVGrid(columns: columns, alignment: .leading, spacing: 3) {
            ForEach(readings) { reading in
                HStack(spacing: 4) {
                    Text(reading.name).font(.system(size: 9)).foregroundStyle(.gray).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    Text(format(reading.value)).font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.white)
                }
                .help(reading.key)
            }
        }
    }
}

private extension Format {
    static func frequency(_ mhz: Double?) -> String {
        guard let mhz, mhz > 0 else { return "—" }
        return mhz >= 1000 ? number(mhz / 1000, digits: 2) + " GHz" : number(mhz, digits: 0) + " MHz"
    }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "—" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour, .minute] : [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? "—"
    }

    static func count(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.notation(.compactName))
    }
}
