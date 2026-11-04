import AppKit
import SwiftUI

struct MenuContentView: View {
    @EnvironmentObject private var manager: DisplayManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if manager.displays.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "display.slash")
                    Text("No displays found")
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            } else {
                ForEach(manager.displays) { display in
                    DisplaySection(display: display, manager: manager)
                }
            }

            if let message = manager.message {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            Divider()
                .padding(.top, 2)

            footer
        }
        .padding(13)
        .frame(width: 356)
    }

    private var footer: some View {
        HStack(spacing: 7) {
            if manager.accessibilityGranted, manager.keyboardTapActive {
                Image(systemName: "keyboard")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Brightness keys control the display under the pointer")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if manager.accessibilityGranted {
                Button {
                    manager.restartKeyboardTap()
                } label: {
                    Label("Keyboard control unavailable — Retry", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    manager.requestAccessibility()
                } label: {
                    Label("Enable brightness keys", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help("Allow Good Display in System Settings > Privacy & Security > Accessibility")
            }

            Spacer(minLength: 8)

            Button {
                NSApp.terminate(nil)
            } label: {
                Text("Quit")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 2)
    }
}

private struct DisplaySection: View {
    let display: ManagedDisplay
    @ObservedObject var manager: DisplayManager
    private var percent: Int {
        Int((display.brightness * 100).rounded())
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if display.isEnabled {
                if display.isControllable {
                    brightnessControls
                } else {
                    Text("Brightness is not available for this display")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.top, 7)
                        .padding(.bottom, 2)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: display.isBuiltIn ? "laptopcomputer" : "display")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(display.isEnabled ? .primary : .secondary)
                .frame(width: 21)

            Text(display.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(display.isEnabled ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            NativeSwitch(isOn: Binding(
                get: { display.isEnabled },
                set: { manager.setEnabled(display, $0) }
            ))
            .accessibilityLabel("Turn \(display.name) on or off")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var brightnessControls: some View {
        VStack(spacing: 5) {
            HStack {
                Text("Brightness")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(percent)%")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Image(systemName: "sun.min")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                BrightnessSlider(value: display.brightness) { value in
                    manager.setBrightness(display, value)
                }
                Image(systemName: "sun.max")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 7)
        .padding(.bottom, 3)
    }
}

private struct BrightnessSlider: NSViewRepresentable {
    let value: Double
    let onChange: (Double) -> Void

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(
            value: value,
            minValue: 0,
            maxValue: 1,
            target: context.coordinator,
            action: #selector(Coordinator.valueChanged(_:))
        )
        slider.isContinuous = true
        slider.setAccessibilityLabel("Brightness")
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.onChange = onChange
        if abs(slider.doubleValue - value) > 0.0001 {
            slider.doubleValue = value
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    final class Coordinator: NSObject {
        var onChange: (Double) -> Void

        init(onChange: @escaping (Double) -> Void) {
            self.onChange = onChange
        }

        @objc func valueChanged(_ sender: NSSlider) {
            onChange(sender.doubleValue)
        }
    }
}

private struct NativeSwitch: NSViewRepresentable {
    @Binding var isOn: Bool

    func makeNSView(context: Context) -> NSSwitch {
        let control = NSSwitch()
        // The popover focuses its first control on open, which draws a focus
        // ring that makes the off state look like an empty outline.
        control.refusesFirstResponder = true
        control.target = context.coordinator
        control.action = #selector(Coordinator.valueChanged(_:))
        return control
    }

    func updateNSView(_ control: NSSwitch, context: Context) {
        context.coordinator.isOn = $isOn
        let desired: NSControl.StateValue = isOn ? .on : .off
        if control.state != desired {
            control.state = desired
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isOn: $isOn)
    }

    final class Coordinator: NSObject {
        var isOn: Binding<Bool>

        init(isOn: Binding<Bool>) {
            self.isOn = isOn
        }

        @objc func valueChanged(_ sender: NSSwitch) {
            isOn.wrappedValue = sender.state == .on
        }
    }
}
