import AppKit
import SwiftUI

struct MenuContentView: View {
    @EnvironmentObject private var manager: DisplayManager

    static let menuWidth: CGFloat = 320

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if manager.displays.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "display.slash")
                    Text("No displays found")
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            } else {
                ForEach(Array(manager.displays.enumerated()), id: \.element.id) { index, display in
                    if index > 0 {
                        Divider()
                            .padding(.horizontal, 6)
                    }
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
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: Self.menuWidth)
    }
}

private struct DisplaySection: View {
    let display: ManagedDisplay
    @ObservedObject var manager: DisplayManager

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
                        .padding(.top, 2)
                        .padding(.bottom, 6)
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
                .font(.system(size: 13.5, weight: .semibold))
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
        .padding(.vertical, 6)
    }

    private var brightnessControls: some View {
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
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 6)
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
        slider.trackFillColor = .controlAccentColor
        slider.setAccessibilityLabel("Brightness")
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.onChange = onChange
        slider.trackFillColor = .controlAccentColor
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
