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

/// Formato de la foto. Igual que la cámara del iPhone: 16:9 es un recorte del sensor 4:3.
enum PhotoAspect: String {
    case fourThree = "4:3"
    case sixteenNine = "16:9"

    /// Ancho / alto en vertical.
    var portraitRatio: CGFloat { self == .fourThree ? 3.0 / 4.0 : 9.0 / 16.0 }
    /// Lado largo / lado corto.
    var longOverShort: CGFloat { self == .fourThree ? 4.0 / 3.0 : 16.0 / 9.0 }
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
    @Published private(set) var position: AVCaptureDevice.Position = .back
    @Published private(set) var switching = false
    @Published private(set) var aspect: PhotoAspect =
        PhotoAspect(rawValue: UserDefaults.standard.string(forKey: "aspect") ?? "") ?? .fourThree
    @Published var message: String?
    /// Grano y bloom (iguales para todos los LUTs).
    @Published var look = FilmLook.load() {
        didSet {
            guard look != oldValue else { return }
            look.save()
            setLook(look)
        }
    }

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
    /// Procesado de fotos en coma flotante de 16 bits para no perder calidad al aplicar el LUT.
    private let photoContext = CIContext(options: [.workingFormat: CIFormat.RGBAh, .name: "photo"])
    private var device: AVCaptureDevice?                 // hilo principal
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var wideFactor: CGFloat = 1
    private var configured = false                       // solo en sessionQueue
    private var currentInput: AVCaptureDeviceInput?      // solo en sessionQueue
    private var sessionDevice: AVCaptureDevice?          // solo en sessionQueue
    private var inFlight: [Int64: PhotoProcessor] = [:]  // solo en sessionQueue
    private var lutsRequested = false
    private var restoringIntensity = false

    // Copia del LUT/intensidad/espejo para los hilos de vídeo y foto.
    private let stateLock = NSLock()
    private var activeLUT: LUT?
    private var activeIntensity = Float(CameraModel.defaultIntensity)
    private var activeMirrored = false
    private var activeLook = FilmLook.load()

    private func setActive(lut: LUT?, intensity: Float) {
        stateLock.lock()
        activeLUT = lut
        activeIntensity = intensity
        stateLock.unlock()
    }

    private func setMirrored(_ mirrored: Bool) {
        stateLock.lock()
        activeMirrored = mirrored
        stateLock.unlock()
    }

    private func setLook(_ look: FilmLook) {
        stateLock.lock()
        activeLook = look
        stateLock.unlock()
    }

    private func snapshot() -> (LUT?, Float, Bool, FilmLook) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (activeLUT, activeIntensity, activeMirrored, activeLook)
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
        let position = self.position
        sessionQueue.async {
            if !self.configured { self.configureSession(position: position) }
            if self.configured, !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configureSession(position: AVCaptureDevice.Position) {
        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        let device = attachDevice(position: position)
        session.commitConfiguration()

        guard let device else {
            DispatchQueue.main.async { self.message = "No se pudo abrir la cámara." }
            return
        }
        deviceChanged(device)
        configured = true
    }

    /// Cambia la cámara de la sesión. Llamar entre begin/commitConfiguration, en sessionQueue.
    private func attachDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera]
        guard let device = types.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: position) }).first,
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }

        let previous = currentInput
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(input) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            return nil
        }
        session.addInput(input)
        currentInput = input
        sessionDevice = device

        // El espejo de la cámara frontal lo hacemos nosotros (vista y foto), así que aquí nada de espejo automático.
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        if let connection = videoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90 // vista en vertical
        }
        setMirrored(position == .front)
        return device
    }

    /// Ajustes que dependen de la cámara elegida. En sessionQueue, después de commitConfiguration.
    private func deviceChanged(_ device: AVCaptureDevice) {
        photoOutput.maxPhotoQualityPrioritization = .quality
        if let biggest = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) {
            photoOutput.maxPhotoDimensions = biggest
        }
        if photoOutput.isResponsiveCaptureSupported {
            photoOutput.isResponsiveCaptureEnabled = true
        }

        // Objetivos: en el 13 Pro Max (triple cámara) salen 0.5×, 1× y 3×. La frontal solo 1×.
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

        NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(subjectAreaChanged),
            name: AVCaptureDevice.subjectAreaDidChangeNotification, object: device)

        DispatchQueue.main.async {
            self.device = device
            self.wideFactor = wide
            self.zoomStops = stops
            self.zoomFactor = wide
            self.zoomLabel = CameraModel.format(1)
            self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        }
    }

    /// Cambia entre cámara trasera y frontal (selfie).
    func switchCamera() {
        guard !switching else { return }
        let target: AVCaptureDevice.Position = position == .back ? .front : .back
        switching = true
        tick()
        sessionQueue.async {
            guard self.configured else {
                DispatchQueue.main.async { self.position = target; self.switching = false }
                return
            }
            self.session.beginConfiguration()
            let device = self.attachDevice(position: target)
            self.session.commitConfiguration()
            if let device { self.deviceChanged(device) }
            DispatchQueue.main.async {
                if device != nil {
                    self.position = target
                } else {
                    self.message = "No se pudo cambiar de cámara."
                }
                self.switching = false
            }
        }
    }

    func toggleAspect() {
        aspect = aspect == .fourThree ? .sixteenNine : .fourThree
        UserDefaults.standard.set(aspect.rawValue, forKey: "aspect")
        tick()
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
    /// La vista llena el visor (recorta lo que sobra), así que se tiene en cuenta el formato.
    func focus(at point: CGPoint, in size: CGSize) {
        guard let device, size.width > 0, size.height > 0 else { return }
        // El fotograma de la cámara es 3:4 en vertical; en 16:9 se ve solo la parte central.
        let frameRatio: CGFloat = 3.0 / 4.0
        let viewRatio = size.width / size.height
        var x = point.x / size.width
        let y = point.y / size.height
        if viewRatio < frameRatio {
            let visible = viewRatio / frameRatio
            x = (1 - visible) / 2 + x * visible
        }
        if position == .front { x = 1 - x } // la vista frontal va en espejo
        let devicePoint = CGPoint(x: y, y: 1 - x)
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

    @objc private func subjectAreaChanged(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice else { return }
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
        guard !switching else { return }
        let (lut, amount, mirrored, look) = snapshot()
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        let aspect = self.aspect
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

            // Máxima calidad: la foto llega SIN comprimir (BGRA) y solo se comprime una vez, al final.
            let settings: AVCapturePhotoSettings
            let bgra = kCVPixelFormatType_32BGRA
            if self.photoOutput.availablePhotoPixelFormatTypes.contains(bgra) {
                settings = AVCapturePhotoSettings(format: [kCVPixelBufferPixelFormatTypeKey as String: bgra])
            } else if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = self.photoOutput.maxPhotoQualityPrioritization
            if self.photoOutput.supportedFlashModes.contains(.off) { settings.flashMode = .off }

            let colorSpace: CGColorSpace
            switch self.sessionDevice?.activeColorSpace {
            case .sRGB?: colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            default: colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
            }

            let id = settings.uniqueID
            let processor = PhotoProcessor(
                lut: lut, intensity: amount, look: look, aspect: aspect, mirrored: mirrored,
                colorSpace: colorSpace, context: self.photoContext,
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
        let (lut, amount, mirrored, look) = snapshot()
        if mirrored { image = image.mirroredHorizontally() }
        image = FilmEffects.bloom(image, amount: look.bloom)
        if let lut { image = lut.apply(to: image, intensity: amount) }
        image = FilmEffects.grain(image, amount: look.grain, size: look.grainSize, seed: FilmEffects.randomSeed())
        renderer.update(image)
    }
}

extension CIImage {
    /// Espejo izquierda-derecha, dejando la imagen en el origen.
    func mirroredHorizontally() -> CIImage {
        let flipped = transformed(by: CGAffineTransform(scaleX: -1, y: 1))
        return flipped.transformed(by: CGAffineTransform(translationX: -flipped.extent.minX, y: -flipped.extent.minY))
    }

    /// Recorta al centro para que el lado largo / lado corto sea `ratio` (p. ej. 16:9).
    func centerCropped(longOverShort ratio: CGFloat) -> CIImage {
        let e = extent
        let landscape = e.width >= e.height
        let long = landscape ? e.width : e.height
        let short = landscape ? e.height : e.width
        let targetShort = (long / ratio).rounded()
        guard targetShort < short - 1 else { return self }
        let rect = landscape
            ? CGRect(x: e.minX, y: e.minY + ((short - targetShort) / 2).rounded(), width: long, height: targetShort)
            : CGRect(x: e.minX + ((short - targetShort) / 2).rounded(), y: e.minY, width: targetShort, height: long)
        let cropped = self.cropped(to: rect)
        return cropped.transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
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
    /// Calidad HEIF. 0.93 en 10 bits: sin diferencias visibles con el original y unos pocos MB por foto.
    static let heifQuality: CGFloat = 0.93

    private let lut: LUT?
    private let intensity: Float
    private let look: FilmLook
    private let aspect: PhotoAspect
    private let mirrored: Bool
    private let colorSpace: CGColorSpace
    private let context: CIContext
    private let willCapture: () -> Void
    private let completion: (Result<UIImage, Error>) -> Void
    private var finished = false

    init(lut: LUT?, intensity: Float, look: FilmLook, aspect: PhotoAspect, mirrored: Bool,
         colorSpace: CGColorSpace, context: CIContext,
         willCapture: @escaping () -> Void,
         completion: @escaping (Result<UIImage, Error>) -> Void) {
        self.lut = lut
        self.intensity = intensity
        self.look = look
        self.aspect = aspect
        self.mirrored = mirrored
        self.colorSpace = colorSpace
        self.context = context
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { finish(.failure(error)); return }
        guard let decoded = decode(photo) else { finish(.failure(CaptureError.noData)); return }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (output, thumb) = try self.render(decoded.0, properties: decoded.1)
                self.save(output, thumbnail: thumb)
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { finish(.failure(error)) }
    }

    /// Imagen ya girada (orientación aplicada) + metadatos originales.
    private func decode(_ photo: AVCapturePhoto) -> (CIImage, [String: Any])? {
        if let buffer = photo.pixelBuffer {
            let metadata = photo.metadata
            var image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
            if let raw = (metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value,
               let orientation = CGImagePropertyOrientation(rawValue: raw) {
                image = image.oriented(orientation)
            }
            return (image, metadata)
        }
        if let data = photo.fileDataRepresentation(),
           let image = CIImage(data: data, options: [.applyOrientationProperty: true]) {
            return (image, image.properties)
        }
        return nil
    }

    private func render(_ source: CIImage, properties original: [String: Any]) throws -> (Data, UIImage) {
        var image = source.transformed(by: CGAffineTransform(
            translationX: -source.extent.minX, y: -source.extent.minY))
        if mirrored { image = image.mirroredHorizontally() }
        image = image.centerCropped(longOverShort: aspect.longOverShort)
        image = FilmEffects.bloom(image, amount: look.bloom)
        if let lut { image = lut.apply(to: image, intensity: intensity) }
        image = FilmEffects.grain(image, amount: look.grain, size: look.grainSize, seed: FilmEffects.randomSeed())

        // La imagen ya está girada: orientación "normal", tamaño real y el resto de metadatos intactos.
        var properties = original
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = Int(image.extent.width)
            exif[kCGImagePropertyExifPixelYDimension as String] = Int(image.extent.height)
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        properties[kCGImagePropertyPixelWidth as String] = nil
        properties[kCGImagePropertyPixelHeight as String] = nil
        image = image.settingProperties(properties)

        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: PhotoProcessor.heifQuality]

        // HEIF de 10 bits (sin bandas en cielos y degradados); si no se puede, HEIF de 8 bits o JPEG.
        let encoded: Data
        if let heif10 = try? context.heif10Representation(of: image, colorSpace: colorSpace, options: options) {
            encoded = heif10
        } else if let heif = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: options) {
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
