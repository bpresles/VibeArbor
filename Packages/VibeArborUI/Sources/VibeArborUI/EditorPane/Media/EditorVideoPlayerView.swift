import AVFoundation
import AVKit
import Observation
import SwiftUI
import UIKit

/// Native `AVKit.AVPlayerViewController` video viewer with async playability probing,
/// item failure fallback, Quick Look escape hatch, and deterministic resource teardown.
public struct EditorVideoPlayerView: View {
    private let filePath: String
    private let fileRevision: Int
    private let onMetadataChanged: (String?) -> Void
    private let onOpenQuickLook: (() -> Void)?

    @State private var controller = VideoPlayerController()

    public init(
        filePath: String,
        fileRevision: Int = 0,
        onMetadataChanged: @escaping (String?) -> Void = { _ in },
        onOpenQuickLook: (() -> Void)? = nil
    ) {
        self.filePath = filePath
        self.fileRevision = fileRevision
        self.onMetadataChanged = onMetadataChanged
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    public var body: some View {
        Group {
            switch controller.loadState {
            case .loading:
                ProgressView("Loading video…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .ready(player):
                NativeAVPlayerViewControllerRepresentable(
                    player: player,
                    onTeardownRequested: { dismantledPlayer in
                        controller.teardownIfCurrent(player: dismantledPlayer)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .unsupported(reason):
                MediaUnsupportedFallbackCard(
                    systemImage: "film.stack",
                    title: "Video Format Unsupported",
                    message: reason,
                    fileName: fileName,
                    onOpenQuickLook: onOpenQuickLook
                )
            }
        }
        .background(Color(.systemBackground))
        .task(id: "\(filePath)|\(fileRevision)") {
            await controller.load(filePath: filePath) { detail in
                onMetadataChanged(detail)
            }
        }
        .onDisappear {
            controller.teardown()
        }
    }
}

@MainActor
@Observable
private final class VideoPlayerController {
    enum LoadState {
        case loading
        case ready(AVPlayer)
        case unsupported(String)
    }

    var loadState: LoadState = .loading

    private var player: AVPlayer?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var didActivateAudioSession: Bool = false
    private var loadGeneration: Int = 0

    func load(filePath: String, onMetadata: @escaping (String?) -> Void) async {
        teardown()
        loadGeneration &+= 1
        let generation = loadGeneration
        loadState = .loading

        guard FileManager.default.fileExists(atPath: filePath) else {
            loadState = .unsupported("This video file could not be found on disk.")
            onMetadata(nil)
            return
        }

        let url = URL(fileURLWithPath: filePath)
        let asset = AVURLAsset(url: url)

        do {
            let playable = try await asset.load(.isPlayable)
            guard !Task.isCancelled, generation == loadGeneration else { return }

            guard playable else {
                loadState = .unsupported("This video codec cannot be played directly. Open it with Quick Look.")
                onMetadata(nil)
                return
            }

            let duration = try? await asset.load(.duration)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            let durationSeconds = duration.map { CMTimeGetSeconds($0) } ?? 0
            onMetadata(MediaDurationFormatter.format(seconds: durationSeconds))

            let item = AVPlayerItem(asset: asset)
            let avPlayer = AVPlayer(playerItem: item)
            player = avPlayer

            itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
                let status = observedItem.status
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if status == .failed {
                        self.teardown()
                        self.loadState = .unsupported("This video file could not be decoded for playback.")
                    }
                }
            }

            timeControlObservation = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
                let status = observedPlayer.timeControlStatus
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if status == .playing {
                        MediaAudioSessionHelper.activateIfNeeded(&self.didActivateAudioSession)
                    }
                }
            }

            loadState = .ready(avPlayer)
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            loadState = .unsupported("This video codec cannot be played directly. Open it with Quick Look.")
            onMetadata(nil)
        }
    }

    func teardownIfCurrent(player dismantledPlayer: AVPlayer) {
        guard player === dismantledPlayer else { return }
        teardown()
    }

    func teardown() {
        loadGeneration &+= 1
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        MediaAudioSessionHelper.deactivateIfActivated(&didActivateAudioSession)
    }
}

private struct NativeAVPlayerViewControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer
    let onTeardownRequested: @MainActor (AVPlayer) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTeardownRequested: onTeardownRequested)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = false
        vc.allowsPictureInPicturePlayback = false
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        context.coordinator.onTeardownRequested = onTeardownRequested
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        let dismantledPlayer = uiViewController.player
        dismantledPlayer?.pause()
        dismantledPlayer?.replaceCurrentItem(with: nil)
        uiViewController.player = nil
        if let dismantledPlayer {
            coordinator.onTeardownRequested(dismantledPlayer)
        }
    }

    @MainActor
    final class Coordinator {
        var onTeardownRequested: @MainActor (AVPlayer) -> Void

        init(onTeardownRequested: @escaping @MainActor (AVPlayer) -> Void) {
            self.onTeardownRequested = onTeardownRequested
        }
    }
}
