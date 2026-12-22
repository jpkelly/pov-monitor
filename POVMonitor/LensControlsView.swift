import SwiftUI

struct LensControlsView: View {
    let host: String
    let monitoring: Bool
    @StateObject private var lens = LensMonitor()
    @Environment(\.isEnabled) private var visible

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let config = lens.zoom {
                modeSelector("Zoom", selection: Binding(get: { config.mode }, set: lens.chooseZoom)) {
                    ForEach(ZoomMode.allCases) { Text($0.rawValue).tag($0) }
                }
                if config.mode == .digital {
                    if config.maximum > config.minimum {
                        PositionSlider(title: "Digital crop", low: LensScale.cropLabel(config.minimum),
                                       high: LensScale.cropLabel(config.maximum), actual: config.crop,
                                       bounds: config.minimum...config.maximum, step: 1,
                                       label: LensScale.cropLabel) { lens.move(.crop, to: $0) }
                    } else {
                        Text("Digital zoom limit is 1×.").font(.subheadline)
                    }
                } else if let actual = lens.zoomPosition {
                    let hybrid = config.mode == .hybrid
                    let end = hybrid ? LensScale.hybridEnd : LensScale.opticalEnd
                    PositionSlider(title: hybrid ? "Hybrid zoom" : "Optical zoom", low: "Wide",
                                   high: "Tele", actual: actual, bounds: 0...max(end, actual),
                                   marker: hybrid ? Double(LensScale.opticalEnd) / Double(max(end, actual)) : nil,
                                   label: { value in
                                       if hybrid && config.activeCrop > 100 {
                                           return "Digital · " + LensScale.cropLabel(config.activeCrop)
                                       }
                                       return "Optical · " + Self.percent(value, total: LensScale.opticalEnd)
                                   }) { value in
                        let target = !hybrid && value == end ? LensScale.opticalEnd + 64 : value
                        lens.move(.zoom, to: target)
                    }
                } else {
                    Text("Reading lens position…").font(.caption).foregroundStyle(.secondary)
                }
            } else if lens.issue == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let mode = lens.focusMode {
                modeSelector("Focus", selection: Binding(get: { mode }, set: lens.chooseFocus)) {
                    Text("Auto").tag(0)
                    Text("Manual").tag(1)
                    Text("One-push").tag(2)
                }
                .padding(.top, 8)
                if let focus = lens.focusPosition, let zoom = lens.zoomPosition {
                    let bounds = LensScale.focusRange(zoom: zoom, actual: focus)
                    PositionSlider(title: "Focus", low: "Near", high: "Far", actual: focus,
                                   bounds: bounds, reversed: true,
                                   label: { Self.percent(bounds.upperBound - $0, total: bounds.upperBound - bounds.lowerBound) }
                    ) { value in
                        if value == bounds.lowerBound { lens.move(.focus, to: 0) }
                        else if value == bounds.upperBound { lens.move(.focus, to: 16384) }
                        else { lens.move(.focus, to: value) }
                    }
                    .disabled(mode != 1 || lens.switching)
                }
                if mode == 2 { Button("Refocus", action: lens.refocus).buttonStyle(.bordered) }
            }
            if !lens.presets.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Presets").font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        ForEach(lens.presets.prefix(6)) { preset in
                            Button { lens.recall(preset) } label: {
                                Text("P\(preset.id)").frame(maxWidth: .infinity, minHeight: 30)
                                    .opacity(preset.saved ? 1 : 0.45)
                            }
                            .buttonStyle(.bordered)
                            .contextMenu {
                                Button { lens.save(preset) } label: {
                                    Label("Save Current Position to P\(preset.id)", systemImage: "square.and.arrow.down")
                                }
                            }
                            .accessibilityLabel(preset.saved ? "Recall preset \(preset.id)" : "Preset \(preset.id), empty")
                        }
                    }
                    if let saved = lens.savedPreset {
                        Text("Saved to P\(saved).").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)
            }
            if let issue = lens.issue { Text(issue).font(.caption).foregroundStyle(.orange) }
        }
        .disabled(lens.switching)
        .task(id: monitoring) { await lens.monitor(host, active: monitoring) }
        .onAppear { lens.showControls(visible) }
        .onChange(of: visible) { lens.showControls($0) }
        .onDisappear { lens.showControls(false) }
    }

    private func modeSelector<Selection: Hashable, Choices: View>(
        _ title: String, selection: Binding<Selection>, @ViewBuilder choices: () -> Choices
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold)).accessibilityHidden(true)
            Picker(title, selection: selection, content: choices)
                .pickerStyle(.segmented)
                .accessibilityLabel("\(title) mode")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func percent(_ value: Int, total: Int) -> String {
        "\(min(100, max(0, Int((100 * Double(value) / Double(max(1, total))).rounded()))))%"
    }
}

private struct PositionSlider: View {
    let title: String
    let low: String
    let high: String
    let actual: Int
    let bounds: ClosedRange<Int>
    var reversed = false
    var step = 1
    var marker: Double? = nil
    let label: (Int) -> String
    let move: (Int) -> Void
    @State private var editing = false
    @State private var dragFraction: Double?

    private var span: Int { bounds.upperBound - bounds.lowerBound }
    private var fraction: Double {
        let physical = Double(actual - bounds.lowerBound) / Double(max(1, span))
        return editing ? (dragFraction ?? (reversed ? 1 - physical : physical)) : (reversed ? 1 - physical : physical)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(label(actual)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(low)
                Slider(value: Binding(get: { min(1, max(0, fraction)) }, set: { proposed in
                    dragFraction = proposed
                    let t = reversed ? 1 - proposed : proposed
                    let value = bounds.lowerBound + Int((t * Double(span) / Double(step)).rounded()) * step
                    move(min(bounds.upperBound, max(bounds.lowerBound, value)))
                }), in: 0...1, onEditingChanged: { active in
                    editing = active
                    if !active { dragFraction = nil }
                })
                .overlay(alignment: .bottomLeading) {
                    if let marker {
                        GeometryReader { geo in
                            Capsule().fill(.secondary).frame(width: 2, height: 5)
                                .position(x: 14 + (geo.size.width - 28) * marker, y: geo.size.height - 1)
                        }.allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(title)
                .accessibilityValue(label(actual))
                Text(high)
            }
            .font(.caption)
            .frame(minHeight: 36)
        }
        .padding(.vertical, 2)
    }
}
