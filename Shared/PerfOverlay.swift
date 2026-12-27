// Performance overlay & Developer Mode HUD (opt-in). Compiled into BOTH
// targets: the iOS receiver shows it over the stream, and the Mac app's
// receiver-mode video window reuses it unchanged. Pure SwiftUI — keep it
// UIKit/AppKit-free. The numbers come from PerfStats (StreamReceiver).

import SwiftUI

// MARK: - Compact Floating FPS Pill (Developer Mode)

struct CompactFPSPill: View {
    let stats: PerfStats

    private var targetFps: Int {
        max(1, stats.negotiatedFps > 0 ? stats.negotiatedFps : stats.panelMaxHz)
    }

    private var fpsColor: Color {
        if stats.fps == 0 { return Color.white.opacity(0.65) }
        let ratio = Double(stats.fps) / Double(targetFps)
        if ratio >= 0.85 { return Color(red: 0.25, green: 0.92, blue: 0.55) }
        if ratio >= 0.50 { return Color.yellow }
        return Color.orange
    }

    private var transportColor: Color {
        switch stats.transport {
        case "USB", "Cable": return Color(red: 0.25, green: 0.92, blue: 0.55)
        case "WiFi": return Color(red: 0.35, green: 0.72, blue: 1.0)
        default: return Color.gray
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(transportColor)
                .frame(width: 7, height: 7)

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(stats.fps == 0 ? "IDLE" : "\(stats.fps)")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(fpsColor)
                if stats.fps > 0 {
                    Text("FPS")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }

            if stats.displayLinkHz > 0 {
                pillDivider
                Text("\(stats.displayLinkHz)Hz")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.55, green: 0.82, blue: 1.0))
            }

            if stats.e2eP50 > 0 {
                pillDivider
                Text(String(format: "%.0fms", stats.e2eP50))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(stats.e2eP50 <= 20 ? Color.white : stats.e2eP50 <= 35 ? Color.yellow : Color.orange)
            }

            if !stats.codec.isEmpty {
                pillDivider
                Text(stats.codec)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
            }

            Text(stats.transport)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(transportColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.74))
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
    }

    private var pillDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.2))
            .frame(width: 1, height: 11)
    }
}

// MARK: - Detailed Developer HUD

struct PerfOverlay: View {
    let stats: PerfStats
    let videoSize: CGSize

    private var targetFps: Int {
        max(1, stats.negotiatedFps > 0 ? stats.negotiatedFps : stats.panelMaxHz)
    }

    private var targetIntervalMs: Double {
        1000.0 / Double(targetFps)
    }

    private var fpsColor: Color {
        if stats.fps == 0 { return Color.white.opacity(0.65) }
        let ratio = Double(stats.fps) / Double(targetFps)
        if ratio >= 0.85 { return Color(red: 0.25, green: 0.92, blue: 0.55) }
        if ratio >= 0.50 { return Color.yellow }
        return Color.orange
    }

    private var displayWidth: Int {
        stats.streamWidth > 0 ? stats.streamWidth : Int(videoSize.width)
    }

    private var displayHeight: Int {
        stats.streamHeight > 0 ? stats.streamHeight : Int(videoSize.height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header badges: transport, codec, renderer, resolution, and refresh hierarchy
            MetricsRow {
                badge(stats.transport,
                      tint: (stats.transport == "USB" || stats.transport == "Cable")
                          ? Color(red: 0.16, green: 0.75, blue: 0.45)
                          : stats.transport == "WiFi"
                              ? Color(red: 0.20, green: 0.55, blue: 0.95)
                              : Color.gray)
                if !stats.codec.isEmpty {
                    badge(stats.codec, tint: Color.indigo)
                }
                badge(stats.usingMetal ? "METAL" : "AVSBDL", tint: Color.white.opacity(0.28))
                if displayWidth > 0 && displayHeight > 0 {
                    badge("\(displayWidth)×\(displayHeight)", tint: Color.white.opacity(0.22))
                }
                badge("PANEL \(stats.panelMaxHz)Hz · TARGET \(targetFps)fps", tint: Color.cyan.opacity(0.55))
                if stats.displayLinkHz > 0 {
                    badge("LINK \(stats.displayLinkHz)Hz", tint: Color.green.opacity(0.65))
                }
            }

            // Primary metrics grid
            MetricsRow {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text("\(stats.fps)")
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                            .foregroundStyle(fpsColor)
                        Text("/\(targetFps)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Text("RX FPS")
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }

                if stats.usingMetal {
                    metric("SHOW FPS", "\(stats.presentFps)",
                           accent: stats.presentFps >= Int(Double(targetFps) * 0.85) ? Color.green : Color.yellow)
                }

                if stats.capFps > 0 {
                    metric("MAC CAP", "\(stats.capFps)")
                }

                if stats.e2eP50 > 0 {
                    metric("E2E p50", String(format: "%.0f ms", stats.e2eP50),
                           accent: stats.e2eP50 <= 20 ? Color(red: 0.25, green: 0.92, blue: 0.55)
                                   : stats.e2eP50 <= 35 ? Color.yellow : Color.orange)
                    metric("E2E p95", String(format: "%.0f ms", stats.e2eP95))
                    metric("ENCODE", String(format: "%.0f ms", stats.encodeP50))
                }
                if stats.decodeP50 > 0 {
                    metric("DECODE", String(format: "%.1f ms", stats.decodeP50))
                }
                if stats.photonP50 > 0 {
                    metric("PHOTON", String(format: "%.0f ms", stats.photonP50))
                }
                metric("RTT", String(format: "%.1f ms", stats.rttMs))
                metric("BITRATE", String(format: "%.1f Mbps", stats.mbps))
                metric("HITCHES", "\(stats.hitches)",
                       accent: stats.hitches == 0 ? .white : Color.yellow)
                metric("STALLS", "\(stats.stalls)",
                       accent: stats.stalls == 0 ? .white : Color.orange)
                metric("DROPS E/N", "\(stats.macEncDrops)/\(stats.macNetDrops)",
                       accent: (stats.macEncDrops + stats.macNetDrops) == 0 ? .white : Color.yellow)
                if stats.macPending > 0 {
                    metric("QUEUE", "\(stats.macPending)")
                }
                if stats.decodeFlushes > 0 {
                    metric("FLUSHES", "\(stats.decodeFlushes)", accent: .orange)
                }
                if stats.inputP50 > 0 || stats.inputPerSec > 0 {
                    let inpText = stats.inputP50 > 0
                        ? String(format: "%d/s · %.0fms", stats.inputPerSec, stats.inputP50)
                        : "\(stats.inputPerSec)/s"
                    metric("INPUT", inpText)
                }
                metric("CURSOR", stats.cursorLost > 0
                       ? "\(stats.cursorPerSec)/s (-\(stats.cursorLost))"
                       : "\(stats.cursorPerSec)/s")
            }

            // Audio & Keyboard status strip
            if stats.audioSpeakerActive || stats.audioMicActive || stats.audioRoute != "—" || stats.keyboardFocused {
                MetricsRow {
                    statusChip(
                        "SPK",
                        value: stats.audioSpeakerActive
                            ? (stats.audioSpeakerDropped > 0
                               ? "\(stats.audioSpeakerMs)ms (-\(stats.audioSpeakerDropped))"
                               : "\(stats.audioSpeakerMs)ms")
                            : "OFF",
                        active: stats.audioSpeakerActive
                    )
                    statusChip("MIC", value: stats.audioMicActive ? "ON" : "OFF", active: stats.audioMicActive)
                    statusChip("AEC", value: stats.audioAecActive ? "HW" : "OFF", active: stats.audioAecActive)
                    if stats.audioRoute != "—" && !stats.audioRoute.isEmpty {
                        statusChip("ROUTE", value: stats.audioRoute, active: true)
                    }
                    statusChip("KB", value: stats.keyboardFocused ? "FOCUS" : "IDLE", active: stats.keyboardFocused)
                }
            }

            // Dual graphs: side by side in landscape, stacked in portrait
            if #available(iOS 16, macOS 13, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { graphs }
                    VStack(spacing: 8) { graphs }
                }
            } else {
                VStack(spacing: 8) { graphs }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.74))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.75)
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private var graphs: some View {
        let intervalCeiling = targetFps >= 90 ? 32.0 : 50.0
        let intervalGood = targetIntervalMs * 1.35
        let intervalWarn = targetIntervalMs * 2.4
        graph("E2E latency ms (cap→display)",
              BarGraph(samples: stats.e2eSamples, ceiling: 60,
                       good: 20, warn: 35, reference: 16.7))
        graph(String(format: "frame interval ms (line = %.1fms / %dfps)", targetIntervalMs, targetFps),
              BarGraph(samples: stats.samples, ceiling: intervalCeiling,
                       good: intervalGood, warn: intervalWarn, reference: targetIntervalMs))
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.42), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .foregroundStyle(.white)
    }

    private func statusChip(_ label: String, value: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(active ? Color(red: 0.42, green: 0.94, blue: 0.65) : .white.opacity(0.5))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func metric(_ label: String, _ value: String, accent: Color = .white) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
            Text(label)
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.52))
        }
    }

    private func graph(_ label: String, _ content: BarGraph) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            content
                .frame(width: 230, height: 38)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            Text(label)
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(.white.opacity(0.52))
        }
    }
}

/// Left-aligned wrapping row: children flow onto as many rows as the
/// proposed width requires. Keeps the perf overlay inside the screen in
/// portrait instead of clipping off both edges. `Layout` needs iOS 16 /
/// macOS 13; below that an adaptive grid wraps the same way, with fixed
/// column pitch instead of per-item widths, which is fine for a HUD.
struct MetricsRow<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(iOS 16, macOS 13, *) {
            FlowLayout(hSpacing: 12, vSpacing: 7) { content() }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 12, alignment: .leading)],
                      alignment: .leading, spacing: 7) { content() }
        }
    }
}

@available(iOS 16, macOS 13, *)
struct FlowLayout: Layout {
    var hSpacing: CGFloat = 12
    var vSpacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews,
                      cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0
        var rowHeight: CGFloat = 0, width: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
            width = max(width, x - hSpacing)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Bar graph over a rolling sample window with green/yellow/red thresholds
/// and an optional reference line (e.g. 8.3 ms = 120 fps, 16.7 ms = 60 fps).
struct BarGraph: View {
    let samples: [Double]
    let ceiling: Double
    let good: Double
    let warn: Double
    let reference: Double?

    var body: some View {
        Canvas { context, size in
            guard !samples.isEmpty else { return }
            let barWidth = size.width / CGFloat(max(samples.count, 1))
            for (i, ms) in samples.enumerated() {
                let h = min(ms / ceiling, 1.0) * size.height
                let rect = CGRect(x: CGFloat(i) * barWidth,
                                  y: size.height - h,
                                  width: max(barWidth - 0.5, 0.5),
                                  height: h)
                let color: Color = ms <= good
                    ? Color(red: 0.25, green: 0.92, blue: 0.55)
                    : ms <= warn ? .yellow : .red
                context.fill(Path(rect), with: .color(color.opacity(0.88)))
            }
            if let reference {
                let y = size.height - min(reference / ceiling, 1.0) * size.height
                context.stroke(Path { p in
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: size.width, y: y))
                }, with: .color(.white.opacity(0.4)), lineWidth: 0.75)
            }
        }
    }
}
