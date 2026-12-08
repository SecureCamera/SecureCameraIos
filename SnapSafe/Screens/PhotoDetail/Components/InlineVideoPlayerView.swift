//
//  InlineVideoPlayerView.swift
//  SnapSafe
//
//  A full glass-native video page for the detail pager: a bare AVPlayerLayer
//  surface with our own transport controls (play/pause, scrubber, time) and the
//  glass action toolbar (Share/Decoy/Delete) stacked together at the bottom, so
//  nothing overlaps. AVKit's built-in controls are not used.
//

import SwiftUI
import AVKit

struct InlineVideoPlayerView: View {
    /// Called when the video is deleted, so the parent can pop the detail view.
    let onRequestDismiss: () -> Void
    /// Presents the video info sheet for this page's video.
    let onInfo: () -> Void
    /// Reports glass-control visibility so the page-level photo counter chip
    /// can fade in/out alongside the video transport.
    var onControlsVisibilityChange: ((Bool) -> Void)? = nil
    /// Shared with the pager: true while the video is pinch-zoomed, which
    /// disables paging and the dismiss drag (same contract as photo pages).
    @Binding internal var isZoomed: Bool

    /// Pager-level chrome state; nil outside the pager (e.g. previews).
    @Environment(PagerChromeState.self) private var chrome: PagerChromeState?

    private var isChromeSuppressed: Bool { chrome?.isDismissDragging ?? false }

    /// Owned by the hosting page controller, which drives playback setup and
    /// teardown from UIKit appearance callbacks (see InlineVideoHostingController).
    @ObservedObject var viewModel: VideoPlayerViewModel
    @State private var scrubFraction: Double = 0
    @State private var showDeleteConfirmation = false

    init(
        viewModel: VideoPlayerViewModel,
        isZoomed: Binding<Bool> = .constant(false),
        onRequestDismiss: @escaping () -> Void,
        onInfo: @escaping () -> Void = {},
        onControlsVisibilityChange: ((Bool) -> Void)? = nil
    ) {
        self._isZoomed = isZoomed
        self.onRequestDismiss = onRequestDismiss
        self.onInfo = onInfo
        self.onControlsVisibilityChange = onControlsVisibilityChange
        self.viewModel = viewModel
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Video surface — fills the whole screen so the video is centered
            // on the display, and stays put whether or not the chrome is shown.
            Group {
                if let player = viewModel.player {
                    ZoomableScrollView(
                        minZoom: 1.0,
                        maxZoom: 6.0,
                        isZoomed: $isZoomed,
                        onSingleTap: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewModel.toggleControls()
                            }
                        }
                    ) {
                        VideoSurfaceView(player: player)
                    }
                } else if viewModel.isLoading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(1.5)
                } else if viewModel.error != nil {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.7))
                        Text("Could not play video")
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            // Chrome — overlaid at the bottom so it never affects the video's
            // layout. Both bars are faded with opacity (never conditionally
            // rendered) so nothing reflows when they hide or mid-dismiss drag.
            // Also hidden while pinch-zoomed, matching the photo pages.
            let isChromeVisible = viewModel.showControls && !isChromeSuppressed && !isZoomed
            VStack(spacing: 12) {
                Spacer()
                    .allowsHitTesting(false)
                VideoTransportBar(
                    isPlaying: viewModel.isPlaying,
                    didPlayToEnd: viewModel.didPlayToEnd,
                    isMuted: viewModel.isMuted,
                    currentTime: viewModel.currentTime,
                    duration: viewModel.duration,
                    fraction: $scrubFraction,
                    onPlayPause: { viewModel.togglePlayback() },
                    onReplay: { viewModel.replay() },
                    onToggleMute: { viewModel.toggleMute() },
                    onScrubBegan: { viewModel.beginScrubbing() },
                    onScrubEnded: { viewModel.endScrubbing(atFraction: scrubFraction) }
                )
                VideoDetailToolbar(
                    onInfo: onInfo,
                    onShare: { viewModel.share() },
                    onDelete: { showDeleteConfirmation = true },
                    onToggleDecoy: { viewModel.toggleDecoy() },
                    showDecoyButton: viewModel.isPoisonPillConfigured,
                    decoyButtonTitle: viewModel.decoyButtonTitle,
                    decoyButtonIcon: viewModel.decoyButtonIcon,
                    isDecoyOperationLoading: viewModel.isDecoyOperationLoading
                )
            }
            .opacity(isChromeVisible ? 1 : 0)
            .allowsHitTesting(isChromeVisible)
            .accessibilityHidden(!isChromeVisible)
        }
        .animation(.easeInOut(duration: 0.2), value: isChromeSuppressed)
        .animation(.easeInOut(duration: 0.2), value: isZoomed)
        .onChange(of: scrubFraction) { _, fraction in
            if viewModel.isScrubbing { viewModel.scrub(toFraction: fraction) }
        }
        .onChange(of: viewModel.currentTime) { _, _ in
            guard !viewModel.isScrubbing, let duration = viewModel.duration, duration > 0 else { return }
            scrubFraction = viewModel.currentTime / duration
        }
        .onAppear {
            viewModel.loadActionState()
        }
        .onDisappear {
            // Fires when the pager drops a page two swipes away, so it must not
            // touch the audio session the visible page is using.
            viewModel.cleanup(deactivatingAudioSession: false)
        }
        .onChange(of: viewModel.showControls, initial: true) { _, visible in
            onControlsVisibilityChange?(visible)
        }
        .alert("Delete Video", isPresented: $showDeleteConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                viewModel.deleteVideo()
                onRequestDismiss()
            }
        } message: {
            Text("Are you sure you want to delete this video? This action cannot be undone.")
        }
        .alert("Decoy Limit Reached", isPresented: $viewModel.showDecoyLimitAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("You can have a maximum of 10 decoy items. Remove an existing decoy before adding a new one.")
        }
    }
}

// MARK: - Transport bar

private struct VideoTransportBar: View {
    let isPlaying: Bool
    let didPlayToEnd: Bool
    let isMuted: Bool
    let currentTime: TimeInterval
    let duration: TimeInterval?
    @Binding var fraction: Double
    let onPlayPause: () -> Void
    let onReplay: () -> Void
    let onToggleMute: () -> Void
    let onScrubBegan: () -> Void
    let onScrubEnded: () -> Void

    private var leadingIcon: String {
        if didPlayToEnd { return "arrow.counterclockwise" }
        return isPlaying ? "pause.fill" : "play.fill"
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: didPlayToEnd ? onReplay : onPlayPause) {
                Image(systemName: leadingIcon)
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(didPlayToEnd ? "Replay" : (isPlaying ? "Pause" : "Play"))

            Text(currentTime.formattedTime)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.primary)

            Slider(value: $fraction, in: 0...1) { editing in
                if editing { onScrubBegan() } else { onScrubEnded() }
            }
            .tint(.primary)

            Text((duration ?? 0).formattedTime)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.primary.opacity(0.7))

            Button(action: onToggleMute) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isMuted ? "Unmute" : "Mute")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .glassTransportBackground()
        .padding(.horizontal, 24)
        .sensoryFeedback(.impact(weight: .light), trigger: isPlaying)
    }
}

private extension View {
    @ViewBuilder
    func glassTransportBackground() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .capsule)
                .environment(\.colorScheme, .dark)
        } else {
            self.background(.ultraThinMaterial, in: .capsule)
                .environment(\.colorScheme, .dark)
        }
    }
}
