import SwiftUI
import UIKit

enum Brand {
  /// Electric violet → hot pink → amber: the AI's colours (orb, edge glow, caption chip).
  static let uiGradientColors: [UIColor] = [
    UIColor(red: 0.42, green: 0.36, blue: 1.00, alpha: 1),
    UIColor(red: 0.85, green: 0.33, blue: 0.95, alpha: 1),
    UIColor(red: 1.00, green: 0.45, blue: 0.55, alpha: 1),
    UIColor(red: 1.00, green: 0.72, blue: 0.35, alpha: 1),
  ]
  static let colors: [Color] = uiGradientColors.map(Color.init(uiColor:))
  static let violet = colors[0]
  static let pink = colors[2]
  static let live = Color(red: 1.0, green: 0.27, blue: 0.33)
  static let ink = Color(red: 0.035, green: 0.035, blue: 0.06)

  static var gradient: LinearGradient {
    LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
  }

  static func angular(_ degrees: Double) -> AngularGradient {
    AngularGradient(colors: colors + [colors[0]], center: .center, angle: .degrees(degrees))
  }
}

// MARK: - Glass

extension View {
  /// Liquid Glass on iOS 26+, frosted material before that.
  @ViewBuilder
  func glass<S: InsettableShape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
    if #available(iOS 26.0, *) {
      let base: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
      self.glassEffect(interactive ? base.interactive() : base, in: shape)
    } else {
      self.background {
        ZStack {
          shape.fill(.ultraThinMaterial)
          if let tint { shape.fill(tint.opacity(0.35)) }
          shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
      }
    }
  }
}

/// Round glass button used across the dock and top bar.
struct GlassCircleButton: View {
  let systemImage: String
  var size: CGFloat = 52
  var tint: Color?
  var active = false
  var label: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: size * 0.36, weight: .semibold))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(active ? Color.black : Color.white)
        .contentTransition(.symbolEffect(.replace))
        .frame(width: size, height: size)
        .background { if active { Circle().fill(.white) } }
        .glass(Circle(), tint: tint, interactive: true)
    }
    .buttonStyle(PressScale())
    .accessibilityLabel(label)
  }
}

struct PressScale: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(configuration.isPressed ? 0.92 : 1)
      .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
  }
}

// MARK: - Voice visuals

/// A living orb. Breathes when idle; swells with the AI's voice (colour) and yours (white core).
struct VoiceOrb: View {
  let tap: AudioTap?
  var size: CGFloat = 220
  var active = true

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      let levels = tap?.levels ?? .init(you: 0, ai: 0)
      let ai = CGFloat(active ? levels.ai : 0)
      let you = CGFloat(active ? levels.you : 0)
      let breathe = 0.5 + 0.5 * sin(t * 1.6)
      ZStack {
        // Outer bloom
        Circle()
          .fill(Brand.angular(t * 40))
          .blur(radius: size * (0.22 + ai * 0.12))
          .opacity(0.55 + ai * 0.45)
          .scaleEffect(0.9 + breathe * 0.05 + ai * 0.35)
        // Swirling body
        ZStack {
          ForEach(0..<3) { i in
            Ellipse()
              .fill(Brand.angular(t * (55 + Double(i) * 25) + Double(i) * 120))
              .frame(width: size * 0.78, height: size * (0.62 + 0.08 * CGFloat(i)))
              .rotationEffect(.degrees(t * (30 + Double(i) * 18) + Double(i) * 60))
              .blur(radius: size * 0.05)
              .opacity(0.8)
          }
        }
        .scaleEffect(0.82 + breathe * 0.04 + ai * 0.22)
        .mask(Circle().frame(width: size * 0.86, height: size * 0.86).blur(radius: size * 0.03))
        // Glass rim and highlight
        Circle()
          .strokeBorder(
            LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing),
            lineWidth: 1.2
          )
          .frame(width: size * 0.86, height: size * 0.86)
          .scaleEffect(0.82 + breathe * 0.04 + ai * 0.22)
        // Your voice: a white core that lights up while you talk
        Circle()
          .fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center, startRadius: 0, endRadius: size * 0.3))
          .frame(width: size * 0.6, height: size * 0.6)
          .opacity(0.15 + you * 0.85)
          .scaleEffect(0.6 + you * 0.6)
          .blendMode(.plusLighter)
      }
      .frame(width: size, height: size)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A Siri-style glow that runs around the screen edge while the AI talks, and a soft white
/// rise at the bottom while you do.
struct EdgeGlow: View {
  let tap: AudioTap?
  var active: Bool

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      let levels = tap?.levels ?? .init(you: 0, ai: 0)
      let ai = active ? Double(levels.ai) : 0
      let you = active ? Double(levels.you) : 0
      ZStack {
        RoundedRectangle(cornerRadius: 58, style: .continuous)
          .strokeBorder(Brand.angular(t * 90), lineWidth: 10 + ai * 18)
          .blur(radius: 14 + ai * 10)
          .opacity(ai * 1.1)
        RoundedRectangle(cornerRadius: 58, style: .continuous)
          .strokeBorder(Brand.angular(t * 90), lineWidth: 2.5)
          .blur(radius: 1.5)
          .opacity(ai * 0.9)
        VStack {
          Spacer()
          LinearGradient(colors: [.white.opacity(0), .white.opacity(0.28)], startPoint: .top, endPoint: .bottom)
            .frame(height: 220)
            .opacity(you)
        }
      }
      .ignoresSafeArea()
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Small bars that dance with a level, for chips.
struct LevelBars: View {
  let tap: AudioTap?
  var color: Color = .white

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      let levels = tap?.levels ?? .init(you: 0, ai: 0)
      let level = CGFloat(max(levels.ai, levels.you))
      HStack(spacing: 2.5) {
        ForEach(0..<4) { i in
          let wobble = 0.5 + 0.5 * sin(t * 9 + Double(i) * 1.7)
          Capsule()
            .fill(color)
            .frame(width: 3, height: 4 + 12 * level * CGFloat(0.4 + 0.6 * wobble))
        }
      }
      .frame(height: 16)
    }
  }
}

/// Slowly drifting aurora behind everything when there's no picture.
struct AuroraBackground: View {
  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      GeometryReader { geo in
        let w = geo.size.width, h = geo.size.height
        ZStack {
          Brand.ink
          Circle().fill(Brand.violet).frame(width: w * 1.1)
            .offset(x: cos(t * 0.11) * w * 0.3, y: -h * 0.28 + sin(t * 0.13) * h * 0.06)
            .blur(radius: 120).opacity(0.45)
          Circle().fill(Brand.pink).frame(width: w * 0.9)
            .offset(x: sin(t * 0.09) * w * 0.35, y: h * 0.3 + cos(t * 0.1) * h * 0.05)
            .blur(radius: 130).opacity(0.28)
          Circle().fill(Brand.colors[3]).frame(width: w * 0.6)
            .offset(x: -w * 0.3 + sin(t * 0.07) * w * 0.1, y: h * 0.05)
            .blur(radius: 140).opacity(0.12)
        }
        .frame(width: w, height: h)
      }
    }
    .ignoresSafeArea()
  }
}

extension Font {
  static func rounded(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
    .system(size: size, weight: weight, design: .rounded)
  }
}
