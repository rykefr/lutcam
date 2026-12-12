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
    // Vídeo
    @Published private(set) var mode: CaptureMode = .photo
    @Published private(set) var videoResolution = VideoSettings.savedResolution
    @Published private(set) var videoFPS = VideoSettings.savedFPS
    /// Lo que de verdad graba la cámara (la frontal puede no llegar a 4K/60).
    @Published private(set) var activeVideo: (resolution: VideoResolution, fps: Int) =
        (VideoSettings.savedResolution, VideoSettings.savedFPS)
    @Published private(set) var recording = false
    @Published private(set) var recordingStart: Date?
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
    private let audioOutput = AVCaptureAudioDataOutput()
    private let videoContext = CIContext(options: [.cacheIntermediates: false, .name: "video"])
    private static let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!
    /// Procesado de fotos en coma flotante de 16 bits para no perder calidad al aplicar el LUT.
    private let photoContext = CIContext(options: [.workingFormat: CIFormat.RGBAh, .name: "photo"])
    private var device: AVCaptureDevice?                 // hilo principal
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var wideFactor: CGFloat = 1
    private var configured = false                       // solo en sessionQueue
    private var currentInput: AVCaptureDeviceInput?      // solo en sessionQueue
    private var sessionDevice: AVCaptureDevice?          // solo en sessionQueue
    private var inFlight: [Int64: PhotoProcessor] = [:]  // solo en sessionQueue
    private var audioInput: AVCaptureDeviceInput?        // solo en sessionQueue
    private var sessionMode: CaptureMode = .photo        // solo en sessionQueue
    private var sessionVideo: (VideoResolution, Int) = (.uhd, 30) // solo en sessionQueue
    private var recorder: VideoRecorder?                 // solo en videoQueue
    private var pendingRecording: (transform: CGAffineTransform, fps: Int)? // solo en videoQueue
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
        if recording { stopRecording() }
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func startSession() {
        cameraDenied = false
        let position = self.position
        let mode = self.mode
        let video = (videoResolution, videoFPS)
        sessionQueue.async {
            self.sessionVideo = video
            if !self.configured { self.configureSession(position: position, mode: mode) }
            if self.configured, !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configureSession(position: AVCaptureDevice.Position, mode: CaptureMode) {
        session.beginConfiguration()
        session.sessionPreset = .photo
        if mode == .photo, session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        audioOutput.setSampleBufferDelegate(self, queue: videoQueue)
        let device = attachDevice(position: position)
        if let device { applyMode(mode, device: device) }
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
        configureConnections()
        setMirrored(position == .front)
        return device
    }

    /// Espejo, giro y estabilización de las salidas. Entre begin/commitConfiguration, en sessionQueue.
    private func configureConnections() {
        // El espejo de la cámara frontal lo hacemos nosotros (vista, foto y vídeo), así que aquí nada de espejo automático.
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90 // vista en vertical
            }
            // Nada de estabilización "automática": elige la cinemática, que retiene segundos de imagen,
            // y el visor (que enseña lo mismo que se graba) iba con mucho retraso. La de visor no tiene retraso;
            // el estabilizador óptico de la cámara sigue funcionando igual.
            if connection.isVideoStabilizationSupported {
                var stabilization: AVCaptureVideoStabilizationMode = .off
                if sessionMode == .video, #available(iOS 18.0, *),
                   let format = sessionDevice?.activeFormat,
                   format.isVideoStabilizationModeSupported(.previewOptimized) {
                    stabilization = .previewOptimized
                }
                connection.preferredVideoStabilizationMode = stabilization
            }
        }
    }

    /// Prepara la sesión para foto o vídeo. Entre begin/commitConfiguration, en sessionQueue.
    private func applyMode(_ mode: CaptureMode, device: AVCaptureDevice) {
        sessionMode = mode
        if mode == .video {
            if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            attachAudio()
            session.automaticallyConfiguresCaptureDeviceForWideColor = false
            applyVideoFormat(device)
        } else {
            detachAudio()
            if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
            }
            session.automaticallyConfiguresCaptureDeviceForWideColor = true
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            // El formato a 60 fps se elige en deviceChanged, cuando el preset de foto ya está aplicado.
        }
        configureConnections()
    }

    private func attachAudio() {
        if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(input) {
            session.addInput(input)
            audioInput = input
        }
        if audioInput != nil, !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
            session.addOutput(audioOutput)
        }
    }

    private func detachAudio() {
        if let audioInput {
            session.removeInput(audioInput)
            self.audioInput = nil
        }
        if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
    }

    /// Visor a 60 fps en modo foto. El formato por defecto de las fotos va a 30 fps; se busca uno con la misma
    /// forma, la misma resolución máxima de foto y la misma calidad de procesado que llegue a 60 fps.
    /// Con poca luz baja solo a 30 fps (como la cámara del iPhone). Si no hay ninguno, se queda como estaba.
    private func applyPhotoFormat(_ device: AVCaptureDevice) {
        let current = device.activeFormat
        func area(_ d: CMVideoDimensions) -> Int { Int(d.width) * Int(d.height) }
        func maxPhoto(_ f: AVCaptureDevice.Format) -> Int { f.supportedMaxPhotoDimensions.map(area).max() ?? 0 }
        func supports60(_ f: AVCaptureDevice.Format) -> Bool {
            f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 60 }
        }

        var chosen: AVCaptureDevice.Format? = supports60(current) ? current : nil
        if chosen == nil {
            let dims = CMVideoFormatDescriptionGetDimensions(current.formatDescription)
            let ratio = Double(dims.width) / Double(max(dims.height, 1))
            let subtype = CMFormatDescriptionGetMediaSubType(current.formatDescription)
            let bestPhoto = maxPhoto(current)
            let candidates = device.formats.filter { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return abs(Double(d.width) / Double(max(d.height, 1)) - ratio) < 0.01
                    && CMFormatDescriptionGetMediaSubType(f.formatDescription) == subtype
                    && supports60(f)
                    && maxPhoto(f) >= bestPhoto
                    && (!current.isHighPhotoQualitySupported || f.isHighPhotoQualitySupported)
                    && f.supportedColorSpaces.contains(device.activeColorSpace)
            }
            chosen = candidates
                .filter { !$0.isVideoBinned }
                .max { area(CMVideoFormatDescriptionGetDimensions($0.formatDescription))
                    < area(CMVideoFormatDescriptionGetDimensions($1.formatDescription)) }
                ?? candidates.last
        }
        guard let format = chosen,
              let range = format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= 60 }) else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard (try? device.lockForConfiguration()) != nil else { return }
        let colorSpace = device.activeColorSpace
        if format != current { device.activeFormat = format }
        if format.supportedColorSpaces.contains(colorSpace) { device.activeColorSpace = colorSpace }
        // Las duraciones salen del propio rango de la cámara: un valor fuera de rango cierra la app.
        func inRange(_ t: CMTime) -> Bool {
            CMTimeCompare(t, range.minFrameDuration) >= 0 && CMTimeCompare(t, range.maxFrameDuration) <= 0
        }
        let sixty = CMTime(value: 1, timescale: 60)
        device.activeVideoMinFrameDuration = inRange(sixty) ? sixty : range.minFrameDuration
        // Con poca luz puede bajar a 30 fps para no oscurecer el visor.
        let thirty = CMTime(value: 1, timescale: 30)
        if inRange(thirty) { device.activeVideoMaxFrameDuration = thirty }
        device.unlockForConfiguration()
    }

    /// Elige el formato de vídeo (1080/4K y fps). Si la cámara no llega, baja a lo más parecido.
    private func applyVideoFormat(_ device: AVCaptureDevice) {
        let (resolution, fps) = sessionVideo
        let attempts: [(VideoResolution, Int)] = [(resolution, fps), (resolution, 30), (.hd, fps), (.hd, 30)]
        for (res, rate) in attempts {
            guard let format = CameraModel.videoFormat(device, res, rate) else { continue }
            guard (try? device.lockForConfiguration()) != nil else { return }
            device.activeFormat = format
            let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.activeVideo = (res, rate) }
            return
        }
    }

    private static func videoFormat(_ device: AVCaptureDevice, _ resolution: VideoResolution, _ fps: Int) -> AVCaptureDevice.Format? {
        let (long, short) = resolution.dimensions
        let rate = Double(fps)
        let matches = device.formats.filter { format in
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return d.width == long && d.height == short
                && CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }
        }
        return matches.last { !$0.isVideoBinned } ?? matches.last
    }

    /// Ajustes que dependen de la cámara elegida. En sessionQueue, después de commitConfiguration.
    private func deviceChanged(_ device: AVCaptureDevice) {
        if session.outputs.contains(photoOutput) {
            applyPhotoFormat(device)
            photoOutput.maxPhotoQualityPrioritization = .quality
            if let biggest = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
            }) {
                photoOutput.maxPhotoDimensions = biggest
            }
            if photoOutput.isResponsiveCaptureSupported {
                photoOutput.isResponsiveCaptureEnabled = true
            }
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
        guard !switching, !recording else { return }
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
            if let device { self.applyMode(self.sessionMode, device: device) }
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

    /// Foto ↔ vídeo. La primera vez que se pasa a vídeo pide permiso para el micro.
    func setMode(_ newMode: CaptureMode) {
        guard newMode != mode, !recording, !switching else { return }
        switching = true
        tick()
        let proceed = {
            self.mode = newMode
            self.sessionQueue.async {
                guard self.configured, let device = self.sessionDevice else {
                    DispatchQueue.main.async { self.switching = false }
                    return
                }
                self.session.beginConfiguration()
                self.applyMode(newMode, device: device)
                self.session.commitConfiguration()
                self.deviceChanged(device)
                DispatchQueue.main.async { self.switching = false }
            }
        }
        if newMode == .video, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: proceed) }
        } else {
            proceed()
        }
    }

    /// 1080/4K y fps del vídeo.
    func setVideo(resolution: VideoResolution? = nil, fps: Int? = nil) {
        guard !recording else { return }
        if let resolution {
            videoResolution = resolution
            UserDefaults.standard.set(resolution.rawValue, forKey: "videoResolution")
        }
        if let fps {
            videoFPS = fps
            UserDefaults.standard.set(fps, forKey: "videoFPS")
        }
        tick()
        let video = (videoResolution, videoFPS)
        sessionQueue.async {
            self.sessionVideo = video
            guard self.configured, self.sessionMode == .video, let device = self.sessionDevice else { return }
            self.session.beginConfiguration()
            self.applyVideoFormat(device)
            self.configureConnections()
            self.session.commitConfiguration()
            self.deviceChanged(device)
        }
    }

    func setThumbnail(_ image: UIImage) {
        thumbnail = image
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
            let builtIn = CameraModel.cubeFiles(in: Bundle.main.resourceURL?.appendingPathComponent("LUTs"))
                .compactMap { LUT(url: $0) }
            let custom = CameraModel.cubeFiles(in: CameraModel.customFolder)
                .compactMap { LUT(url: $0, custom: true) }
            let loaded = builtIn + custom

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

    private static func cubeFiles(in folder: URL?) -> [URL] {
        guard let folder else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Donde se guardan los LUTs que añade el usuario (se conservan al actualizar la app).
    static var customFolder: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = base.appendingPathComponent("LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Añade archivos .cube elegidos en Archivos. Llama a `completion` con cuántos se añadieron
    /// y los nombres de los que no se pudieron leer.
    func importLUTs(from urls: [URL], completion: @escaping (_ added: Int, _ failed: [String]) -> Void) {
        let taken = Set(luts.map { $0.name.lowercased() })
        DispatchQueue.global(qos: .userInitiated).async {
            var names = taken
            var added: [LUT] = []
            var failed: [String] = []
            guard let folder = CameraModel.customFolder else {
                DispatchQueue.main.async { completion(0, urls.map { $0.lastPathComponent }) }
                return
            }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let fileName = url.lastPathComponent
                guard url.pathExtension.lowercased() == "cube", let data = try? Data(contentsOf: url) else {
                    failed.append(fileName)
                    continue
                }
                // Nombre único: "Mi LUT", "Mi LUT 2"…
                let base = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespaces)
                var name = base.isEmpty ? "LUT" : base
                var n = 2
                while names.contains(name.lowercased()) {
                    name = "\(base) \(n)"
                    n += 1
                }
                let destination = folder.appendingPathComponent(name).appendingPathExtension("cube")
                guard (try? data.write(to: destination, options: .atomic)) != nil,
                      let lut = LUT(url: destination, custom: true) else {
                    try? FileManager.default.removeItem(at: destination)
                    failed.append(fileName)
                    continue
                }
                names.insert(name.lowercased())
                added.append(lut)
            }
            DispatchQueue.main.async {
                if !added.isEmpty {
                    let current = self.currentLUT
                    let builtIn = self.luts.filter { !$0.isCustom }
                    let custom = (self.luts.filter { $0.isCustom } + added).sorted {
                        $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    }
                    self.luts = builtIn + custom
                    // Se queda puesto el primero de los nuevos.
                    let first = added[0]
                    self.selectLUT(at: self.luts.firstIndex { $0 === first } ?? self.luts.firstIndex { $0 === current } ?? 0)
                }
                completion(added.count, failed)
            }
        }
    }

    /// Borra un LUT añadido por el usuario.
    func deleteLUT(_ lut: LUT) {
        guard lut.isCustom, let index = luts.firstIndex(where: { $0 === lut }) else { return }
        try? FileManager.default.removeItem(at: lut.url)
        UserDefaults.standard.removeObject(forKey: "intensity.\(lut.name)")
        let current = currentLUT
        luts.remove(at: index)
        if luts.isEmpty {
            lutIndex = 0
            setActive(lut: nil, intensity: Float(intensity))
        } else if current === lut {
            selectLUT(at: min(index, luts.count - 1))
        } else if let i = luts.firstIndex(where: { $0 === current }) {
            lutIndex = i
        }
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
        // El fotograma de la cámara es 3:4 en vertical (9:16 en vídeo); en 16:9 se ve solo la parte central.
        let frameRatio: CGFloat = mode == .video ? 9.0 / 16.0 : 3.0 / 4.0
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

    /// Botón del obturador (y botones de volumen): foto, o empezar/parar la grabación.
    func shutterPressed() {
        if mode == .photo { capture() } else if recording { stopRecording() } else { startRecording() }
    }

    func capture() {
        guard !switching, mode == .photo else { return }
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

    // MARK: Vídeo

    private func startRecording() {
        guard mode == .video, !switching, !recording else { return }
        // El vídeo sale en vertical; si el móvil está de lado, se gira con los metadatos (sin perder calidad).
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        var degrees = angle - 90
        if position == .front { degrees = -degrees } // la frontal va en espejo: gira al revés
        let transform = CGAffineTransform(rotationAngle: degrees * .pi / 180)
        let fps = activeVideo.fps
        recording = true
        recordingStart = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        videoQueue.async { self.pendingRecording = (transform, fps) }
    }

    private func stopRecording() {
        guard recording else { return }
        recording = false
        recordingStart = nil
        UIApplication.shared.isIdleTimerDisabled = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        savingCount += 1

        // Que el vídeo se termine de guardar aunque la app pase a segundo plano.
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "LutCam.video") {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        let done: (Result<UIImage?, Error>?) -> Void = { result in
            DispatchQueue.main.async {
                self.savingCount = max(0, self.savingCount - 1)
                switch result {
                case .success(let thumb)?: if let thumb { self.thumbnail = thumb }
                case .failure(let error)?: self.message = error.localizedDescription
                case nil: break
                }
                if task != .invalid {
                    UIApplication.shared.endBackgroundTask(task)
                    task = .invalid
                }
            }
        }

        videoQueue.async {
            self.pendingRecording = nil
            guard let recorder = self.recorder else { done(nil); return }
            self.recorder = nil
            recorder.finish { result in
                switch result {
                case .failure(let error):
                    done(.failure(error))
                case .success(let url):
                    VideoRecorder.thumbnail(for: url) { thumb in
                        PhotoProcessor.addToLibrary(.video(url)) { error in
                            if let error {
                                try? FileManager.default.removeItem(at: url)
                                done(.failure(error))
                            } else {
                                done(.success(thumb))
                            }
                        }
                    }
                }
            }
        }
    }

    private func recordingFailed() {
        guard recording else { return }
        stopRecording()
        message = RecordingError.failed.localizedDescription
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

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Lado corto máximo de la imagen del visor.
    static let previewShort: CGFloat = 1284
    /// Llega por videoQueue: fotogramas de la cámara y, al grabar vídeo, también el audio.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            recorder?.appendAudio(sampleBuffer)
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        // Si no se graba, el visor no necesita más que la pantalla: en 4K se procesaban 4 veces más
        // píxeles de los que se ven. (El grano y el bloom van en proporción, se ven igual.)
        if recorder == nil, pendingRecording == nil {
            let short = min(image.extent.width, image.extent.height)
            if short > CameraModel.previewShort {
                let k = CameraModel.previewShort / short
                image = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            }
        }
        let (lut, amount, mirrored, look) = snapshot()
        if mirrored { image = image.mirroredHorizontally() }
        image = FilmEffects.bloom(image, amount: look.bloom)
        if let lut { image = lut.apply(to: image, intensity: amount) }
        image = FilmEffects.grain(image, amount: look.grain, size: look.grainSize, seed: FilmEffects.randomSeed())

        if let pending = pendingRecording {
            pendingRecording = nil
            let audioSettings: [String: Any]? = audioOutput.connections.isEmpty ? nil
                : audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
            recorder = try? VideoRecorder(
                width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer),
                fps: pending.fps, transform: pending.transform, audioSettings: audioSettings)
            if recorder == nil {
                DispatchQueue.main.async { self.recordingFailed() }
            }
        }

        if let recorder {
            let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if let rendered = recorder.appendVideo(image, time: time, context: videoContext) {
                // El visor enseña exactamente lo que se graba (y así no se procesa dos veces).
                renderer.update(CIImage(cvPixelBuffer: rendered, options: [.colorSpace: CameraModel.rec709]))
                return
            }
            if recorder.failed {
                self.recorder = nil
                recorder.finish { _ in } // borra el archivo a medias
                DispatchQueue.main.async { self.recordingFailed() }
            }
        }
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

        image = image.settingProperties(PhotoProcessor.uprightProperties(original, size: image.extent.size))
        let encoded = try PhotoProcessor.encode(image, colorSpace: colorSpace, context: context)

        let scale = 240 / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let thumb = context.createCGImage(small, from: small.extent).map { UIImage(cgImage: $0) } ?? UIImage()
        return (encoded, thumb)
    }

    private func save(_ data: Data, thumbnail: UIImage) {
        PhotoProcessor.addToLibrary(.photo(data)) { error in
            if let error {
                self.finish(.failure(error))
            } else {
                self.finish(.success(thumbnail))
            }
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

// MARK: - Guardado compartido (cámara, vídeo y editor)

enum LibraryItem {
    case photo(Data)
    case video(URL)
}

extension PhotoProcessor {
    /// La imagen ya está girada: orientación "normal", tamaño real y el resto de metadatos intactos.
    static func uprightProperties(_ original: [String: Any], size: CGSize) -> [String: Any] {
        var properties = original
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = Int(size.width)
            exif[kCGImagePropertyExifPixelYDimension as String] = Int(size.height)
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        properties[kCGImagePropertyPixelWidth as String] = nil
        properties[kCGImagePropertyPixelHeight as String] = nil
        return properties
    }

    /// HEIF de 10 bits (sin bandas en cielos y degradados); si no se puede, HEIF de 8 bits o JPEG.
    static func encode(_ image: CIImage, colorSpace: CGColorSpace, context: CIContext) throws -> Data {
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: heifQuality]
        if let heif10 = try? context.heif10Representation(of: image, colorSpace: colorSpace, options: options) {
            return heif10
        } else if let heif = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: options) {
            return heif
        } else if let jpeg = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options) {
            return jpeg
        }
        throw CaptureError.encode
    }

    /// Añade una foto o un vídeo a la galería. `completion` llega en cualquier hilo (nil = todo bien).
    static func addToLibrary(_ item: LibraryItem, completion: @escaping (Error?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(CaptureError.photosDenied)
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                switch item {
                case .photo(let data):
                    request.addResource(with: .photo, data: data, options: nil)
                case .video(let url):
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = true
                    request.addResource(with: .video, fileURL: url, options: options)
                }
            }, completionHandler: { success, error in
                completion(success ? nil : (error ?? CaptureError.encode))
            })
        }
    }
}
