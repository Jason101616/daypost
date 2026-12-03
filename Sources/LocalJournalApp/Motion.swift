import SwiftUI

/// The shared motion tokens. Springs are critically damped on big surfaces
/// and only small things bounce.
enum Motion {
    /// Segmented thumbs, selected day cells, chip states.
    static let snap = Animation.spring(duration: 0.35, bounce: 0.15)
    /// Pager settle and panel detents: no wobble on big surfaces.
    static let page = Animation.spring(duration: 0.46, bounce: 0)
    /// Pin drops, check marks and badge fills.
    static let pop = Animation.spring(duration: 0.5, bounce: 0.45)
    /// Route lines drawing themselves.
    static let drawLong = Animation.easeInOut(duration: 1.6)
    static let drawDuration = 0.9
    static let countDuration = 1.2
    static let reducedFade = Animation.easeInOut(duration: 0.2)

    /// Under Reduce Motion, draws and drops become a short fade.
    static func adapt(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : animation
    }
}

/// The trail gradient only ever draws routes.
enum Trail {
    static let colors = [
        Color(red: 1, green: 0.702, blue: 0.420),
        Color(red: 1, green: 0.435, blue: 0.612),
        Color(red: 0.710, green: 0.482, blue: 0.910),
    ]
    static let gradient = LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
}

/// A segmented control whose thumb slides between choices.
struct SlidingSegments<Value: Hashable>: View {
    var items: [(value: Value, title: String, id: String)]
    var selection: Value
    var onDark = false
    var choose: (Value) -> Void
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.value) { item in
                let isSelected = item.value == selection
                Button {
                    withAnimation(Motion.snap) { choose(item.value) }
                } label: {
                    Text(item.title)
                        .font(.footnote.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(foreground(isSelected))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(.white)
                                    .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "thumb", in: namespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(item.id)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(onDark ? Color.white.opacity(0.1) : Color.black.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
        .sensoryFeedback(.selection, trigger: selection)
    }

    private func foreground(_ isSelected: Bool) -> Color {
        if isSelected { return FootprintPalette.night }
        return onDark ? .white.opacity(0.72) : FootprintPalette.night.opacity(0.8)
    }
}
