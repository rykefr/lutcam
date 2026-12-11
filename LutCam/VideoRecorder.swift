import AVFoundation
import CoreImage
import UIKit

// MARK: - Ajustes de vídeo

enum CaptureMode: String {
    case photo, video
}

enum VideoResolution: String, CaseIterable, Identifiable {
    case hd = "1080"
    case uhd = "4K"

    var id: String { rawValue }

    /// Lado largo × lado corto.
    var dimensions: (long: Int32, short: Int32) {
        self == .hd ? (1920, 1080) : (3840, 2160)
    }
}

enum VideoSettings {
    static let frameRates = [24, 25, 30, 60]

    static var savedResolution: VideoResolution {
        VideoResolution(rawValue: UserDefaults.standard.string(forKey: "videoResolution") ?? "") ?? .uhd
    }

    static var savedFPS: Int {
        let saved = UserDefaults.standard.integer(forKey: "videoFPS")
        return frameRates.contains(saved) ? saved : 30
    }
}

enum RecordingError: LocalizedError {
    case setup, failed

    var errorDescription: String? {
        switch self {
        case .setup: return "No se pudo empezar a grabar."
        case .failed: return "No se pudo guardar el vídeo."
        }
    }
}

// MARK: - Grabador

/// Escribe el vídeo con el LUT ya aplicado (HEVC, .mov) y el audio del micro.
/// Todo se llama desde la cola de vídeo de la cámara.
final class VideoRecorder {
    let url: URL
    let width: Int
    let height: Int

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private var sessionStarted = false
    private var finishing = false

    var failed: Bool { writer.status == .failed }

    init(width: Int, height: Int, fps: Int, transform: CGAffineTransform, audioSettings: [String: Any]?) throws {
        self.width = width
        self.height = height
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LutCam-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        // Calidad alta: ~37 Mbps en 4K a 30 fps, ~75 Mbps en 4K a 60 fps.
        let bitrate = max(14_000_000, Int(0.15 * Double(width * height * fps)))
        func settings(_ codec: AVVideoCodecType) -> [String: Any] {
            [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoExpectedSourceFrameRateKey: fps,
                    AVVideoMaxKeyFrameIntervalKey: fps,
                ],
            ]
        }
        var videoSettings = settings(.hevc)
        if !writer.canApply(outputSettings: videoSettings, forMediaType: .video) {
            videoSettings = settings(.h264)
        }
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        videoInput.transform = transform
        guard writer.canAdd(videoInput) else { throw RecordingError.setup }
        writer.add(videoInput)

        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])

        if let audioSettings, writer.canApply(outputSettings: audioSettings, forMediaType: .audio) {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            } else {
                audioInput = nil
            }
        } else {
            audioInput = nil
        }

        guard writer.startWriting() else { throw writer.error ?? RecordingError.setup }
    }

    /// Pinta el fotograma (ya con LUT) y lo añade al vídeo. Devuelve el fotograma pintado para enseñarlo en el visor.
    func appendVideo(_ image: CIImage, time: CMTime, context: CIContext) -> CVPixelBuffer? {
        guard !finishing, writer.status == .writing, let pool = adaptor.pixelBufferPool else { return nil }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return nil }

        let destination = CIRenderDestination(pixelBuffer: output)
        destination.colorSpace = colorSpace
        let frame = image.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        do {
            let task = try context.startTask(toRender: frame, to: destination)
            _ = try task.waitUntilCompleted()
        } catch {
            return nil
        }

        if !sessionStarted {
            writer.startSession(atSourceTime: time)
            sessionStarted = true
        }
        if videoInput.isReadyForMoreMediaData {
            adaptor.append(output, withPresentationTime: time)
        }
        return output
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard sessionStarted, !finishing, writer.status == .writing,
              let audioInput, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sample)
    }

    func finish(completion: @escaping (Result<URL, Error>) -> Void) {
        guard !finishing else { return }
        finishing = true
        guard sessionStarted, writer.status == .writing else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            completion(.failure(writer.error ?? RecordingError.failed))
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let url = self.url
        writer.finishWriting { [writer] in
            if writer.status == .completed {
                completion(.success(url))
            } else {
                try? FileManager.default.removeItem(at: url)
                completion(.failure(writer.error ?? RecordingError.failed))
            }
        }
    }

    /// Primer fotograma del vídeo, para la miniatura.
    static func thumbnail(for url: URL, completion: @escaping (UIImage?) -> Void) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
            completion(image.map { UIImage(cgImage: $0) })
        }
    }
}
