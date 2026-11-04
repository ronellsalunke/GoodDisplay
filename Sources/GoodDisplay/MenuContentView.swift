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

            Toggle("", isOn: Binding(
                get: { display.isEnabled },
                set: { manager.setEnabled(display, $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel("Turn \(display.name) on or off")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(display.isEnabled ? 0.075 : 0.045))
        )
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

private struct BrightnessSlider: View {
    let value: Double
    let onChange: (Double) -> Void

    private let knobSize: CGFloat = 17

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let travel = max(1, width - knobSize)
            let fraction = CGFloat(max(0, min(1, value)))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.17))
                    .frame(height: 5)
                    .padding(.horizontal, knobSize / 2)

                Capsule()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: knobSize / 2 + fraction * travel, height: 5)
                    .padding(.leading, knobSize / 2)

                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle().stroke(Color.black.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 1)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: fraction * travel)
            }
            .frame(height: knobSize)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let fraction = (gesture.location.x - knobSize / 2) / travel
                        onChange(Double(min(1, max(0, fraction))))
                    }
            )
        }
        .frame(height: knobSize)
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let step = 1.0 / 16.0
            switch direction {
            case .increment:
                onChange(min(1, value + step))
            case .decrement:
                onChange(max(0, value - step))
            @unknown default:
                break
            }
        }
    }
}
