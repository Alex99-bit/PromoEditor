import AVFoundation
import AppKit
import Foundation
import QuartzCore

public enum VideoExporter {
    public static func render(
        clips: [TimelineClip],
        to outputURL: URL,
        musicURL: URL? = nil,
        musicVolume: Double = 0.35,
        transitionDuration: Double = 0,
        transitionStyle: String = "crossfade",
        vfx: VFXSettings = VFXSettings(),
        overwriteExistingFile: Bool = false
    ) async throws {
        let normalizedOutputURL = outputURL.standardizedFileURL
        let logoURL = vfx.logoPath.map { URL(fileURLWithPath: $0) }
        let sourceURLs = clips.map(\.url) + (musicURL.map { [$0] } ?? []) + (logoURL.map { [$0] } ?? [])
        guard !sourceURLs.contains(where: { $0.standardizedFileURL == normalizedOutputURL }) else {
            throw ExportError.outputIsSource
        }

        let composition = AVMutableComposition()
        let canvas = CGSize(width: 1080, height: 1920)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var segments: [VideoSegment] = []

        for clip in clips {
            let asset = AVURLAsset(url: clip.url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideoTrack = tracks.first else { continue }
            let naturalSize = try await sourceVideoTrack.load(.naturalSize)
            let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
            let start = CMTime(seconds: clip.trimStart, preferredTimescale: 600)
            let duration = CMTime(seconds: clip.selectedDuration, preferredTimescale: 600)
            guard CMTimeGetSeconds(duration) > 0.05 else { continue }

            let sourceRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            let normalized = preferredTransform.concatenating(
                CGAffineTransform(translationX: -sourceRect.minX, y: -sourceRect.minY)
            )
            let scale = max(canvas.width / max(sourceRect.width, 1), canvas.height / max(sourceRect.height, 1))
            let finalTransform = normalized
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(
                    translationX: (canvas.width - sourceRect.width * scale) / 2,
                    y: (canvas.height - sourceRect.height * scale) / 2
                ))

            segments.append(VideoSegment(
                asset: asset,
                sourceTrack: sourceVideoTrack,
                sourceRange: CMTimeRange(start: start, duration: duration),
                duration: duration,
                transform: finalTransform
            ))
        }

        guard !segments.isEmpty else { throw ExportError.noUsableVideo }

        let requestedTransition = max(0, min(transitionDuration, 1.0))
        let styleList = transitionStyles(from: transitionStyle)
        let shortestClip = segments.map { CMTimeGetSeconds($0.duration) }.min() ?? 0
        let overlap = segments.count > 1 && styleList.contains(where: { $0 != .none })
            ? CMTime(seconds: min(requestedTransition, shortestClip / 2), preferredTimescale: 600)
            : .zero
        let trackCount = CMTimeCompare(overlap, .zero) > 0 ? 2 : 1
        let videoTracks = try (0..<trackCount).map { _ -> AVMutableCompositionTrack in
            guard let track = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw ExportError.couldNotCreateTrack
            }
            return track
        }
        var startTimes: [CMTime] = []
        var endTimes: [CMTime] = []
        var cursor = CMTime.zero

        for (index, segment) in segments.enumerated() {
            let start = index == 0 ? CMTime.zero : CMTimeSubtract(cursor, overlap)
            let compositionTrack = videoTracks[index % videoTracks.count]
            try compositionTrack.insertTimeRange(segment.sourceRange, of: segment.sourceTrack, at: start)
            startTimes.append(start)
            cursor = CMTimeAdd(start, segment.duration)
            endTimes.append(cursor)
        }

        for index in segments.indices {
            let normalStart = index == 0 ? startTimes[index] : endTimes[index - 1]
            let normalEnd = index == segments.count - 1 ? endTimes[index] : startTimes[index + 1]
            if CMTimeCompare(normalEnd, normalStart) > 0 {
                instructions.append(makeVideoInstruction(
                    range: CMTimeRange(start: normalStart, end: normalEnd),
                    layers: [makeLayerInstruction(
                        for: segments[index],
                        compositionTrack: videoTracks[index % videoTracks.count],
                        at: startTimes[index]
                    )]
                ))
            }

            guard index < segments.count - 1, CMTimeCompare(overlap, .zero) > 0 else { continue }
            let transitionRange = CMTimeRange(start: startTimes[index + 1], end: endTimes[index])
            let outgoingLayer = makeLayerInstruction(
                for: segments[index],
                compositionTrack: videoTracks[index % videoTracks.count],
                at: startTimes[index]
            )
            let incomingLayer = makeLayerInstruction(
                for: segments[index + 1],
                compositionTrack: videoTracks[(index + 1) % videoTracks.count],
                at: startTimes[index + 1]
            )
            let outgoingBase = segments[index].transform
            let incomingBase = segments[index + 1].transform
            let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
            var style = styleList[index % styleList.count]
            if style == .none { style = .crossfade }

            switch style {
            case .crossfade, .none:
                // The incoming clip fades in on top of the outgoing one. Keeping the
                // outgoing layer fully opaque avoids the brightness dip caused by
                // fading both layers over the black background.
                incomingLayer.setOpacityRamp(
                    fromStartOpacity: 0,
                    toEndOpacity: 1,
                    timeRange: transitionRange
                )
            case .slideLeft, .slideRight:
                let direction: CGFloat = style == .slideLeft ? -1 : 1
                let outgoingTransform = outgoingBase.concatenating(
                    CGAffineTransform(translationX: direction * canvas.width, y: 0)
                )
                let incomingTransform = incomingBase.concatenating(
                    CGAffineTransform(translationX: -direction * canvas.width, y: 0)
                )
                outgoingLayer.setTransformRamp(
                    fromStart: outgoingBase,
                    toEnd: outgoingTransform,
                    timeRange: transitionRange
                )
                incomingLayer.setTransform(incomingTransform, at: startTimes[index + 1])
                incomingLayer.setTransformRamp(
                    fromStart: incomingTransform,
                    toEnd: incomingBase,
                    timeRange: transitionRange
                )
            case .zoom:
                let outgoingZoom = scaled(outgoingBase, by: 1.12, around: center)
                let incomingZoom = scaled(incomingBase, by: 0.9, around: center)
                outgoingLayer.setTransformRamp(
                    fromStart: outgoingBase,
                    toEnd: outgoingZoom,
                    timeRange: transitionRange
                )
                incomingLayer.setTransform(incomingZoom, at: startTimes[index + 1])
                incomingLayer.setTransformRamp(
                    fromStart: incomingZoom,
                    toEnd: incomingBase,
                    timeRange: transitionRange
                )
                incomingLayer.setOpacityRamp(
                    fromStartOpacity: 0,
                    toEndOpacity: 1,
                    timeRange: transitionRange
                )
            case .whip:
                let outgoingZoom = scaled(outgoingBase, by: 1.08, around: center)
                let outgoingWhip = outgoingZoom.concatenating(
                    CGAffineTransform(translationX: -canvas.width * 0.35, y: 0)
                )
                let incomingZoom = scaled(incomingBase, by: 1.06, around: center)
                let incomingWhip = incomingZoom.concatenating(
                    CGAffineTransform(translationX: canvas.width, y: 0)
                )
                outgoingLayer.setTransformRamp(
                    fromStart: outgoingBase,
                    toEnd: outgoingWhip,
                    timeRange: transitionRange
                )
                incomingLayer.setTransform(incomingWhip, at: startTimes[index + 1])
                incomingLayer.setTransformRamp(
                    fromStart: incomingWhip,
                    toEnd: incomingZoom,
                    timeRange: transitionRange
                )
            }

            instructions.append(makeVideoInstruction(
                range: transitionRange,
                layers: [incomingLayer, outgoingLayer]
            ))
        }

        let totalDuration = endTimes.last ?? .zero
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = canvas
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = instructions
        videoComposition.animationTool = try makeAnimationTool(
            settings: vfx,
            canvas: canvas,
            totalDuration: CMTimeGetSeconds(totalDuration)
        )

        var audioMix: AVMutableAudioMix?
        if let musicURL {
            let musicAsset = AVURLAsset(url: musicURL)
            guard let sourceMusicTrack = try await musicAsset.loadTracks(withMediaType: .audio).first else {
                throw ExportError.musicHasNoAudio
            }
            guard let musicCompositionTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw ExportError.couldNotCreateTrack
            }

            let musicDuration = try await musicAsset.load(.duration)
            let musicSeconds = CMTimeGetSeconds(musicDuration)
            let totalSeconds = CMTimeGetSeconds(totalDuration)
            guard musicSeconds.isFinite, musicSeconds > 0, totalSeconds.isFinite, totalSeconds > 0 else {
                throw ExportError.musicHasNoAudio
            }
            var destinationTime = CMTime.zero
            while CMTimeGetSeconds(destinationTime) < totalSeconds {
                let remainingSeconds = totalSeconds - CMTimeGetSeconds(destinationTime)
                let chunkSeconds = min(musicSeconds, remainingSeconds)
                let chunk = CMTime(seconds: chunkSeconds, preferredTimescale: 600)
                try musicCompositionTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: chunk),
                    of: sourceMusicTrack,
                    at: destinationTime
                )
                destinationTime = CMTimeAdd(destinationTime, chunk)
            }

            let parameters = AVMutableAudioMixInputParameters(track: musicCompositionTrack)
            let targetVolume = Float(max(0, min(musicVolume, 1)))
            let fadeSeconds = min(1.0, totalSeconds / 3)
            let fadeDuration = CMTime(seconds: fadeSeconds, preferredTimescale: 600)
            parameters.setVolumeRamp(
                fromStartVolume: 0,
                toEndVolume: targetVolume,
                timeRange: CMTimeRange(start: .zero, duration: fadeDuration)
            )
            parameters.setVolumeRamp(
                fromStartVolume: targetVolume,
                toEndVolume: 0,
                timeRange: CMTimeRange(start: CMTimeSubtract(cursor, fadeDuration), duration: fadeDuration)
            )
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            audioMix = mix
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            guard overwriteExistingFile else { throw ExportError.outputAlreadyExists }
            try FileManager.default.removeItem(at: outputURL)
        }
        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw ExportError.couldNotCreateExportSession
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        session.audioMix = audioMix
        session.shouldOptimizeForNetworkUse = true
        let sessionBox = ExportSessionBox(session)

        try await withCheckedThrowingContinuation { continuation in
            sessionBox.session.exportAsynchronously {
                if sessionBox.session.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: sessionBox.session.error ?? ExportError.exportFailed)
                }
            }
        }
    }

    private static func makeLayerInstruction(
        for segment: VideoSegment,
        compositionTrack: AVCompositionTrack,
        at startTime: CMTime
    ) -> AVMutableVideoCompositionLayerInstruction {
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
        layer.setTransform(segment.transform, at: startTime)
        return layer
    }

    private static func makeVideoInstruction(
        range: CMTimeRange,
        layers: [AVVideoCompositionLayerInstruction]
    ) -> AVMutableVideoCompositionInstruction {
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = range
        instruction.backgroundColor = NSColor.black.cgColor
        instruction.layerInstructions = layers
        return instruction
    }

    private static func scaled(
        _ transform: CGAffineTransform,
        by factor: CGFloat,
        around center: CGPoint
    ) -> CGAffineTransform {
        let aboutCenter = CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(CGAffineTransform(scaleX: factor, y: factor))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
        return transform.concatenating(aboutCenter)
    }

    private static func transitionStyles(from value: String) -> [TransitionStyle] {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "auto" || normalized.isEmpty {
            return [.slideLeft, .zoom, .whip, .crossfade, .slideRight, .zoom]
        }
        let styles = normalized
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .compactMap(TransitionStyle.init(rawValue:))
        return styles.isEmpty ? [.crossfade] : styles
    }

    private static func makeAnimationTool(
        settings: VFXSettings,
        canvas: CGSize,
        totalDuration: Double
    ) throws -> AVVideoCompositionCoreAnimationTool {
        let parentLayer = CALayer()
        parentLayer.bounds = CGRect(origin: .zero, size: canvas)
        parentLayer.position = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        parentLayer.isGeometryFlipped = true

        let videoLayer = CALayer()
        videoLayer.frame = parentLayer.bounds
        parentLayer.addSublayer(videoLayer)

        let usesEndCard = settings.logoAtEnd && settings.logoPath != nil
        if let logoPath = settings.logoPath {
            if usesEndCard {
                try makeEndCardLayers(
                    logoPath: logoPath,
                    settings: settings,
                    canvas: canvas,
                    totalDuration: totalDuration
                ).forEach(parentLayer.addSublayer)
            } else {
                let logoURL = URL(fileURLWithPath: logoPath)
                guard let image = NSImage(contentsOf: logoURL) else {
                    throw ExportError.logoUnavailable(logoURL.lastPathComponent)
                }
                var proposedRect = CGRect(origin: .zero, size: image.size)
                guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
                    throw ExportError.logoUnavailable(logoURL.lastPathComponent)
                }
                let logoLayer = CALayer()
                logoLayer.contents = cgImage
                logoLayer.contentsGravity = .resizeAspect
                logoLayer.frame = CGRect(x: 72, y: 96, width: 210, height: 126)
                logoLayer.opacity = 0.96
                parentLayer.addSublayer(logoLayer)
            }
        }

        let titleDuration = min(3.2, max(1.0, totalDuration * 0.18))
        if !settings.openingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try makeTitleLayers(
                text: settings.openingText,
                canvas: canvas,
                start: 0.15,
                duration: min(titleDuration, totalDuration)
            ).forEach(parentLayer.addSublayer)
        }
        if !usesEndCard, !settings.closingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let duration = min(titleDuration, totalDuration)
            try makeTitleLayers(
                text: settings.closingText,
                canvas: canvas,
                start: max(0, totalDuration - duration),
                duration: duration
            ).forEach(parentLayer.addSublayer)
        }

        return AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: parentLayer
        )
    }

    private static func makeTitleLayers(
        text: String,
        canvas: CGSize,
        start: Double,
        duration: Double
    ) throws -> [CALayer] {
        let cardFrame = CGRect(
            x: 84,
            y: canvas.height * 0.66,
            width: canvas.width - 168,
            height: 250
        )
        let card = CALayer()
        card.frame = cardFrame
        card.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        card.cornerRadius = 30
        card.borderWidth = 1
        card.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        card.shadowColor = NSColor.black.cgColor
        card.shadowOpacity = 0.28
        card.shadowRadius = 18
        card.shadowOffset = CGSize(width: 0, height: 8)

        let textSize = CGSize(width: cardFrame.width - 56, height: 100)
        guard let textImage = renderTitleImage(text, size: textSize) else {
            throw ExportError.titleRenderingFailed
        }
        let textLayer = CALayer()
        textLayer.frame = CGRect(
            x: cardFrame.minX + 28,
            y: cardFrame.minY + (cardFrame.height - textSize.height) / 2,
            width: textSize.width,
            height: textSize.height
        )
        textLayer.contents = textImage
        textLayer.contentsGravity = .resizeAspect

        card.opacity = 0
        textLayer.opacity = 0
        addTitleAnimation(to: card, start: start, duration: duration)
        addTitleAnimation(to: textLayer, start: start, duration: duration)
        return [card, textLayer]
    }

    private static func addTitleAnimation(to layer: CALayer, start: Double, duration: Double) {
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, 1, 1, 0]
        opacity.keyTimes = [0, 0.12, 0.88, 1]
        opacity.beginTime = AVCoreAnimationBeginTimeAtZero + start
        opacity.duration = duration
        opacity.fillMode = .both
        opacity.isRemovedOnCompletion = false
        layer.add(opacity, forKey: "promoEditorTitleOpacity")

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.96, 1.0, 1.0, 0.99]
        scale.keyTimes = [0, 0.18, 0.88, 1]
        scale.beginTime = AVCoreAnimationBeginTimeAtZero + start
        scale.duration = duration
        scale.fillMode = .both
        scale.isRemovedOnCompletion = false
        layer.add(scale, forKey: "promoEditorTitleScale")
    }

    private static let brandSage = NSColor(
        srgbRed: 61.0 / 255.0,
        green: 97.0 / 255.0,
        blue: 88.0 / 255.0,
        alpha: 1
    )
    private static let brandTerracotta = NSColor(
        srgbRed: 168.0 / 255.0,
        green: 81.0 / 255.0,
        blue: 61.0 / 255.0,
        alpha: 1
    )
    private static let brandLinen = NSColor(
        srgbRed: 247.0 / 255.0,
        green: 243.0 / 255.0,
        blue: 235.0 / 255.0,
        alpha: 1
    )
    private static let brandMist = NSColor(
        srgbRed: 220.0 / 255.0,
        green: 232.0 / 255.0,
        blue: 227.0 / 255.0,
        alpha: 1
    )

    private static func makeEndCardLayers(
        logoPath: String,
        settings: VFXSettings,
        canvas: CGSize,
        totalDuration: Double
    ) throws -> [CALayer] {
        let logoURL = URL(fileURLWithPath: logoPath)
        guard let image = NSImage(contentsOf: logoURL) else {
            throw ExportError.logoUnavailable(logoURL.lastPathComponent)
        }
        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            throw ExportError.logoUnavailable(logoURL.lastPathComponent)
        }

        let panelTop = canvas.height - 560
        let panel = CALayer()
        panel.frame = CGRect(x: 0, y: panelTop, width: canvas.width, height: 600)
        panel.backgroundColor = brandSage.cgColor
        panel.cornerRadius = 34
        panel.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        let accent = CALayer()
        accent.frame = CGRect(x: 0, y: panelTop, width: canvas.width, height: 6)
        accent.backgroundColor = brandTerracotta.cgColor

        let logoWidth: CGFloat = 460
        let logoHeight = logoWidth * 400.0 / 1200.0
        let logo = CALayer()
        logo.contents = cgImage
        logo.contentsGravity = .resizeAspect
        logo.frame = CGRect(
            x: (canvas.width - logoWidth) / 2,
            y: panelTop + 80,
            width: logoWidth,
            height: logoHeight
        )

        let tagline = settings.closingText.trimmingCharacters(in: .whitespacesAndNewlines)
        let taglineText = tagline.isEmpty ? "Cuidado en cada hilo." : tagline
        let taglineSize = CGSize(width: canvas.width - 160, height: 72)
        guard let taglineImage = renderTextImage(
            taglineText,
            size: taglineSize,
            font: NSFont(name: "AvenirNext-DemiBold", size: 46) ?? NSFont.boldSystemFont(ofSize: 46),
            color: brandLinen
        ) else {
            throw ExportError.titleRenderingFailed
        }
        let taglineLayer = CALayer()
        taglineLayer.contents = taglineImage
        taglineLayer.contentsGravity = .resizeAspect
        taglineLayer.frame = CGRect(
            x: 80,
            y: panelTop + 268,
            width: taglineSize.width,
            height: taglineSize.height
        )

        let descriptor = "Limpieza profesional de sofás, colchones, sillas y tapicería"
        let descriptorSize = CGSize(width: canvas.width - 200, height: 86)
        guard let descriptorImage = renderTextImage(
            descriptor,
            size: descriptorSize,
            font: NSFont(name: "AvenirNext-Regular", size: 25) ?? NSFont.systemFont(ofSize: 25),
            color: brandMist,
            lineSpacing: 4
        ) else {
            throw ExportError.titleRenderingFailed
        }
        let descriptorLayer = CALayer()
        descriptorLayer.contents = descriptorImage
        descriptorLayer.contentsGravity = .resizeAspect
        descriptorLayer.frame = CGRect(
            x: 100,
            y: panelTop + 356,
            width: descriptorSize.width,
            height: descriptorSize.height
        )

        let duration = min(max(settings.logoEndDuration, 1.2), max(1.2, totalDuration))
        let start = max(0, totalDuration - duration)
        let layers = [panel, accent, logo, taglineLayer, descriptorLayer]
        layers.forEach { addEndCardAnimation(to: $0, start: start, duration: duration) }
        return layers
    }

    private static func addEndCardAnimation(to layer: CALayer, start: Double, duration: Double) {
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, 1, 1]
        opacity.keyTimes = [0, 0.22, 1]
        opacity.beginTime = AVCoreAnimationBeginTimeAtZero + start
        opacity.duration = duration
        opacity.fillMode = .both
        opacity.isRemovedOnCompletion = false
        layer.opacity = 0
        layer.add(opacity, forKey: "promoEditorEndCardOpacity")

        let slide = CAKeyframeAnimation(keyPath: "transform.translation.y")
        slide.values = [70, 0, 0]
        slide.keyTimes = [0, 0.22, 1]
        slide.beginTime = AVCoreAnimationBeginTimeAtZero + start
        slide.duration = duration
        slide.fillMode = .both
        slide.isRemovedOnCompletion = false
        layer.add(slide, forKey: "promoEditorEndCardSlide")
    }

    private static func renderTextImage(
        _ text: String,
        size: CGSize,
        font: NSFont,
        color: NSColor,
        lineSpacing: CGFloat = 0
    ) -> CGImage? {
        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        NSColor.clear.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        let attributedText = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
        )
        attributedText.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.cgImage
    }

    private static func renderTitleImage(_ text: String, size: CGSize) -> CGImage? {
        renderTextImage(
            text,
            size: size,
            font: .boldSystemFont(ofSize: 64),
            color: .white
        )
    }
}

private struct VideoSegment {
    let asset: AVURLAsset
    let sourceTrack: AVAssetTrack
    let sourceRange: CMTimeRange
    let duration: CMTime
    let transform: CGAffineTransform
}

private enum TransitionStyle: String {
    case crossfade
    case slideLeft = "slideleft"
    case slideRight = "slideright"
    case zoom
    case whip
    case none
}

private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(_ session: AVAssetExportSession) {
        self.session = session
    }
}

private enum ExportError: LocalizedError {
    case couldNotCreateTrack
    case noUsableVideo
    case couldNotCreateExportSession
    case exportFailed
    case outputIsSource
    case outputAlreadyExists
    case musicHasNoAudio
    case logoUnavailable(String)
    case titleRenderingFailed

    var errorDescription: String? {
        switch self {
        case .couldNotCreateTrack: "No se pudo preparar la pista de video."
        case .noUsableVideo: "No hay tomas válidas para exportar."
        case .couldNotCreateExportSession: "No se pudo iniciar el exportador."
        case .exportFailed: "La exportación falló."
        case .outputIsSource: "El destino no puede ser uno de los videos originales."
        case .outputAlreadyExists: "El archivo de destino ya existe; elige otro nombre o confirma que quieres reemplazarlo."
        case .musicHasNoAudio: "El archivo de música no contiene una pista de audio válida."
        case let .logoUnavailable(name): "No se pudo cargar el logo \(name)."
        case .titleRenderingFailed: "No se pudo renderizar el texto del efecto visual."
        }
    }
}
