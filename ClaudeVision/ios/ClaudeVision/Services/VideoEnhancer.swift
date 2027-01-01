import Foundation
import UIKit
import CoreImage
import Metal
import Vision
import AVFoundation
import Photos

/// GPU-accelerated (Metal + CoreImage) frame enhancer, digital stabilizer,
/// orientation formatter (Portrait 9:16 / Landscape 16:9), and 3K/4K upscaler.
final class VideoEnhancer {
    private let context: CIContext
    private var previousSmallImage: CIImage?
    private var smoothedOffset: CGPoint = .zero

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            self.context = CIContext(
                mtlDevice: device,
                options: [
                    .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                    .cacheIntermediates: false
                ]
            )
        } else {
            self.context = CIContext()
        }
    }

    func resetStabilizer() {
        previousSmallImage = nil
        smoothedOffset = .zero
    }

    /// Processes a UIImage for live preview (fast path, native resolution).
    func enhanceForPreview(_ image: UIImage, config: ClaudeConfig) -> UIImage {
        guard let ciInput = CIImage(image: image) else { return image }
        let processed = processCIImage(ciInput, config: config, targetSize: nil)
        guard let cgImage = context.createCGImage(processed, from: processed.extent) else {
            return image
        }
        return UIImage(cgImage: cgImage)
    }

    /// Processes a UIImage into a CVPixelBuffer at the configured 3K/4K/Native target size.
    func enhanceToPixelBuffer(
        _ image: UIImage,
        config: ClaudeConfig,
        pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        guard let ciInput = CIImage(image: image) else { return nil }
        let dims = config.videoResolution.dimensions(for: config.shootOrientation)
        let targetSize = CGSize(width: dims.width, height: dims.height)
        let processed = processCIImage(ciInput, config: config, targetSize: targetSize)

        var pixelBuffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                dims.width,
                dims.height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            )
        }

        guard let outputBuffer = pixelBuffer else { return nil }
        context.render(
            processed,
            to: outputBuffer,
            bounds: CGRect(origin: .zero, size: targetSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return outputBuffer
    }

    // MARK: - Core Pipeline

    private func processCIImage(
        _ input: CIImage,
        config: ClaudeConfig,
        targetSize: CGSize?
    ) -> CIImage {
        var image = normalizeOrigin(input)

        // 1. Digital Stabilization (Vision frame registration + overscan crop)
        if config.stabilizationMode != .off {
            image = applyStabilization(image, mode: config.stabilizationMode)
        }

        // 2. Orientation Framing (Portrait 9:16 vs Landscape 16:9)
        image = applyOrientationCrop(image, orientation: config.shootOrientation)

        // 3. Night De-Grain & Sharpness
        if config.deGrainPreset != .off {
            image = applyDeGrainAndEnhance(image, config: config)
        }

        // 4. High-quality Lanczos Upscale (for 3K / 4K recording)
        if let targetSize {
            image = scaleToExactSize(image, targetSize: targetSize)
        }

        return normalizeOrigin(image)
    }

    private func normalizeOrigin(_ image: CIImage) -> CIImage {
        let ext = image.extent
        if ext.origin.x == 0 && ext.origin.y == 0 {
            return image
        }
        return image.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
    }

    private func applyStabilization(_ image: CIImage, mode: StabilizationMode) -> CIImage {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }

        // Downscale to ~240px wide for fast Vision translation estimation
        let downScale = 240.0 / ext.width
        let small = image.transformed(by: CGAffineTransform(scaleX: downScale, y: downScale))

        defer { previousSmallImage = small }

        guard let prev = previousSmallImage else {
            return image
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCIImage: small)
        let handler = VNImageRequestHandler(ciImage: prev, options: [:])
        do {
            try handler.perform([request])
            if let obs = request.results?.first as? VNImageTranslationAlignmentObservation {
                let dx = obs.alignmentTransform.tx / downScale
                let dy = obs.alignmentTransform.ty / downScale

                let alpha: CGFloat = (mode == .cinema) ? 0.18 : 0.35
                smoothedOffset.x = smoothedOffset.x * (1.0 - alpha) + dx * alpha
                smoothedOffset.y = smoothedOffset.y * (1.0 - alpha) + dy * alpha

                // Clamp shift to 5% of frame to prevent edge exposure
                let maxShiftX = ext.width * 0.05
                let maxShiftY = ext.height * 0.05
                let clampedX = max(-maxShiftX, min(maxShiftX, smoothedOffset.x))
                let clampedY = max(-maxShiftY, min(maxShiftY, smoothedOffset.y))

                // Apply overscan (1.12x) + counter-translation, then crop back to original extent
                let overscan: CGFloat = 1.12
                let centerX = ext.midX
                let centerY = ext.midY
                let transform = CGAffineTransform(translationX: centerX + clampedX, y: centerY + clampedY)
                    .scaledBy(x: overscan, y: overscan)
                    .translatedBy(x: -centerX, y: -centerY)

                let stabilized = image.transformed(by: transform).cropped(to: ext)
                return normalizeOrigin(stabilized)
            }
        } catch {
            // Fall through with unstabilized frame on transient Vision error
        }

        return image
    }

    private func applyOrientationCrop(_ image: CIImage, orientation: ShootOrientation) -> CIImage {
        if orientation == .fullWide {
            return image
        }
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }

        let targetAspect: CGFloat = (orientation == .portrait) ? (9.0 / 16.0) : (16.0 / 9.0)
        let currentAspect = ext.width / ext.height

        if abs(currentAspect - targetAspect) < 0.02 {
            return image
        }

        let cropRect: CGRect
        if currentAspect > targetAspect {
            // Too wide -> crop width
            let newWidth = ext.height * targetAspect
            let xOffset = (ext.width - newWidth) * 0.5
            cropRect = CGRect(x: ext.origin.x + xOffset, y: ext.origin.y, width: newWidth, height: ext.height)
        } else {
            // Too tall -> crop height (center)
            let newHeight = ext.width / targetAspect
            let yOffset = (ext.height - newHeight) * 0.5
            cropRect = CGRect(x: ext.origin.x, y: ext.origin.y + yOffset, width: ext.width, height: newHeight)
        }

        return normalizeOrigin(image.cropped(to: cropRect))
    }

    private func applyDeGrainAndEnhance(_ image: CIImage, config: ClaudeConfig) -> CIImage {
        var current = image

        let presetMultiplier: Double
        switch config.deGrainPreset {
        case .off: presetMultiplier = 0.0
        case .natural: presetMultiplier = 0.55
        case .nightDeGrain: presetMultiplier = 1.0
        case .proClean: presetMultiplier = 1.4
        }

        let noiseLevel = min(0.10, max(0.005, 0.015 + config.deGrainStrength * 0.045 * presetMultiplier))
        let nrSharpness = min(1.0, 0.35 + config.sharpnessBoost * 0.50)

        // 1. Noise reduction (kills low-light sensor grain)
        if let nr = CIFilter(name: "CINoiseReduction") {
            nr.setValue(current, forKey: kCIInputImageKey)
            nr.setValue(noiseLevel, forKey: "inputNoiseLevel")
            nr.setValue(nrSharpness, forKey: kCIInputSharpnessKey)
            if let out = nr.outputImage {
                current = out
            }
        }

        // 2. Low-light exposure & contrast/saturation lift
        if config.lowLightBoost > 0.01 {
            if let exposure = CIFilter(name: "CIExposureAdjust") {
                exposure.setValue(current, forKey: kCIInputImageKey)
                exposure.setValue(config.lowLightBoost * 0.40, forKey: kCIInputEVKey)
                if let out = exposure.outputImage {
                    current = out
                }
            }
            if let color = CIFilter(name: "CIColorControls") {
                color.setValue(current, forKey: kCIInputImageKey)
                color.setValue(1.0 + config.lowLightBoost * 0.08, forKey: kCIInputContrastKey)
                color.setValue(1.0 + config.lowLightBoost * 0.12, forKey: kCIInputSaturationKey)
                if let out = color.outputImage {
                    current = out
                }
            }
        }

        // 3. Luminance sharpening to restore crisp edges after denoising
        if config.sharpnessBoost > 0.01 {
            if let sharpen = CIFilter(name: "CISharpenLuminance") {
                sharpen.setValue(current, forKey: kCIInputImageKey)
                sharpen.setValue(0.20 + config.sharpnessBoost * 0.75, forKey: kCIInputSharpnessKey)
                if let out = sharpen.outputImage {
                    current = out
                }
            }
        }

        return current.cropped(to: image.extent)
    }

    private func scaleToExactSize(_ image: CIImage, targetSize: CGSize) -> CIImage {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }

        let scaleY = targetSize.height / ext.height
        let scaleX = targetSize.width / ext.width

        if abs(scaleX - 1.0) < 0.01 && abs(scaleY - 1.0) < 0.01 {
            return image
        }

        if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(image, forKey: kCIInputImageKey)
            lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
            lanczos.setValue(scaleX / scaleY, forKey: kCIInputAspectRatioKey)
            if let out = lanczos.outputImage {
                return normalizeOrigin(out).cropped(to: CGRect(origin: .zero, size: targetSize))
            }
        }

        return normalizeOrigin(
            image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        ).cropped(to: CGRect(origin: .zero, size: targetSize))
    }
}

/// Records enhanced 3K/4K/Native frames to an MP4 (HEVC) file and saves it to the iPhone Photo Library.
final class VideoRecorder {
    private let queue = DispatchQueue(label: "com.claudevision.videorecorder")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var startTime: CFTimeInterval?
    private var isWriting = false

    func start(config: ClaudeConfig) throws {
        let dims = config.videoResolution.dimensions(for: config.shootOrientation)
        let fileName = "VisionClaude_\(Int(Date().timeIntervalSince1970)).mp4"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let bitrate: Int
        switch config.videoResolution {
        case .native: bitrate = 12_000_000
        case .uhd3k: bitrate = 22_000_000
        case .uhd4k: bitrate = 32_000_000
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: dims.width,
            AVVideoHeightKey: dims.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true

        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: dims.width,
            kCVPixelBufferHeightKey as String: dims.height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttrs
        )

        guard writer.canAdd(input) else {
            throw NSError(domain: "VideoRecorder", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video writer input"])
        }
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        queue.sync {
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            self.outputURL = url
            self.startTime = nil
            self.isWriting = true
        }
    }

    func append(image: UIImage, enhancer: VideoEnhancer, config: ClaudeConfig) {
        queue.async { [weak self] in
            guard let self, self.isWriting,
                  let input = self.input,
                  let adaptor = self.adaptor,
                  input.isReadyForMoreMediaData else { return }

            let now = CACurrentMediaTime()
            if self.startTime == nil {
                self.startTime = now
            }
            let elapsed = now - (self.startTime ?? now)
            let pts = CMTime(seconds: elapsed, preferredTimescale: 600)

            if let buffer = enhancer.enhanceToPixelBuffer(
                image,
                config: config,
                pool: adaptor.pixelBufferPool
            ) {
                adaptor.append(buffer, withPresentationTime: pts)
            }
        }
    }

    func stopAndSave(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, self.isWriting,
                  let writer = self.writer,
                  let input = self.input,
                  let url = self.outputURL else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "VideoRecorder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Recorder not active"])))
                }
                return
            }

            self.isWriting = false
            input.markAsFinished()
            writer.finishWriting {
                self.writer = nil
                self.input = nil
                self.adaptor = nil
                self.startTime = nil

                if writer.status == .failed, let err = writer.error {
                    DispatchQueue.main.async { completion(.failure(err)) }
                    return
                }

                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    guard status == .authorized || status == .limited else {
                        DispatchQueue.main.async {
                            completion(.failure(NSError(domain: "VideoRecorder", code: -3, userInfo: [NSLocalizedDescriptionKey: "Photo Library permission denied"])))
                        }
                        return
                    }

                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                    }) { success, error in
                        try? FileManager.default.removeItem(at: url)
                        DispatchQueue.main.async {
                            if success {
                                completion(.success(()))
                            } else {
                                completion(.failure(error ?? NSError(domain: "VideoRecorder", code: -4, userInfo: [NSLocalizedDescriptionKey: "Failed to save video"])))
                            }
                        }
                    }
                }
            }
        }
    }
}
