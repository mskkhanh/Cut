import SwiftUI

/// A segmented control whose segments each have a tooltip and an optional shortcut.
/// The system segmented picker cannot show a tooltip per segment.
struct CutSegments<Value: Hashable>: View {
    struct Item {
        let value: Value
        let label: String
        let command: CutCommand
        var help: String?
    }

    let title: String
    let items: [Item]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let selected = item.value == selection
                Button { selection = item.value } label: {
                    Text(item.label)
                        .padding(.horizontal, 9)
                        .frame(height: 19)
                        .background(Color.primary.opacity(selected ? 0.17 : 0), in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .command(item.command, help: item.help)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

struct CutButtonStyle: ButtonStyle {
    var iconOnly = false
    var recording = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, iconOnly: iconOnly, recording: recording)
    }

    private struct Face: View {
        let configuration: Configuration
        let iconOnly: Bool
        let recording: Bool
        @Environment(\.controlSize) private var size
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        private var hovered = State<Bool>(initialValue: false)

        var body: some View {
            let height: CGFloat = size == .mini ? 20 : 24
            let shape = RoundedRectangle(cornerRadius: iconOnly ? height / 2 : 6)
            configuration.label
                .foregroundStyle(Color.white.opacity(enabled ? 0.96 : 0.38))
                .padding(.horizontal, iconOnly ? 0 : (size == .mini ? 6 : 9))
                .frame(width: iconOnly ? height : nil, height: height)
                .background(fill, in: shape)
                .contentShape(shape)
                .onHover { hovered.wrappedValue = $0 }
                .focusEffectDisabled()
        }

        private var fill: Color {
            if recording && enabled {
                if configuration.isPressed { return Color(red: 0.63, green: 0.11, blue: 0.15) }
                return Color(red: hovered.wrappedValue ? 0.87 : 0.77, green: 0.14, blue: 0.19)
            }
            if enabled && hovered.wrappedValue {
                return configuration.isPressed ? Color(red: 0.03, green: 0.41, blue: 0.49)
                    : Color(red: 0.02, green: 0.57, blue: 0.65)
            }
            return Color(white: configuration.isPressed || focused ? 0.22 : iconOnly ? 0.13 : 0.045)
        }
    }
}
