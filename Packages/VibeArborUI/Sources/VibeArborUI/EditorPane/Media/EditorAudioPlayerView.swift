import AVFoundation
import Observation
import SwiftUI
import VibeArborContracts
import VibeArborCore

@MainActor
enum MediaAudioSessionHelper {
    static func activateIfNeeded(_ didActivate: inout Bool) {
        guard !didActivate else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            didActivate = true
        } catch {
            didActivate = false
        }
    }

    static func deactivateIfActivated(_ didActivate: inout Bool) {
        guard didActivate else { return }
        didActivate = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Native `AVFoundation` audio player with play/pause, ±10s skip, timeline scrubber,
/// playback rate menu, mute toggle, async playability probe, and Quick Look fallback.
public struct EditorAudioPlayerView: View {
    private let filePath: String
    private let fileRevision: Int
    private let fileSizeBytes: Int64?
    private let onMetadataChanged: (String?) -> Void
    private let onOpenQuickLook: (() -> Void)?

    @State private var controller = AudioPlayerController()
    @State private var isScrubbing: Bool = false
    @State private var scrubbingTime: Double = 0

    public init(
        filePath: String,
        fileRevision: Int = 0,
        fileSizeBytes: Int64? = nil,
        onMetadataChanged: @escaping (String?) -> Void = { _ in },
        onOpenQuickLook: (() -> Void)? = nil
    ) {
        self.filePath = filePath
        self.fileRevision = fileRevision
        self.fileSizeBytes = fileSizeBytes
        self.onMetadataChanged = onMetadataChanged
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    private var formatLabel: String {
        EditorMediaClassifier.formatDisplayLabel(for: filePath, kind: .audio)
    }

    private var displayedTime: Double {
        isScrubbing ? scrubbingTime : controller.currentTime
    }

    public var body: some View {
        Group {
            switch controller.loadState {
            case .loading:
                ProgressView("Loading audio…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .ready:
                playerCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .unsupported(reason):
                MediaUnsupportedFallbackCard(
                    systemImage: "waveform.badge.exclamationmark",
                    title: "Audio Format Unsupported",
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

    private var playerCard: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.pink.opacity(0.22), Color.purple.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 112, height: 112)

                Image(systemName: controller.isPlaying ? "waveform" : "music.note")
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(.pink)
                    .symbolEffect(.variableColor.iterative, isActive: controller.isPlaying)
            }

            VStack(spacing: 4) {
                Text(fileName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text(formatLabel)
                        .font(.caption.weight(.semibold).monospaced())
                    if let fileSizeBytes {
                        Text("•")
                        Text(EditorMediaClassifier.formatByteSize(fileSizeBytes))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: {
                            min(max(0, displayedTime), max(0.01, controller.duration))
                        },
                        set: { newValue in
                            scrubbingTime = newValue
                        }
                    ),
                    in: 0...max(0.01, controller.duration),
                    onEditingChanged: { editing in
                        if editing {
                            scrubbingTime = controller.currentTime
                            isScrubbing = true
                        } else {
                            controller.seek(to: scrubbingTime)
                            isScrubbing = false
                        }
                    }
                )
                .disabled(controller.duration <= 0)

                HStack {
                    Text(MediaDurationFormatter.formatTimestamp(seconds: displayedTime))
                    Spacer()
                    Text(MediaDurationFormatter.formatTimestamp(seconds: controller.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 20) {
                Menu {
                    ForEach([0.5, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button {
                            controller.setRate(Float(rate))
                        } label: {
                            HStack {
                                Text(Self.rateLabel(Float(rate)))
                                if abs(controller.playbackRate - Float(rate)) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(Self.rateLabel(controller.playbackRate))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        )
                }
                .accessibilityLabel("Playback Speed")

                Button {
                    controller.skip(by: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip Backward 10 Seconds")

                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(VibeArborAccessibilityID.Editor.audioPlayPauseButton)
                .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                Button {
                    controller.skip(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip Forward 10 Seconds")

                Button {
                    controller.toggleMute()
                } label: {
                    Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.callout)
                        .frame(width: 40, height: 40)
                        .foregroundStyle(controller.isMuted ? .orange : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.isMuted ? "Unmute" : "Mute")
            }
        }
        .padding(24)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
        .padding(24)
    }

    private static func rateLabel(_ rate: Float) -> String {
        if abs(rate - 1.0) < 0.01 { return "1x" }
        if abs(rate - 0.5) < 0.01 { return "0.5x" }
        if abs(rate - 1.25) < 0.01 { return "1.25x" }
        if abs(rate - 1.5) < 0.01 { return "1.5x" }
        if abs(rate - 2.0) < 0.01 { return "2x" }
        return String(format: "%.2gx", rate)
    }
}

@MainActor
@Observable
private final class AudioPlayerController {
    enum LoadState: Equatable {
        case loading
        case ready
        case unsupported(String)
    }

    var loadState: LoadState = .loading
    var isPlaying: Bool = false
    var currentTime: Double = 0
    var duration: Double = 0
    var playbackRate: Float = 1.0
    var isMuted: Bool = false

    private var player: AVPlayer?
    private var timeObserverToken: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var didActivateAudioSession: Bool = false
    private var loadGeneration: Int = 0

    func load(filePath: String, onMetadata: @escaping (String?) -> Void) async {
        teardown()
        loadGeneration &+= 1
        let generation = loadGeneration
        loadState = .loading
        currentTime = 0
        duration = 0
        isPlaying = false

        guard FileManager.default.fileExists(atPath: filePath) else {
            loadState = .unsupported("This audio file could not be found on disk.")
            onMetadata(nil)
            return
        }

        let url = URL(fileURLWithPath: filePath)
        let asset = AVURLAsset(url: url)

        do {
            let playable = try await asset.load(.isPlayable)
            guard !Task.isCancelled, generation == loadGeneration else { return }

            guard playable else {
                loadState = .unsupported("This audio format cannot be played directly. Open it with Quick Look.")
                onMetadata(nil)
                return
            }

            let loadedDuration = try? await asset.load(.duration)
            guard !Task.isCancelled, generation == loadGeneration else { return }

            let seconds = loadedDuration.map { CMTimeGetSeconds($0) } ?? 0
            let safeDuration = (seconds.isFinite && seconds > 0) ? seconds : 0
            duration = safeDuration
            onMetadata(MediaDurationFormatter.format(seconds: safeDuration))

            let item = AVPlayerItem(asset: asset)
            let avPlayer = AVPlayer(playerItem: item)
            avPlayer.isMuted = isMuted
            player = avPlayer

            itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
                let status = observedItem.status
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if status == .failed {
                        self.teardown()
                        self.loadState = .unsupported("This audio file could not be decoded for playback.")
                    }
                }
            }

            let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
            timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                let secs = CMTimeGetSeconds(time)
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if secs.isFinite {
                        self.currentTime = max(0, secs)
                    }
                }
            }

            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isPlaying = false
                    self.currentTime = 0
                    self.player?.seek(to: .zero)
                }
            }

            loadState = .ready
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            loadState = .unsupported("This audio format cannot be played directly. Open it with Quick Look.")
            onMetadata(nil)
        }
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            MediaAudioSessionHelper.activateIfNeeded(&didActivateAudioSession)
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
    }

    func skip(by delta: Double) {
        let target = min(max(0, currentTime + delta), max(0, duration))
        seek(to: target)
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = min(max(0, seconds), max(0, duration))
        currentTime = clamped
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player?.rate = rate
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
    }

    func teardown() {
        loadGeneration &+= 1
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let token = timeObserverToken, let player {
            player.removeTimeObserver(token)
        }
        timeObserverToken = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        MediaAudioSessionHelper.deactivateIfActivated(&didActivateAudioSession)
    }
}
