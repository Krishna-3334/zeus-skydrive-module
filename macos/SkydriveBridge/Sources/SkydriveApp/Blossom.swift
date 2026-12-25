import SwiftUI
import SkydriveAppCore

/// Skydrive's floating mark: overlapping translucent petals drawn in code. Original artwork, no copied assets.
/// Turns slowly while working (still when Reduce Motion is on); grey when the brain is unavailable.
struct BlossomView: View {
    var size: CGFloat = 56
    var spinning = false
    var dimmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !spinning || reduceMotion)) { t in
            let seconds = t.date.timeIntervalSinceReferenceDate
            petals.frame(width: size * 1.1, height: size * 1.1).drawingGroup().rotationEffect(.degrees(spinning && !reduceMotion ? (seconds * 40).truncatingRemainder(dividingBy: 360) : 0))
        }
        .frame(width: size, height: size)
        .saturation(dimmed ? 0.1 : 1)
        .opacity(dimmed ? 0.7 : 1)
        // A fixed glow behind the flower: a shadow on the turning petals would be re-blurred on every frame.
        .background(Circle().fill(RadialGradient(colors: [Color(red: 0.10, green: 0.35, blue: 1).opacity(dimmed ? 0 : 0.5), .clear],
                                                 center: .center, startRadius: size * 0.2, endRadius: size * 0.62)).frame(width: size * 1.24, height: size * 1.24))
    }

    private var petals: some View {
        ZStack {
            ForEach(0..<6, id: \.self) { i in
                Ellipse()
                    .fill(LinearGradient(colors: [Color(red: 0.45, green: 0.76, blue: 1), Color(red: 0.07, green: 0.32, blue: 0.98)],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(Ellipse().strokeBorder(.white.opacity(0.35), lineWidth: size * 0.012))
                    .frame(width: size * 0.42, height: size * 0.52)
                    .offset(y: -size * 0.23)
                    .rotationEffect(.degrees(Double(i) * 60))
                    .opacity(0.82)
            }
            Circle()
                .fill(RadialGradient(colors: [.white, Color(red: 0.62, green: 0.84, blue: 1).opacity(0.85), .clear],
                                     center: .center, startRadius: 0, endRadius: size * 0.2))
                .frame(width: size * 0.4, height: size * 0.4)
        }
    }
}

/// Dark translucent rounded surface shared by the status pill, composer and details card.
struct DarkGlass: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        content
            .background {
                ZStack { VisualEffectBackground(); Color.black.opacity(0.55) }
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            }
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.32), radius: 10, y: 5)
    }
}
