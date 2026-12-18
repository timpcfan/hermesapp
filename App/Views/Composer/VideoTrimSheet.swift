@preconcurrency import AVFoundation
import HermesKit
import SwiftUI

/// Pre-send local trim sheet for videos picked from Photos or Files (`docs/composer.md` §2).
///
/// Previews the video natively, lets the person adjust start/end visually with accurate times,
/// preview the selected interval, explicitly choose either the trimmed clip or the full video,
/// or cancel to skip the video without uploading.
struct VideoTrimSheet: View {
    let item: VideoTrimQueue.Item
    let positionLabel: String?
    let onAttach: (FileAttachment) -> Void
    let onSkip: () -> Void

    @State private var model: VideoTrimModel

    init(
        item: VideoTrimQueue.Item,
        positionLabel: String?,
        onAttach: @escaping (FileAttachment) -> Void,
        onSkip: @escaping () -> Void
    ) {
        self.item = item
        self.positionLabel = positionLabel
        self.onAttach = onAttach
        self.onSkip = onSkip
        _model = State(initialValue: VideoTrimModel(item: item))
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text("Trim Video"))
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) {
                            model.cancelAll()
                            onSkip()
                        }
                    }
                    if let positionLabel {
                        ToolbarItem(placement: .principal) {
                            VStack(spacing: 1) {
                                Text("Trim Video")
                                    .font(.headline)
                                Text(positionLabel)
                                    .font(.caption)
                                    .foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 540, idealHeight: 600)
        #endif
        .interactiveDismissDisabled(model.isExporting)
        .task {
            await model.load()
        }
        .onDisappear {
            model.tearDown()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading video…")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)

        case .ready(let metadata):
            readyContent(metadata: metadata)

        case .untrimmable(let fileSize, let canSendFull, let reason):
            untrimmableContent(fileSize: fileSize, canSendFull: canSendFull, reason: reason)

        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "video.slash")
                    .font(.system(size: 32))
                    .foregroundStyle(Theme.secondaryText)
                Text(message)
                    .font(.body)
                    .foregroundStyle(Theme.primaryText)
                    .multilineTextAlignment(.center)
                Button("Skip Video", role: .cancel) {
                    model.cancelAll()
                    onSkip()
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    private func readyContent(metadata: VideoMetadata) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 16) {
                    previewStage(metadata: metadata)
                    playbackAndMetadataRow(metadata: metadata)
                    VideoTrimTimeline(
                        range: model.range,
                        playhead: model.playhead,
                        thumbnails: model.thumbnails,
                        isDisabled: model.isExporting,
                        onStartChange: { model.updateStart($0) },
                        onEndChange: { model.updateEnd($0) },
                        onPlayheadScrub: { model.scrubPlayhead($0) }
                    )
                    timeReadoutRow
                    if metadata.fileSize > Int64(FileUpload.appLimit), model.inlineError == nil {
                        noticeBanner(
                            text: "Original is \(VideoTrimRange.formatSize(metadata.fileSize, limitBytes: Int64(FileUpload.appLimit))) (20 MB limit). Trim a shorter clip to send.",
                            isWarning: true
                        )
                    }
                    if model.isExporting {
                        exportProgressView
                    }
                    if let error = model.inlineError {
                        noticeBanner(text: error, isWarning: false)
                    }
                }
                .padding(16)
            }
            Divider().overlay(Theme.hairline)
            actionBar(canTrim: true, canUseFull: true)
        }
    }

    private func untrimmableContent(fileSize: Int64, canSendFull: Bool, reason: String) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                Image(systemName: "film")
                    .font(.system(size: 34))
                    .foregroundStyle(Theme.secondaryText)
                Text(item.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(VideoTrimRange.formatSize(fileSize, limitBytes: Int64(FileUpload.appLimit)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                noticeBanner(text: reason, isWarning: canSendFull)
                if let error = model.inlineError {
                    noticeBanner(text: error, isWarning: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
            Divider().overlay(Theme.hairline)
            actionBar(canTrim: false, canUseFull: canSendFull)
        }
    }

    private func previewStage(metadata: VideoMetadata) -> some View {
        ZStack {
            Color.black
            SystemPlayer(player: model.player, controls: false)
                .aspectRatio(metadata.displaySize, contentMode: .fit)
                .accessibilityLabel("Video preview for \(item.displayName)")
            if !model.isPlaying && !model.isExporting {
                Button {
                    model.togglePlayback()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play selected clip")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 200, maxHeight: 300)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.hairline)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !model.isExporting else { return }
            model.togglePlayback()
        }
    }

    private func playbackAndMetadataRow(metadata: VideoMetadata) -> some View {
        HStack(spacing: 10) {
            Button {
                model.togglePlayback()
            } label: {
                Label(
                    model.isPlaying ? "Pause" : "Preview Clip",
                    systemImage: model.isPlaying ? "pause.fill" : "play.fill"
                )
                .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(model.isExporting)
            .accessibilityHint("Plays only the selected trim interval.")

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(item.displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(VideoTrimRange.formatTime(model.playhead))
                        .monospacedDigit()
                    Text("·")
                    Text(VideoTrimRange.formatSize(metadata.fileSize, limitBytes: Int64(FileUpload.appLimit)))
                        .monospacedDigit()
                        .foregroundStyle(metadata.fileSize > Int64(FileUpload.appLimit) ? .orange : Theme.secondaryText)
                    if !metadata.hasAudio {
                        Text("·")
                        Text("No audio")
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
            }
        }
    }

    private var timeReadoutRow: some View {
        HStack(spacing: 12) {
            timeCell(label: "Start", value: VideoTrimRange.formatTime(model.range.start), alignment: .leading)
            timeCell(label: "Selected", value: VideoTrimRange.formatTime(model.range.duration), alignment: .center)
            timeCell(label: "End", value: VideoTrimRange.formatTime(model.range.end), alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.hairline)
        )
    }

    private func timeCell(label: String, value: String, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.primaryText)
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .accessibilityElement(children: .combine)
    }

    private var exportProgressView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Trimming clip…")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(Int((model.exportProgress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }
            ProgressView(value: model.exportProgress, total: 1.0)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.hairline)
        )
    }

    private func noticeBanner(text: String, isWarning: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isWarning ? .orange : Theme.danger)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(Theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            (isWarning ? Color.orange.opacity(0.12) : Theme.dangerTint),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isWarning ? Color.orange.opacity(0.35) : Theme.dangerBorder)
        )
    }

    private func actionBar(canTrim: Bool, canUseFull: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                fullVideoButton(enabled: canUseFull)
                if canTrim {
                    useClipButton
                }
            }
            VStack(spacing: 8) {
                if canTrim {
                    useClipButton
                }
                fullVideoButton(enabled: canUseFull)
            }
        }
        .padding(16)
    }

    private func fullVideoButton(enabled: Bool) -> some View {
        Button {
            model.confirm(choice: .fullVideo, onComplete: onAttach)
        } label: {
            Text("Use Full Video")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(model.isExporting || !enabled)
        .accessibilityIdentifier("videoTrim.useFullVideo")
    }

    private var useClipButton: some View {
        Button {
            model.confirm(choice: .clip(model.range), onComplete: onAttach)
        } label: {
            Text("Use Clip")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(model.isExporting)
        .accessibilityIdentifier("videoTrim.useClip")
    }
}

// MARK: - Visual timeline scrubber

private struct VideoTrimTimeline: View {
    let range: VideoTrimRange
    let playhead: TimeInterval
    let thumbnails: [CGImage]
    let isDisabled: Bool
    let onStartChange: (TimeInterval) -> Void
    let onEndChange: (TimeInterval) -> Void
    let onPlayheadScrub: (TimeInterval) -> Void

    @State private var startDragOrigin: TimeInterval?
    @State private var endDragOrigin: TimeInterval?

    private let handleWidth: CGFloat = 18
    private let trackHeight: CGFloat = 54

    var body: some View {
        GeometryReader { geometry in
            let totalWidth = max(1, geometry.size.width)
            let usableWidth = max(1, totalWidth - handleWidth * 2)
            let totalDuration = max(range.totalDuration, 0.001)
            let startX = handleWidth + CGFloat(range.start / totalDuration) * usableWidth
            let endX = handleWidth + CGFloat(range.end / totalDuration) * usableWidth
            let playheadX = handleWidth + CGFloat(range.clampedPlayhead(playhead) / totalDuration) * usableWidth

            ZStack(alignment: .leading) {
                filmstrip(width: totalWidth)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard !isDisabled else { return }
                                let fraction = (value.location.x - handleWidth) / usableWidth
                                onPlayheadScrub(Double(fraction) * totalDuration)
                            }
                    )

                // Dimmed regions outside the active trim interval.
                Rectangle()
                    .fill(Color.black.opacity(0.55))
                    .frame(width: max(0, startX - handleWidth), height: trackHeight)
                    .offset(x: handleWidth)
                    .allowsHitTesting(false)

                Rectangle()
                    .fill(Color.black.opacity(0.55))
                    .frame(width: max(0, totalWidth - handleWidth - endX), height: trackHeight)
                    .offset(x: endX)
                    .allowsHitTesting(false)

                // Active trim frame borders.
                Path { path in
                    path.move(to: CGPoint(x: startX, y: 2))
                    path.addLine(to: CGPoint(x: endX, y: 2))
                    path.move(to: CGPoint(x: startX, y: trackHeight - 2))
                    path.addLine(to: CGPoint(x: endX, y: trackHeight - 2))
                }
                .stroke(Color.accentColor, lineWidth: 4)
                .allowsHitTesting(false)

                // Playhead indicator inside the selected range.
                Capsule()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)
                    .frame(width: 3, height: trackHeight + 6)
                    .offset(x: playheadX - 1.5)
                    .allowsHitTesting(false)

                // Start handle.
                trimHandle(isLeading: true)
                    .frame(width: handleWidth, height: trackHeight)
                    .contentShape(Rectangle().inset(by: -12))
                    .offset(x: startX - handleWidth)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard !isDisabled else { return }
                                let origin = startDragOrigin ?? range.start
                                if startDragOrigin == nil { startDragOrigin = origin }
                                let deltaSeconds = Double(value.translation.width / usableWidth) * totalDuration
                                onStartChange(origin + deltaSeconds)
                            }
                            .onEnded { _ in
                                startDragOrigin = nil
                            }
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Trim start")
                    .accessibilityValue(VideoTrimRange.formatTime(range.start))
                    .accessibilityAdjustableAction { direction in
                        guard !isDisabled else { return }
                        let step = max(0.1, min(0.5, totalDuration / 20))
                        switch direction {
                        case .increment: onStartChange(range.start + step)
                        case .decrement: onStartChange(range.start - step)
                        @unknown default: break
                        }
                    }

                // End handle.
                trimHandle(isLeading: false)
                    .frame(width: handleWidth, height: trackHeight)
                    .contentShape(Rectangle().inset(by: -12))
                    .offset(x: endX)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard !isDisabled else { return }
                                let origin = endDragOrigin ?? range.end
                                if endDragOrigin == nil { endDragOrigin = origin }
                                let deltaSeconds = Double(value.translation.width / usableWidth) * totalDuration
                                onEndChange(origin + deltaSeconds)
                            }
                            .onEnded { _ in
                                endDragOrigin = nil
                            }
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Trim end")
                    .accessibilityValue(VideoTrimRange.formatTime(range.end))
                    .accessibilityAdjustableAction { direction in
                        guard !isDisabled else { return }
                        let step = max(0.1, min(0.5, totalDuration / 20))
                        switch direction {
                        case .increment: onEndChange(range.end + step)
                        case .decrement: onEndChange(range.end - step)
                        @unknown default: break
                        }
                    }
            }
            .frame(width: totalWidth, height: trackHeight)
        }
        .frame(height: trackHeight + 8)
    }

    private func filmstrip(width: CGFloat) -> some View {
        ZStack {
            Theme.surfaceRaised
            if !thumbnails.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    }
                }
            }
        }
        .frame(width: max(1, width - handleWidth * 2), height: trackHeight)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .offset(x: handleWidth)
    }

    private func trimHandle(isLeading: Bool) -> some View {
        let corners = UnevenRoundedRectangle(
            topLeadingRadius: isLeading ? 8 : 2,
            bottomLeadingRadius: isLeading ? 8 : 2,
            bottomTrailingRadius: isLeading ? 2 : 8,
            topTrailingRadius: isLeading ? 2 : 8,
            style: .continuous
        )
        return ZStack {
            corners.fill(Color.accentColor)
            Capsule()
                .fill(Color.white.opacity(0.9))
                .frame(width: 3, height: 18)
        }
    }
}

// MARK: - Playback & export controller

@Observable
final class VideoTrimModel {
    enum Phase: Equatable {
        case loading
        case ready(VideoMetadata)
        case untrimmable(fileSize: Int64, canSendFull: Bool, reason: String)
        case failed(String)
    }

    let item: VideoTrimQueue.Item
    let player = AVPlayer()

    var phase: Phase = .loading
    var range = VideoTrimRange(totalDuration: 0)
    var playhead: TimeInterval = 0
    var isPlaying = false
    var thumbnails: [CGImage] = []
    var isExporting = false
    var exportProgress: Double = 0
    var inlineError: String?

    private var generation = 0
    private var thumbnailTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?

    init(item: VideoTrimQueue.Item) {
        self.item = item
    }

    func load() async {
        generation += 1
        let activeGen = generation
        phase = .loading
        inlineError = nil

        do {
            let metadata = try await VideoTrimmer.inspect(url: item.sourceURL)
            guard !Task.isCancelled, activeGen == generation else { return }

            guard metadata.isPlayable, metadata.duration > 0 else {
                configureUntrimmable(fileSize: metadata.fileSize)
                return
            }

            range = VideoTrimRange(totalDuration: metadata.duration)
            playhead = 0
            configurePlayer(url: item.sourceURL)
            phase = .ready(metadata)
            startThumbnails(url: item.sourceURL, duration: metadata.duration, generation: activeGen)
        } catch {
            guard !Task.isCancelled, activeGen == generation else { return }
            let size = item.fileSize ?? 0
            if size > 0, FileUpload.videoExtension(for: item.displayName) != nil {
                configureUntrimmable(fileSize: size)
            } else {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func togglePlayback() {
        guard !isExporting else { return }
        if isPlaying {
            pause()
        } else {
            let start = range.playbackStartTime(from: playhead)
            playhead = start
            let target = CMTime(seconds: start, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isExporting else { return }
                    self.isPlaying = true
                    self.player.play()
                }
            }
        }
    }

    func updateStart(_ proposed: TimeInterval) {
        pause()
        inlineError = nil
        range.setStart(proposed)
        playhead = range.start
        seekPrecisely(to: range.start)
    }

    func updateEnd(_ proposed: TimeInterval) {
        pause()
        inlineError = nil
        range.setEnd(proposed)
        playhead = range.end
        seekPrecisely(to: range.end)
    }

    func scrubPlayhead(_ proposed: TimeInterval) {
        pause()
        playhead = range.clampedPlayhead(proposed)
        seekPrecisely(to: playhead)
    }

    func confirm(choice: VideoTrimChoice, onComplete: @escaping (FileAttachment) -> Void) {
        guard !isExporting else { return }
        pause()
        inlineError = nil
        isExporting = true
        exportProgress = 0
        let activeGen = generation
        let sourceURL = item.sourceURL
        let displayName = item.displayName

        let onProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.generation == activeGen, self.isExporting else { return }
                self.exportProgress = fraction
            }
        }

        exportTask?.cancel()
        exportTask = Task { [weak self] in
            do {
                let output = try await VideoTrimmer.export(
                    sourceURL: sourceURL,
                    displayName: displayName,
                    choice: choice,
                    limit: FileUpload.appLimit,
                    progress: onProgress
                )
                guard !Task.isCancelled, let self, self.generation == activeGen else { return }
                self.isExporting = false
                self.exportProgress = 1
                self.tearDown()
                onComplete(FileAttachment(name: output.filename, data: output.data))
            } catch is CancellationError {
                guard let self, self.generation == activeGen else { return }
                self.isExporting = false
            } catch let error as VideoTrimError {
                guard let self, self.generation == activeGen else { return }
                self.isExporting = false
                self.inlineError = error.localizedDescription
            } catch {
                guard let self, self.generation == activeGen else { return }
                self.isExporting = false
                self.inlineError = String(localized: "The video couldn't be prepared. Try again or shorten the clip.")
            }
        }
    }

    func cancelAll() {
        generation += 1
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        tearDown()
    }

    func tearDown() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        exportTask?.cancel()
        exportTask = nil
        pause()
        if let token = timeObserver {
            player.removeTimeObserver(token)
            timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Private

    private func configureUntrimmable(fileSize: Int64) {
        let supported = FileUpload.videoExtension(for: item.displayName) != nil
        if !supported {
            phase = .failed(FileAttachment.LoadError.unsupportedVideo(item.displayName).localizedDescription)
            return
        }
        let withinLimit = fileSize <= Int64(FileUpload.appLimit)
        let reason = withinLimit
            ? String(localized: "Preview and trimming aren't available for this video format. You can still attach the full video.")
            : String(localized: "This video format can't be trimmed on this device, and it exceeds the 20 MB limit.")
        phase = .untrimmable(fileSize: fileSize, canSendFull: withinLimit, reason: reason)
    }

    private func configurePlayer(url: URL) {
        tearDownPlayerObservers()
        let playerItem = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: playerItem)
        player.actionAtItemEnd = .pause

        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.handleTimeTick(time)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pause()
                self.playhead = self.range.end
            }
        }
    }

    private func tearDownPlayerObservers() {
        if let token = timeObserver {
            player.removeTimeObserver(token)
            timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func handleTimeTick(_ time: CMTime) {
        guard time.isNumeric else { return }
        let seconds = time.seconds
        if isPlaying {
            if seconds >= range.end - 0.02 {
                pause()
                playhead = range.end
                seekPrecisely(to: range.end)
            } else {
                playhead = range.clampedPlayhead(seconds)
            }
        }
    }

    private func pause() {
        isPlaying = false
        player.pause()
    }

    private func seekPrecisely(to seconds: TimeInterval) {
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func startThumbnails(url: URL, duration: TimeInterval, generation activeGen: Int) {
        thumbnailTask?.cancel()
        thumbnailTask = Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 160, height: 160)
            let count = 10
            var images: [CGImage] = []
            images.reserveCapacity(count)
            for index in 0..<count {
                if Task.isCancelled { return }
                let fraction = (Double(index) + 0.5) / Double(count)
                let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
                if let cgImage = try? await generator.image(at: time).image {
                    images.append(cgImage)
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.thumbnails = images
            }
        }
    }
}
