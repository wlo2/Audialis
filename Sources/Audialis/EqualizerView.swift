import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The equalizer of one output device: the curve on top, every band in numbers below it.
struct EqualizerView: View {
    let model: AppModel
    let device: LadderDevice
    /// Otherwise a number still being typed would end up in the preset that comes next.
    let finishTyping: () -> Void

    @Environment(\.undoManager) private var undoManager
    @State private var selected: Int?
    /// Kept while a point is dragged, so the scale doesn't change under the mouse.
    @State private var draggedRange: Double?
    @State private var importProblem: String?
    @State private var isDropping = false

    private var equalizer: Equalizer { model.equalizer(for: device) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            notice
            graph
            BandTable(equalizer: equalizer, selected: $selected) { index, change in
                edit { $0.updateBand(index, change) }
            }
            preamp
        }
        .padding(18)
        .frame(minWidth: 780, minHeight: 560)
        .background { FileDrop(isTargeted: $isDropping, onDrop: importDropped) }
        .overlay {
            if isDropping {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
            }
        }
        .alert("The preset could not be imported", isPresented: Binding(
            get: { importProblem != nil }, set: { if !$0 { importProblem = nil } }
        )) {} message: { Text(importProblem ?? "") }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: device.kind.symbol).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).font(.headline)
                PresetName(name: equalizer.name ?? "", rename: rename)
            }
            .lineLimit(1)
            Spacer()
            Button("Import…", action: importPreset)
                .help("Peace (.peace), Equalizer APO or AutoEq (.txt), or Audialis (.yaml). You can also drop the file on this window.")
            Button("Export…", action: exportPreset)
            Button("Reset") {
                finishTyping()
                edit { $0 = Equalizer() }
                selected = nil
            }
            Toggle("Equalizer", isOn: Binding(get: { equalizer.isOn }, set: { isOn in edit { $0.isOn = isOn } }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help(equalizer.isOn ? "Turn off to compare" : "Turn on")
                .padding(.leading, 6)
        }
    }

    @ViewBuilder
    private var notice: some View {
        if model.snapshot.driver != .ready {
            Label("The equalizer needs the Audialis audio driver. You can install it from the menu bar panel.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        } else if !model.snapshot.settings.perAppVolume {
            HStack {
                Label("The equalizer works only while per-app volume is on.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Button("Turn On") { model.setPerAppVolume(true) }
            }
        }
    }

    private var graph: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let plot = EqualizerPlot(size: geometry.size, range: draggedRange ?? EqualizerPlot.range(for: equalizer))
                EqualizerCurve(equalizer: equalizer, selected: selected, plot: plot)
                    .overlay {
                        GraphInput(equalizer: equalizer, plot: plot, selected: $selected, onBegin: {
                            draggedRange = plot.range
                            remember()
                        }, onMove: { index, frequency, gain in
                            edit(undoable: false) { $0.updateBand(index) { $0.frequency = frequency; $0.gain = gain } }
                        }, onEnd: {
                            draggedRange = nil
                        }, onAdd: { index, frequency, gain in
                            edit { $0.updateBand(index) { $0 = .init(frequency: frequency, gain: gain) } }
                        }, onFlatten: { index in
                            edit { $0.updateBand(index) { $0.gain = 0 } }
                        }, onWidth: { index, factor in
                            edit(undoable: false) { $0.updateBand(index) { $0.q = min($0.q * factor, 20) } }
                        })
                    }
            }
            .frame(minHeight: 240)
            .accessibilityElement()
            .accessibilityLabel("Resulting curve")
            Text("Drag a point to shape the curve. Double-click to add a point, or on a point to flatten it. Scroll to change its width.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var preamp: some View {
        HStack(spacing: 10) {
            Text("Preamp")
            Slider(value: Binding(
                get: { equalizer.effectivePreamp.clamped(to: -24...0) },
                set: { value in edit(undoable: false) { $0.preamp = (value * 10).rounded() / 10 } }
            ), in: -24...0) { if $0 { remember() } }
                .frame(width: 220)
                .disabled(equalizer.preamp == nil)
                .accessibilityLabel("Preamp")
            Text(EqualizerPlot.decibels(equalizer.effectivePreamp))
                .monospacedDigit()
                .frame(width: 62, alignment: .trailing)
            Toggle("Automatic", isOn: Binding(
                get: { equalizer.preamp == nil },
                set: { automatic in edit { $0.preamp = automatic ? nil : $0.automaticPreamp } }
            ))
            .help("Lowers the sound just enough that boosted bands can't clip")
            Spacer()
            if equalizer.isOn, equalizer.overshoot > 0.05 {
                Label("Loud sounds can clip, by up to \(equalizer.overshoot.formatted(.number.precision(.fractionLength(1)))) dB",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .lineLimit(1)
    }

    // MARK: Changes

    private func edit(undoable: Bool = true, _ change: @escaping (inout Equalizer) -> Void) {
        if undoable { remember() }
        model.changeEqualizer(for: device, change)
    }

    private func remember() {
        Self.registerUndo(undoManager, model, device)
    }

    private static func registerUndo(_ undoManager: UndoManager?, _ model: AppModel, _ device: LadderDevice) {
        let before = model.equalizer(for: device)
        undoManager?.registerUndo(withTarget: model) { [weak undoManager] model in
            registerUndo(undoManager, model, device)
            model.changeEqualizer(for: device) { $0 = before }
        }
    }

    private func rename(_ text: String) {
        var renamed = equalizer
        renamed.rename(text)
        if renamed != equalizer { edit { $0.rename(text) } }
    }

    // MARK: Files

    private func importPreset() {
        finishTyping()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = EqualizerFile.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a preset from Peace, Equalizer APO, AutoEq or Audialis."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    private func importDropped(_ urls: [URL]) {
        NSApp.activate(ignoringOtherApps: true)     // so that ⌘Z works right away
        finishTyping()
        if urls.count == 1 {
            load(urls[0])
        } else {
            importProblem = "Drop one preset at a time."
        }
    }

    private func load(_ url: URL) {
        do {
            let preset = try EqualizerFile.read(url)
            edit { $0 = preset }
            selected = nil
        } catch {
            importProblem = error.localizedDescription
        }
    }

    private func exportPreset() {
        finishTyping()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.yaml]
        panel.nameFieldStringValue = (equalizer.name ?? device.name).replacingOccurrences(of: "/", with: "-") + ".yaml"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try EqualizerFile.yaml(equalizer).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// Takes files dropped anywhere on the window; macOS looks for it behind the controls too.
private struct FileDrop: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let onDrop: ([URL]) -> Void

    func makeNSView(context: Context) -> DropView { DropView(self) }
    func updateNSView(_ view: DropView, context: Context) { view.drop = self }

    final class DropView: NSView {
        var drop: FileDrop

        init(_ drop: FileDrop) {
            self.drop = drop
            super.init(frame: .zero)
            registerForDraggedTypes([.fileURL])
        }

        required init?(coder: NSCoder) { nil }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            drop.isTargeted = true
            return .copy
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { drop.isTargeted = false }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            drop.isTargeted = false
            let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            guard let files = files as? [URL], !files.isEmpty else { return false }
            drop.onDrop(files)
            return true
        }
    }
}

/// Where frequencies and levels are on the graph.
struct EqualizerPlot: Equatable {
    static let frequencies = 20.0...20000.0

    /// Keeps points at the very ends inside the graph.
    static let inset = 12.0

    let size: CGSize
    /// The graph shows this many dB up and down.
    let range: Double

    static func range(for equalizer: Equalizer) -> Double {
        let points = (0...60).map { frequencies.lowerBound * pow(1000, Double($0) / 60) } + equalizer.bands.map(\.frequency)
        let highest = (points.map { abs(equalizer.level(at: $0)) } + equalizer.activeBands.map { abs($0.gain) }).max() ?? 0
        return [12, 18, 24].first { highest <= $0 } ?? 30
    }

    func x(_ frequency: Double) -> Double {
        let limits = Self.frequencies
        return Self.inset + log(frequency / limits.lowerBound) / log(limits.upperBound / limits.lowerBound) * width
    }

    private var width: Double { max(size.width - 2 * Self.inset, 1) }
    private var height: Double { max(size.height - 2 * Self.inset, 1) }

    func y(_ level: Double) -> Double {
        Self.inset + (1 - level / range) / 2 * height
    }

    func exactFrequency(atX x: Double) -> Double {
        let limits = Self.frequencies
        return limits.lowerBound * pow(limits.upperBound / limits.lowerBound, (x - Self.inset) / width)
    }

    /// With three digits, which is finer than anyone can hear.
    func frequency(atX x: Double) -> Double {
        let frequency = exactFrequency(atX: x).clamped(to: Self.frequencies)
        let step = pow(10, log10(frequency).rounded(.down) - 2)
        return (frequency / step).rounded() * step
    }

    func level(atY y: Double) -> Double {
        ((1 - (y - Self.inset) / height * 2) * range * 10).rounded().clamped(to: -range * 10...range * 10) / 10
    }

    func point(of band: Equalizer.Band) -> CGPoint {
        CGPoint(x: x(band.frequency.clamped(to: Self.frequencies)), y: y(band.gain.clamped(to: -range...range)))
    }

    /// The band whose point is under the mouse. Where several overlap, the selected one wins.
    func band(at location: CGPoint, in equalizer: Equalizer, preferring selected: Int?) -> Int? {
        func distance(_ index: Int) -> Double {
            let point = point(of: equalizer.bands[index])
            return hypot(point.x - location.x, point.y - location.y)
        }
        let near = equalizer.bands.indices.filter { equalizer.bands[$0].isOn && distance($0) <= 13 }
        if let selected, near.contains(selected) { return selected }
        return near.min { distance($0) < distance($1) }
    }

    static func color(_ index: Int) -> Color {
        Color(hue: [0.58, 0.37, 0.08, 0.80, 0.98, 0.51, 0.13, 0.70, 0.90, 0.44][index % 10], saturation: 0.75, brightness: 0.82)
    }

    static func decibels(_ level: Double) -> String {
        let sign = level > 0 ? "+" : level < 0 ? "−" : ""
        return sign + abs(level).formatted(.number.precision(.fractionLength(1))) + " dB"
    }
}

private struct EqualizerCurve: View {
    let equalizer: Equalizer
    let selected: Int?
    let plot: EqualizerPlot

    var body: some View {
        Canvas { context, _ in
            drawGrid(context)
            for index in equalizer.bands.indices where equalizer.bands[index].isOn && equalizer.bands[index].gain != 0 {
                var area = curve(equalizer.bands[index].level)
                area.addLine(to: CGPoint(x: plot.size.width, y: plot.y(0)))
                area.addLine(to: CGPoint(x: 0, y: plot.y(0)))
                area.closeSubpath()
                let color = EqualizerPlot.color(index)
                context.fill(area, with: .color(color.opacity(index == selected ? 0.4 : 0.2)))
            }
            context.stroke(curve(equalizer.level), with: .color(equalizer.isOn ? .primary : .secondary),
                           style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
            for index in equalizer.bands.indices.sorted(by: { a, _ in a != selected }) where equalizer.bands[index].isOn {
                drawPoint(index, context)
            }
        }
        .opacity(equalizer.isOn ? 1 : 0.45)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    private func curve(_ level: (Double) -> Double) -> Path {
        Path { path in
            for x in stride(from: 0, through: plot.size.width + 1.5, by: 1.5) {
                let point = CGPoint(x: x, y: plot.y(level(plot.exactFrequency(atX: x))))
                if x == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }

    private func drawGrid(_ context: GraphicsContext) {
        func line(_ from: CGPoint, _ to: CGPoint, _ opacity: Double) {
            var path = Path()
            path.move(to: from)
            path.addLine(to: to)
            context.stroke(path, with: .color(.primary.opacity(opacity)))
        }
        for decade in [10.0, 100, 1000, 10000] {
            for step in 1...9 {
                let frequency = decade * Double(step)
                guard frequency >= 20, frequency <= 20000 else { continue }
                let x = plot.x(frequency), labelled = [1, 2, 5].contains(step)
                line(CGPoint(x: x, y: 0), CGPoint(x: x, y: plot.size.height), labelled ? 0.1 : 0.04)
                guard labelled else { continue }
                let text = frequency < 1000 ? "\(Int(frequency))" : "\(Int(frequency / 1000))k"
                context.draw(Text(text).font(.caption2).foregroundStyle(.secondary),
                             at: CGPoint(x: x, y: plot.size.height - 2), anchor: .bottom)
            }
        }
        let step = plot.range <= 12 ? 3.0 : plot.range <= 24 ? 6 : 10
        for level in stride(from: -plot.range, through: plot.range, by: step) {
            line(CGPoint(x: 0, y: plot.y(level)), CGPoint(x: plot.size.width, y: plot.y(level)), level == 0 ? 0.3 : 0.07)
            context.draw(Text(level > 0 ? "+\(Int(level))" : "\(Int(level))").font(.caption2).foregroundStyle(.secondary),
                         at: CGPoint(x: 5, y: plot.y(level) - 1), anchor: .bottomLeading)
        }
    }

    private func drawPoint(_ index: Int, _ context: GraphicsContext) {
        let center = plot.point(of: equalizer.bands[index])
        let radius = index == selected ? 10.0 : 8.5
        let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.fill(circle, with: .color(EqualizerPlot.color(index)))
        context.stroke(circle, with: .color(.white), lineWidth: index == selected ? 2 : 1)
        context.draw(Text("\(index + 1)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white), at: center)
    }
}

/// Mouse input for the graph. SwiftUI has no scroll events, and waits after a click for a second one.
private struct GraphInput: NSViewRepresentable {
    let equalizer: Equalizer
    let plot: EqualizerPlot
    @Binding var selected: Int?
    let onBegin: () -> Void
    let onMove: (Int, Double, Double) -> Void
    let onEnd: () -> Void
    let onAdd: (Int, Double, Double) -> Void
    let onFlatten: (Int) -> Void
    let onWidth: (Int, Double) -> Void

    func makeNSView(context: Context) -> InputView { InputView(self) }
    func updateNSView(_ view: InputView, context: Context) { view.graph = self }

    final class InputView: NSView {
        var graph: GraphInput
        private var drag: (band: Int, start: CGPoint, offset: CGSize, moved: Bool)?

        init(_ graph: GraphInput) {
            self.graph = graph
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(nil)         // finishes typing in a field
            let location = location(event)
            let plot = graph.plot
            let hit = plot.band(at: location, in: graph.equalizer, preferring: graph.selected)
            if event.clickCount == 2 {
                if let hit {
                    graph.onFlatten(hit)
                } else if let free = graph.equalizer.bands.firstIndex(where: { !$0.isOn })
                            ?? graph.equalizer.bands.firstIndex(where: { $0.gain == 0 }) {
                    graph.selected = free
                    graph.onAdd(free, plot.frequency(atX: location.x), plot.level(atY: location.y))
                } else {
                    NSSound.beep()                  // all bands are in use
                }
                return
            }
            graph.selected = hit
            guard let hit else { return }
            let point = plot.point(of: graph.equalizer.bands[hit])
            drag = (hit, location, CGSize(width: point.x - location.x, height: point.y - location.y), false)
        }

        override func mouseDragged(with event: NSEvent) {
            guard var drag else { return }
            let location = location(event)
            if !drag.moved {
                // A click is rarely perfectly still, and must not change the sound.
                guard hypot(location.x - drag.start.x, location.y - drag.start.y) >= 3 else { return }
                drag.moved = true
                self.drag = drag
                graph.onBegin()
            }
            graph.onMove(drag.band, graph.plot.frequency(atX: location.x + drag.offset.width),
                         graph.plot.level(atY: location.y + drag.offset.height))
        }

        override func mouseUp(with event: NSEvent) {
            if drag?.moved == true { graph.onEnd() }
            drag = nil
        }

        override func scrollWheel(with event: NSEvent) {
            guard let band = graph.plot.band(at: location(event), in: graph.equalizer, preferring: graph.selected)
                    ?? graph.selected, event.momentumPhase.isEmpty else { return }
            let distance = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
            if distance != 0 { graph.onWidth(band, exp(distance / 100)) }
        }
    }
}

/// Every band in numbers.
private struct BandTable: View {
    let equalizer: Equalizer
    @Binding var selected: Int?
    let change: (Int, @escaping (inout Equalizer.Band) -> Void) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .trailing, spacing: 6) {
                Color.clear.frame(height: 20)
                ForEach(["Type", "Hz", "dB", "Q"], id: \.self) { Text($0).frame(height: 22) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 30, alignment: .trailing)
            .padding(.vertical, 6)
            ForEach(equalizer.bands.indices, id: \.self) { index in
                BandColumn(index: index, band: equalizer.bands[index], isSelected: selected == index,
                           select: { selected = $0 ? index : nil }, change: { change(index, $0) })
                    .equatable()
            }
        }
    }
}

/// Looks like plain text until the mouse is over it.
private struct PresetName: View {
    let name: String
    let rename: (String) -> Void
    @State private var isHovered = false

    var body: some View {
        EntryField(text: name, label: "Preset name", placeholder: "Custom curve", onCommit: rename)
            .frame(width: 260)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(.quaternary.opacity(isHovered ? 1 : 0), in: RoundedRectangle(cornerRadius: 4))
            .padding(.leading, -4)
            .onHover { isHovered = $0 }
            .help("Click to rename the preset")
    }
}

/// Reports what was typed once, on Return or when the field is left; Esc restores the old text. SwiftUI's
/// own field reports every letter, so typing 3500 would also play 3, 35 and 350 Hz.
private struct EntryField: NSViewRepresentable {
    let text: String
    let label: String
    /// Without a frame around the field when there is one.
    var placeholder: String?
    let onCommit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.setAccessibilityLabel(label)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        if let placeholder {
            field.placeholderString = placeholder
            field.isBordered = false
            field.drawsBackground = false
            field.font = .preferredFont(forTextStyle: .caption1)
            field.textColor = .secondaryLabelColor
        } else {
            field.bezelStyle = .roundedBezel
            field.alignment = .center
            field.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.entry = self
        context.coordinator.showText(in: field)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var entry: EntryField
        private var isTyping = false

        init(_ entry: EntryField) { self.entry = entry }

        func showText(in field: NSTextField) {
            if !isTyping, field.stringValue != entry.text { field.stringValue = entry.text }
        }

        func controlTextDidChange(_ notification: Notification) { isTyping = true }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard isTyping, let field = notification.object as? NSTextField else { return }
            isTyping = false
            entry.onCommit(field.stringValue)
            // For text that was refused or corrected without changing anything.
            DispatchQueue.main.async { self.showText(in: field) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline):
                control.window?.makeFirstResponder(nil)
            case #selector(NSResponder.cancelOperation):
                isTyping = false
                control.abortEditing()
                control.stringValue = entry.text
                control.window?.makeFirstResponder(nil)
            default:
                return false
            }
            return true
        }
    }
}

/// Compared by what it shows, so dragging one band doesn't rebuild the fields of the other nine.
private struct BandColumn: View, Equatable {
    let index: Int
    let band: Equalizer.Band
    let isSelected: Bool
    let select: (Bool) -> Void
    let change: (@escaping (inout Equalizer.Band) -> Void) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.index == b.index && a.band == b.band && a.isSelected == b.isSelected
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Toggle("Band \(index + 1)", isOn: Binding(get: { band.isOn }, set: { isOn in
                    change { $0.isOn = isOn }
                    select(isOn)
                }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                Text("\(index + 1)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 17, height: 17)
                    .background(EqualizerPlot.color(index).opacity(band.isOn ? 1 : 0.35), in: Circle())
            }
            .frame(height: 20)
            Group {
                shapeMenu
                field("Frequency", band.frequency, digits: 1) { $0.frequency = $1 }
                field("Gain", band.gain, digits: 2) { $0.gain = $1 }
                field("Q", band.q, digits: 3) { $0.q = $1 }
            }
            .frame(height: 22)
            .opacity(band.isOn ? 1 : 0.4)
        }
        .padding(6)
        .frame(maxWidth: .infinity)
        .background(isSelected ? AnyShapeStyle(EqualizerPlot.color(index).opacity(0.15)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { select(true) }
    }

    private func field(_ name: String, _ value: Double, digits: Int,
                       _ set: @escaping (inout Equalizer.Band, Double) -> Void) -> some View {
        EntryField(text: value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never)),
                   label: "\(name) of band \(index + 1)") { text in
            if let new = Equalizer.number(text), new != value { change { set(&$0, new) } }
        }
        .controlSize(.small)
    }

    private var shapeMenu: some View {
        Menu {
            Picker("Type", selection: Binding(get: { band.shape }, set: { shape in change { $0.shape = shape } })) {
                ForEach(Equalizer.Shape.allCases, id: \.self) { shape in
                    Label { Text(shape.title) } icon: { Image(nsImage: shape.icon) }.tag(shape)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(nsImage: band.shape.wideIcon)
        }
        .controlSize(.small)
        .menuIndicator(.hidden)
        .help(band.shape.title)
        .accessibilityLabel("Type of band \(index + 1): \(band.shape.title)")
    }
}

extension Equalizer.Shape {
    var title: String {
        switch self {
        case .peak: "Peak"
        case .lowShelf: "Low Shelf"
        case .highShelf: "High Shelf"
        }
    }

    private static let icons = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.draw(margin: 0)) })
    private static let wideIcons = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.draw(margin: 8)) })
    var icon: NSImage { Self.icons[self]! }
    /// A menu button puts its image at the left; the margin centers the shape.
    var wideIcon: NSImage { Self.wideIcons[self]! }

    private func draw(margin: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 22 + 2 * margin, height: 12), flipped: false) { _ in
            NSAffineTransform(transform: AffineTransform(translationByX: margin, byY: 0)).concat()
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            switch self {
            case .peak:
                path.move(to: NSPoint(x: 1, y: 2))
                path.curve(to: NSPoint(x: 11, y: 10), controlPoint1: NSPoint(x: 8, y: 2), controlPoint2: NSPoint(x: 8, y: 10))
                path.curve(to: NSPoint(x: 21, y: 2), controlPoint1: NSPoint(x: 14, y: 10), controlPoint2: NSPoint(x: 14, y: 2))
            case .lowShelf, .highShelf:
                let (left, right) = self == .lowShelf ? (10.0, 2.0) : (2, 10)
                path.move(to: NSPoint(x: 1, y: left))
                path.line(to: NSPoint(x: 6, y: left))
                path.curve(to: NSPoint(x: 16, y: right), controlPoint1: NSPoint(x: 11, y: left), controlPoint2: NSPoint(x: 11, y: right))
                path.line(to: NSPoint(x: 21, y: right))
            }
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}

final class EqualizerWindowController {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show(_ device: LadderDevice) {
        let window = window ?? makeWindow()
        self.window = window
        window.undoManager?.removeAllActions()
        let controller = NSHostingController(rootView: EqualizerView(model: model, device: device) { [weak window] in
            window?.makeFirstResponder(nil)
        }.id(device.uid))
        controller.sizingOptions = .minSize
        let frame = window.frame
        window.contentViewController = controller
        window.setFrame(frame, display: true)
        window.title = "Equalizer – \(device.name)"
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        // SwiftUI puts the cursor into the first field, which looks as if band 1 was meant.
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
