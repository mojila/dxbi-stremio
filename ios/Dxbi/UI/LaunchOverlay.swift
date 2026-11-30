import SwiftUI

/**
 * While a stream starts: the title it's going to play, and what's happening (for a torrent, the
 * peers and speed as the file arrives). Shown from Play until the player takes over, so a torrent
 * that takes a while to find people no longer looks like nothing is happening.
 */
struct LaunchOverlay: View {
    @Environment(Stremio.self) private var stremio
    var launch: Launch

    var body: some View {
        ZStack {
            Color.black
            if let art = launch.art {
                Art(url: art)
                    .scaleEffect(1.2)
                    .blur(radius: 45)
                    .opacity(0.4)
                    .clipped()
                LinearGradient(colors: [.black.opacity(0.35), .black.opacity(0.92)], startPoint: .top, endPoint: .bottom)
            }
            VStack(spacing: 22) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .accessibilityHidden(true)
                VStack(spacing: 8) {
                    Text(launch.title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    if !launch.subtitle.isEmpty {
                        Text(launch.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Dx.muted)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 32)
                VStack(spacing: 6) {
                    Text(launch.status)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .contentTransition(.opacity)
                        .accessibilityLabel("Loading \(launch.title): \(launch.status)")
                    if launch.torrent {
                        Text("Downloading from people sharing this file; it starts as soon as enough of it has arrived.")
                            .font(.footnote)
                            .foregroundStyle(Dx.faint)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 40)
                Button("Cancel") { stremio.cancelLaunch() }
                    .dxGlassButton()
                    .tint(.white)
                    .padding(.top, 6)
            }
        }
        .ignoresSafeArea()
    }
}
