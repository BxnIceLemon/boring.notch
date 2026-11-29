//
//  PerformanceView.swift
//  boringNotch
//
//  The Performance page of the open notch: CPU, GPU, memory, network, disk and temperature
//  cards, each with its current value, a one-minute sparkline and a detail line. Hovering a
//  card shows the full breakdown (top processes on the CPU card). Backed by PerformanceMonitor.
//

import SwiftUI

struct PerformanceView: View {
    @ObservedObject private var monitor = PerformanceMonitor.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        Group {
            if let snapshot = monitor.snapshot {
                LazyVGrid(columns: columns, spacing: 6) {
                    cpuCard(snapshot)
                    gpuCard(snapshot)
                    memoryCard(snapshot)
                    networkCard(snapshot)
                    diskCard(snapshot)
                    sensorsCard(snapshot)
                }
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
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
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
            p.move(to: CGPoint(x: first.x, y: size.height))
            p.addLines(pts)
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
