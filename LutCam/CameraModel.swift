import AVFoundation
import CoreImage
import Photos
import SwiftUI
import UIKit

struct ZoomStop: Identifiable, Hashable {
    let factor: CGFloat
    let label: String
    var id: CGFloat { factor }
}

final class CameraModel: NSObject, ObservableObject {
    // MARK: Estado visible en la interfaz
    @Published private(set) var luts: [LUT] = []
    @Published private(set) var lutIndex = 0
    @Published var intensity: Double = CameraModel.defaultIntensity {
        didSet { intensityChanged() }
    }
    @Published private(set) var zoomStops: [ZoomStop] = []
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var zoomLabel = "1"
    @Published private(set) var shutterFlash = false
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var savingCount = 0
    @Published private(set) var cameraDenied = false
    @Published var message: String?

    static let defaultIntensity = 0.4
    static let defaultLUTName = "Mad Max"

    var currentLUT: LUT? { luts.indices.contains(lutIndex) ? luts[lutIndex] : nil }

    // MARK: Cámara
    let renderer = PreviewRenderer()
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "lutcam.session")
    private let videoQueue = DispatchQueue(label: "lutcam.video", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let photoContext = CIContext()
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var wideFactor: CGFloat = 1
    private var configured = false          // solo en sessionQueue
    private var inFlight: [Int64: PhotoProcessor] = [:]  // solo en sessionQueue
    private var lutsRequested = false
    private var restoringIntensity = false

    // Copia del LUT/intensidad para los hilos de vídeo y foto.
    private let stateLock = NSLock()
    private var activeLUT: LUT?
    private var activeIntensity = Float(CameraModel.defaultIntensity)

    private func setActive(lut: LUT?, intensity: Float) {
        stateLock.lock()
        activeLUT = lut
        activeIntensity = intensity
        stateLock.unlock()
    }

    private func snapshot() -> (LUT?, Float) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (activeLUT, activeIntensity)
    }

    // MARK: Arranque

    func start() {
        loadLUTsIfNeeded()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.startSession() } else { self.cameraDenied = true }
                }
            }
        default:
            cameraDenied = true
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func startSession() {
        cameraDenied = false
        sessionQueue.async {
            if !self.configured { self.configureSession() }
            if self.configured, !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configureSession() {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera,
        ]
        guard let device = types.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: .back) }).first,
              let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async { self.message = "No se pudo abrir la cámara." }
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        if let connection = videoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90 // vista en vertical
        }
        session.commitConfiguration()

        photoOutput.maxPhotoQualityPrioritization = .quality
        if let biggest = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) {
            photoOutput.maxPhotoDimensions = biggest
        }
        if photoOutput.isResponsiveCaptureSupported {
            photoOutput.isResponsiveCaptureEnabled = true
        }

        // Objetivos: en el 13 Pro Max (triple cámara) salen 0.5×, 1× y 3×.
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let hasUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let wide: CGFloat = hasUltraWide ? (switchOvers.first ?? 1) : 1
        let stops = ([1] + switchOvers).map { ZoomStop(factor: $0, label: CameraModel.format($0 / wide)) }

        if (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = wide
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(subjectAreaChanged),
            name: AVCaptureDevice.subjectAreaDidChangeNotification, object: device)

        configured = true

        DispatchQueue.main.async {
            self.device = device
            self.wideFactor = wide
            self.zoomStops = stops
            self.zoomFactor = wide
            self.zoomLabel = CameraModel.format(1)
            self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        }
    }

    // MARK: LUTs

    private func loadLUTsIfNeeded() {
        guard !lutsRequested else { return }
        lutsRequested = true
        DispatchQueue.global(qos: .userInitiated).async {
            var urls: [URL] = []
            if let folder = Bundle.main.resourceURL?.appendingPathComponent("LUTs") {
                urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            }
            let loaded = urls
                .filter { $0.pathExtension.lowercased() == "cube" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .compactMap { LUT(url: $0) }

            DispatchQueue.main.async {
                self.luts = loaded
                if loaded.isEmpty {
                    self.message = "No se encontraron LUTs dentro de la app."
                    return
                }
                let saved = UserDefaults.standard.string(forKey: "lastLUT") ?? CameraModel.defaultLUTName
                let index = loaded.firstIndex { $0.name == saved }
                    ?? loaded.firstIndex { $0.name == CameraModel.defaultLUTName }
                    ?? 0
                self.selectLUT(at: index)
            }
        }
    }

    func selectLUT(at index: Int) {
        guard !luts.isEmpty else { return }
        let i = ((index % luts.count) + luts.count) % luts.count
        lutIndex = i
        let lut = luts[i]
        UserDefaults.standard.set(lut.name, forKey: "lastLUT")

        // Cada LUT recuerda su propia intensidad (por defecto 40 %).
        restoringIntensity = true
        intensity = (UserDefaults.standard.object(forKey: "intensity.\(lut.name)") as? Double) ?? CameraModel.defaultIntensity
        restoringIntensity = false

        setActive(lut: lut, intensity: Float(intensity))
    }

    func nextLUT() { selectLUT(at: lutIndex + 1); tick() }
    func previousLUT() { selectLUT(at: lutIndex - 1); tick() }

    private func intensityChanged() {
        setActive(lut: currentLUT, intensity: Float(intensity))
        if !restoringIntensity, let lut = currentLUT {
            UserDefaults.standard.set(intensity, forKey: "intensity.\(lut.name)")
        }
    }

    // MARK: Zoom y enfoque

    func setZoom(_ factor: CGFloat, animated: Bool = true) {
        guard let device else { return }
        let maxZoom = min(device.maxAvailableVideoZoomFactor, wideFactor * 15)
        let z = max(device.minAvailableVideoZoomFactor, min(factor, maxZoom))
        zoomFactor = z
        zoomLabel = CameraModel.format(z / wideFactor)
        sessionQueue.async {
            guard (try? device.lockForConfiguration()) != nil else { return }
            if animated {
                device.ramp(toVideoZoomFactor: z, withRate: 12)
            } else {
                device.videoZoomFactor = z
            }
            device.unlockForConfiguration()
        }
    }

    func isActive(_ stop: ZoomStop) -> Bool {
        let active = zoomStops.last { $0.factor <= zoomFactor + 0.01 } ?? zoomStops.first
        return active == stop
    }

    /// Toca para enfocar. La vista está en vertical y el sensor en horizontal.
    func focus(at point: CGPoint, in size: CGSize) {
        guard let device, size.width > 0, size.height > 0 else { return }
        let devicePoint = CGPoint(x: point.y / size.height, y: 1 - point.x / size.width)
        sessionQueue.async {
            guard (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        }
    }

    @objc private func subjectAreaChanged() {
        guard let device = self.device else { return }
        let center = CGPoint(x: 0.5, y: 0.5)
        sessionQueue.async {
            guard (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
            if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
            device.unlockForConfiguration()
        }
    }

    // MARK: Foto

    func capture() {
        let (lut, amount) = snapshot()
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        savingCount += 1

        sessionQueue.async {
            guard self.configured, self.session.isRunning else {
                DispatchQueue.main.async { self.savingCount -= 1 }
                return
            }
            if let connection = self.photoOutput.connection(with: .video),
               connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }

            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .balanced
            if self.photoOutput.supportedFlashModes.contains(.off) { settings.flashMode = .off }

            let id = settings.uniqueID
            let processor = PhotoProcessor(
                lut: lut, intensity: amount, context: self.photoContext,
                willCapture: { [weak self] in
                    DispatchQueue.main.async { self?.flashShutter() }
                },
                completion: { [weak self] result in
                    DispatchQueue.main.async { self?.finishCapture(id: id, result: result) }
                })
            self.inFlight[id] = processor
            self.photoOutput.capturePhoto(with: settings, delegate: processor)
        }
    }

    private func flashShutter() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        shutterFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.shutterFlash = false }
    }

    private func finishCapture(id: Int64, result: Result<UIImage, Error>) {
        savingCount = max(0, savingCount - 1)
        sessionQueue.async { self.inFlight[id] = nil }
        switch result {
        case .success(let thumb):
            thumbnail = thumb
        case .failure(let error):
            message = error.localizedDescription
        }
    }

    private func tick() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func format(_ value: CGFloat) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(format: "%.1f", rounded)
    }
}

// MARK: - Vista previa en directo

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let (lut, amount) = snapshot()
        if let lut { image = lut.apply(to: image, intensity: amount) }
        renderer.update(image)
    }
}

// MARK: - Procesado y guardado de cada foto

enum CaptureError: LocalizedError {
    case noData, decode, encode, photosDenied

    var errorDescription: String? {
        switch self {
        case .noData, .decode: return "No se pudo leer la foto."
        case .encode: return "No se pudo crear la imagen final."
        case .photosDenied: return "Permite que LUT Cam añada fotos en Ajustes > Privacidad > Fotos."
        }
    }
}

final class PhotoProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let lut: LUT?
    private let intensity: Float
    private let context: CIContext
    private let willCapture: () -> Void
    private let completion: (Result<UIImage, Error>) -> Void
    private var finished = false

    init(lut: LUT?, intensity: Float, context: CIContext,
         willCapture: @escaping () -> Void,
         completion: @escaping (Result<UIImage, Error>) -> Void) {
        self.lut = lut
        self.intensity = intensity
        self.context = context
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { finish(.failure(error)); return }
        guard let data = photo.fileDataRepresentation() else { finish(.failure(CaptureError.noData)); return }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (output, thumb) = try self.render(data)
                self.save(output, thumbnail: thumb)
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func render(_ data: Data) throws -> (Data, UIImage) {
        guard let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw CaptureError.decode
        }

        // La imagen ya está girada: se marca la orientación como "normal" y se conservan el resto de metadatos.
        var properties = source.properties
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }

        var image = source
        if let lut { image = lut.apply(to: image, intensity: intensity) }
        image = image.settingProperties(properties)

        let colorSpace = source.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]

        let encoded: Data
        if let heif = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: options) {
            encoded = heif
        } else if let jpeg = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options) {
            encoded = jpeg
        } else {
            throw CaptureError.encode
        }

        let scale = 240 / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let thumb = context.createCGImage(small, from: small.extent).map { UIImage(cgImage: $0) } ?? UIImage()
        return (encoded, thumb)
    }

    private func save(_ data: Data, thumbnail: UIImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                self.finish(.failure(CaptureError.photosDenied))
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            }, completionHandler: { success, error in
                if success {
                    self.finish(.success(thumbnail))
                } else {
                    self.finish(.failure(error ?? CaptureError.encode))
                }
            })
        }
    }

    private func finish(_ result: Result<UIImage, Error>) {
        DispatchQueue.main.async {
            guard !self.finished else { return }
            self.finished = true
            self.completion(result)
        }
    }
}
