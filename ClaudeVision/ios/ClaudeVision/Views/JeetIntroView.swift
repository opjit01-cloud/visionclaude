import SwiftUI

struct JeetIntroView: View {
    let onFinish: () -> Void

    @State private var logoScale: CGFloat = 0.72
    @State private var logoOpacity: Double = 0
    @State private var ringScale: CGFloat = 0.6
    @State private var ringOpacity: Double = 0
    @State private var subtitleOpacity: Double = 0

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.04, blue: 0.06),
                    Color(red: 0.08, green: 0.05, blue: 0.03),
                    Color.black
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            // Ambient orange-gold glow
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.anthropicOrange.opacity(0.35),
                            Color.orange.opacity(0.08),
                            .clear
                        ],
                        center: .center,
                        startRadius: 10,
                        endRadius: 210
                    )
                )
                .frame(width: 380, height: 380)
                .scaleEffect(ringScale)
                .opacity(ringOpacity)

            VStack(spacing: 20) {
                ZStack {
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.anthropicOrange, Color.yellow.opacity(0.7), Color.anthropicOrange.opacity(0.2)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 2
                        )
                        .frame(width: 112, height: 112)
                        .scaleEffect(ringScale)
                        .opacity(ringOpacity)

                    Image(systemName: "eyeglasses")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, Color.anthropicOrange],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                .scaleEffect(logoScale)
                .opacity(logoOpacity)

                VStack(spacing: 6) {
                    Text("JEET")
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .tracking(8)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, Color(red: 1.0, green: 0.82, blue: 0.6)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )

                    Text("RAY-BAN META • AI VISION STUDIO")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .tracking(2.5)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .opacity(subtitleOpacity)
            }
        }
        .onTapGesture {
            onFinish()
        }
        .onAppear {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.72)) {
                logoScale = 1.0
                logoOpacity = 1.0
                ringScale = 1.05
                ringOpacity = 1.0
            }
            withAnimation(.easeOut(duration: 0.6).delay(0.25)) {
                subtitleOpacity = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) {
                onFinish()
            }
        }
    }
}
