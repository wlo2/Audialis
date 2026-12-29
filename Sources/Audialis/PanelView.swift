import AppKit
import SwiftUI

/// The panel under the menu bar icon.
struct PanelView: View {
    let model: AppModel
    let openSettings: () -> Void
    let openEqualizer: (LadderDevice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = model.snapshot.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AppsSection(model: model)
            Divider()
            DevicesSection(model: model, openEqualizer: openEqualizer)
            Divider()
            HStack {
                Button("Settings…", action: openSettings)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 340)
    }
}

private struct AppsSection: View {
    let model: AppModel
    private let rowHeight: CGFloat = 30
    private let collapsedRows = 5
    /// The full list scrolls beyond this.
    private let visibleRows = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Apps").font(.headline)
                Spacer()
                if model.snapshot.driver == .ready {
                    Toggle("Per-app volume", isOn: Binding(
                        get: { model.snapshot.settings.perAppVolume },
                        set: { model.setPerAppVolume($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help("Per-app volume")
                }
            }
            if model.snapshot.driver != .ready {
                DriverSetupView(model: model)
            } else if model.apps.isEmpty {
                Text("Apps appear here after they play a sound.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                let apps = model.showsAllApps ? model.apps : Array(model.apps.prefix(collapsedRows))
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(apps) { app in
                            AppRow(app: app, model: model).frame(height: rowHeight)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(apps.count, visibleRows)) * rowHeight)
                .disabled(!model.snapshot.settings.perAppVolume)
                .opacity(model.snapshot.settings.perAppVolume ? 1 : 0.5)
                if model.apps.count > collapsedRows {
                    let title = model.showsAllApps ? "Show fewer apps" : "Show all \(model.apps.count) apps"
                    Button { model.showsAllApps.toggle() } label: {
                        Image(systemName: model.showsAllApps ? "chevron.up" : "chevron.down")
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(title)
                    .accessibilityLabel(title)
                }
            }
        }
    }
}

private struct AppRow: View {
    let app: AppVolume
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 20, height: 20)
            Text(app.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 104, alignment: .leading)
                .help(app.name)
            Slider(value: Binding(get: { app.volume }, set: { model.setVolume($0, of: app) }), in: 0...1)
                .controlSize(.small)
                .opacity(app.muted ? 0.4 : 1)
                .accessibilityLabel("Volume of \(app.name)")
            Text(app.volume, format: .percent.precision(.fractionLength(0)))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
            Button { model.toggleMute(of: app) } label: {
                Image(systemName: app.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(app.muted ? Color.red : Color.secondary)
                    .frame(width: 20)
            }
            .buttonStyle(.borderless)
            .help(app.muted ? "Unmute" : "Mute")
            .accessibilityLabel(app.muted ? "Unmute \(app.name)" : "Mute \(app.name)")
        }
        .contextMenu {
            Button("Reset to 100%") { model.setVolume(1, of: app) }
            Button("Remove from List") { model.remove(app) }
        }
    }

    private var icon: NSImage {
        app.path.map { NSWorkspace.shared.icon(forFile: $0) } ?? NSWorkspace.shared.icon(for: .application)
    }
}

/// Shown in the panel and in Settings while the driver is missing or outdated.
struct DriverSetupView: View {
    let model: AppModel

    var body: some View {
        let isUpdate = model.snapshot.driver == .outdated
        VStack(alignment: .leading, spacing: 8) {
            Text(isUpdate
                 ? "The audio driver is from another version of Audialis."
                 : "Per-app volume needs the Audialis audio driver. Installing it asks for your password and interrupts sound for a moment.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(isUpdate ? "Update Driver…" : "Install Driver…") { model.installDriver() }
                    .disabled(model.isInstalling)
                if model.isInstalling { ProgressView().controlSize(.small) }
            }
            if let error = model.installError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct DevicesSection: View {
    let model: AppModel
    let openEqualizer: (LadderDevice) -> Void
    private let rowHeight: CGFloat = 28

    private struct Drag { let uid: String; let distance: CGFloat }
    /// Resets itself when the drag ends or is interrupted, such as by the panel closing.
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.2))) private var drag: Drag?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Output Priority").font(.headline)
                Spacer()
                if model.isOverridden {
                    Button("Follow Priority") { model.followPriority() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .help("You chose this device by hand. Go back to the highest one that is connected.")
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(model.devices.enumerated()), id: \.element.id) { index, device in
                        DeviceRow(device: device, rank: index + 1, model: model) { openEqualizer(device) }
                            .frame(height: rowHeight)
                            .background(isDragged(device) ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .offset(y: offset(of: device, at: index))
                            .zIndex(isDragged(device) ? 1 : 0)
                            .gesture(reorder(device))
                            .contextMenu { menu(for: device, at: index) }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(max(model.devices.count, 1), 7)) * rowHeight)
            Text(model.snapshot.settings.switchesAutomatically
                 ? "Drag to reorder. The highest connected device plays."
                 : "Automatic switching is off. Click a device to use it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // A List can reorder too, but it ignores drags on rows that react to clicks.
    private func reorder(_ device: LadderDevice) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($drag) { value, drag, _ in drag = Drag(uid: device.uid, distance: value.translation.height) }
            .onEnded { value in
                guard let from = model.devices.firstIndex(where: { $0.uid == device.uid }) else { return }
                let to = PriorityLadder.destination(from: from, distance: value.translation.height / rowHeight,
                                                    count: model.devices.count)
                guard to != from else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    model.moveDevices(from: [from], to: to > from ? to + 1 : to)
                }
            }
    }

    private func isDragged(_ device: LadderDevice) -> Bool { drag?.uid == device.uid }

    /// The dragged row follows the mouse; the rows it passes make room.
    private func offset(of device: LadderDevice, at index: Int) -> CGFloat {
        guard let drag, let from = model.devices.firstIndex(where: { $0.uid == drag.uid }) else { return 0 }
        if index == from {
            return min(max(drag.distance, -CGFloat(from) * rowHeight), CGFloat(model.devices.count - 1 - from) * rowHeight)
        }
        let to = PriorityLadder.destination(from: from, distance: drag.distance / rowHeight, count: model.devices.count)
        if from < index, index <= to { return -rowHeight }
        if to <= index, index < from { return rowHeight }
        return 0
    }

    @ViewBuilder
    private func menu(for device: LadderDevice, at index: Int) -> some View {
        Button("Use Now") { model.use(device) }.disabled(!model.isConnected(device))
        Divider()
        Button("Move Up") { model.moveDevices(from: [index], to: index - 1) }.disabled(index == 0)
        Button("Move Down") { model.moveDevices(from: [index], to: index + 2) }
            .disabled(index == model.devices.count - 1)
        Divider()
        Button("Forget Device") { model.forget(device) }.disabled(model.isConnected(device))
    }
}

private struct DeviceRow: View {
    let device: LadderDevice
    let rank: Int
    let model: AppModel
    let openEqualizer: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            output
            equalizerButton
        }
    }

    private var equalizerButton: some View {
        let isOn = model.equalizer(for: device).isAudible && model.snapshot.settings.perAppVolume
        return Button(action: openEqualizer) {
            Text("EQ")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isOn ? Color.white : Color.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Equalizer for \(device.name)")
        .accessibilityLabel("Equalizer for \(device.name), \(isOn ? "on" : "off")")
    }

    private var output: some View {
        let connected = model.isConnected(device)
        let active = model.snapshot.active == device.uid
        return HStack(spacing: 8) {
            Text("\(rank)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .trailing)
            Image(systemName: device.kind.symbol)
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .frame(width: 20)
            Text(device.name)
                .fontWeight(active ? .semibold : .regular)
                .foregroundStyle(connected ? .primary : .tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if active {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            } else if !connected {
                Text("Not connected").font(.caption).foregroundStyle(.tertiary).fixedSize()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if connected { model.use(device) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }
}
