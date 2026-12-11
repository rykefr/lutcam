import CoreImage
import SwiftUI
import UIKit
import simd

/// Histograma de la foto editada (64 niveles por canal, ya normalizado a 0…1).
struct Histogram {
    var red: [Float]
    var green: [Float]
    var blue: [Float]
    var luma: [Float]
}

/// Estado del editor de fotos. Se usa desde el hilo principal; el revelado va en otro hilo.
final class EditorModel: ObservableObject, Identifiable {
    let id = UUID()

    @Published var settings = EditSettings() {
        didSet { if settings != oldValue { scheduleRender() } }
    }
    /// Mientras mantienes el dedo sobre la foto se ve la original.
    @Published var showOriginal = false {
        didSet { if showOriginal != oldValue { scheduleRender() } }
    }
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var histogram: Histogram?
    @Published private(set) var lutThumbs: [String: UIImage] = [:]
    @Published private(set) var baseThumb: UIImage?
    @Published private(set) var saving = false
    @Published var message: String?

    let luts: [LUT]
    let renderer = PreviewRenderer(fit: true)
    /// Tamaño de la copia reducida con la que se trabaja en pantalla.
    let proxySize: CGSize

    private let source: CIImage
    private let properties: [String: Any]
    private let proxy: CIImage
    private let stats: AutoStats
    private let seed = FilmEffects.randomSeed()
    private var history: [EditSettings] = [EditSettings()]
    private var historyIndex = 0

    private let renderQueue = DispatchQueue(label: "lutcam.edit", qos: .userInteractive)
    private var renderBusy = false
    private var renderAgain = false
    private var histogramToken = 0
    private var cubeTone: ToneParams?    // solo en renderQueue
    private var cubeData: Data?          // solo en renderQueue

    static let outputSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let proxySpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private static let context = CIContext(options: [.workingFormat: CIFormat.RGBAh, .name: "editor"])
    private static let proxyLongSide: CGFloat = 2048
    private static let previewCube = 33
    private static let exportCube = 64

    // MARK: Abrir

    /// Prepara el editor fuera del hilo principal. `completion` llega en el hilo principal.
    static func open(data: Data, luts: [LUT], completion: @escaping (EditorModel?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let model = EditorModel(data: data, luts: luts)
            DispatchQueue.main.async {
                model?.start()
                completion(model)
            }
        }
    }

    private init?(data: Data, luts: [LUT]) {
        guard let decoded = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let image = decoded.atOrigin()
        let extent = image.extent
        guard extent.width >= 16, extent.height >= 16, extent.width.isFinite, extent.height.isFinite else { return nil }

        // Copia de ≈2048 px ya calculada: mover sliders va fluido aunque la foto sea de 48 MP.
        let scale = min(1, EditorModel.proxyLongSide / max(extent.width, extent.height))
        var small = image
        if scale < 1 {
            small = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1,
            ])
        }
        let rect = CGRect(x: 0, y: 0,
                          width: (small.extent.width).rounded(.down),
                          height: (small.extent.height).rounded(.down))
        guard let cg = EditorModel.context.createCGImage(
            small.atOrigin(), from: rect, format: .RGBAh, colorSpace: EditorModel.proxySpace) else { return nil }

        let proxy = CIImage(cgImage: cg)
        self.source = image
        self.properties = decoded.properties
        self.proxy = proxy
        self.proxySize = rect.size
        self.luts = luts
        self.stats = AutoStats(proxy: proxy, context: EditorModel.context)
    }

    private func start() {
        scheduleRender()
        makeThumbnails()
    }

    var hasChanges: Bool { history.count > 1 || settings != EditSettings() }

    func lut(named name: String?) -> LUT? {
        guard let name else { return nil }
        return luts.first { $0.name == name }
    }

    // MARK: Revelado en pantalla

    private func scheduleRender() {
        if renderBusy { renderAgain = true; return }
        renderBusy = true
        let s = showOriginal ? EditSettings(geometry: settings.geometry) : settings
        renderQueue.async { [weak self] in
            guard let self else { return }
            let image = self.build(self.proxy, s)
            self.renderer.update(image)
            DispatchQueue.main.async {
                self.renderBusy = false
                if self.renderAgain {
                    self.renderAgain = false
                    self.scheduleRender()
                } else {
                    self.scheduleHistogram(image)
                }
            }
        }
    }

    /// Solo en renderQueue. Reutiliza el LUT 3D si los ajustes de color no han cambiado.
    private func build(_ base: CIImage, _ s: EditSettings) -> CIImage {
        var cube: Data?
        if !s.tone.isIdentity {
            if cubeTone != s.tone || cubeData == nil {
                cubeData = ColorEngine.makeCube(s.tone, lut: lut(named: s.tone.lutName), size: EditorModel.previewCube)
                cubeTone = s.tone
            }
            cube = cubeData
        }
        return EditPipeline.apply(base, settings: s, cube: cube, cubeSize: EditorModel.previewCube, seed: seed)
    }

    /// El histograma se calcula cuando dejas de mover el slider un momento.
    private func scheduleHistogram(_ image: CIImage) {
        histogramToken += 1
        let token = histogramToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, token == self.histogramToken else { return }
            self.renderQueue.async {
                let h = EditorModel.computeHistogram(image)
                DispatchQueue.main.async {
                    if token == self.histogramToken { self.histogram = h }
                }
            }
        }
    }

    private static func computeHistogram(_ image: CIImage) -> Histogram? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(1, 220 / max(extent.width, extent.height))
        let small = image.atOrigin().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = max(1, Int(small.extent.width)), h = max(1, Int(small.extent.height))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &bytes, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let bins = 64
        var r = [Float](repeating: 0, count: bins), g = r, b = r, l = r
        for i in 0..<(w * h) {
            let R = Int(bytes[i * 4]), G = Int(bytes[i * 4 + 1]), B = Int(bytes[i * 4 + 2])
            r[R >> 2] += 1
            g[G >> 2] += 1
            b[B >> 2] += 1
            l[min(255, (R * 54 + G * 183 + B * 19) >> 8) >> 2] += 1
        }
        // Raíz cuadrada: así se ven también las zonas con pocos píxeles.
        let all = r + g + b + l
        let peak = sqrtf(all.max() ?? 1)
        func norm(_ a: [Float]) -> [Float] { a.map { sqrtf($0) / max(peak, 1) } }
        return Histogram(red: norm(r), green: norm(g), blue: norm(b), luma: norm(l))
    }

    // MARK: Miniaturas de los perfiles

    private func makeThumbnails() {
        let proxy = self.proxy
        let luts = self.luts
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let e = proxy.extent
            let side = min(e.width, e.height)
            let square = proxy
                .cropped(to: CGRect(x: (e.width - side) / 2, y: (e.height - side) / 2, width: side, height: side))
                .atOrigin()
            let scale = 150 / side
            let base = square.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            func ui(_ image: CIImage) -> UIImage? {
                EditorModel.context.createCGImage(image, from: base.extent, format: .RGBA8,
                                                  colorSpace: EditorModel.outputSpace).map { UIImage(cgImage: $0) }
            }
            let baseThumb = ui(base)
            DispatchQueue.main.async { self?.baseThumb = baseThumb }
            var thumbs: [String: UIImage] = [:]
            for lut in luts {
                if let img = ui(lut.apply(to: base, intensity: 0.8)) { thumbs[lut.name] = img }
            }
            DispatchQueue.main.async { self?.lutThumbs = thumbs }
        }
    }

    // MARK: Cambios, deshacer y rehacer

    func binding(_ keyPath: WritableKeyPath<EditSettings, Float>) -> Binding<Float> {
        Binding(get: { self.settings[keyPath: keyPath] },
                set: { self.settings[keyPath: keyPath] = $0 })
    }

    /// Guarda el estado actual en el historial (al soltar un slider, pulsar un botón…).
    func commit() {
        let clamped = cropLayout.offset
        if clamped != settings.geometry.offset { settings.geometry.offset = clamped }
        guard settings != history[historyIndex] else { return }
        history.removeSubrange((historyIndex + 1)...)
        history.append(settings)
        if history.count > 120 { history.removeFirst() }
        historyIndex = history.count - 1
        updateUndo()
    }

    func undo() {
        guard historyIndex > 0 else { return }
        historyIndex -= 1
        settings = history[historyIndex]
        updateUndo()
    }

    func redo() {
        guard historyIndex < history.count - 1 else { return }
        historyIndex += 1
        settings = history[historyIndex]
        updateUndo()
    }

    private func updateUndo() {
        canUndo = historyIndex > 0
        canRedo = historyIndex < history.count - 1
    }

    func selectLUT(_ name: String?) {
        guard settings.tone.lutName != name else { return }
        settings.tone.lutName = name
        if let name {
            settings.tone.lutAmount = Float(
                (UserDefaults.standard.object(forKey: "intensity.\(name)") as? Double) ?? CameraModel.defaultIntensity)
        }
        commit()
    }

    // MARK: Recorte

    /// Tamaño de la foto ya girada 90° las veces que toque.
    var rotatedSize: CGSize {
        settings.geometry.quarterTurns % 2 == 1
            ? CGSize(width: proxySize.height, height: proxySize.width)
            : proxySize
    }

    var cropLayout: (angle: CGFloat, rect: CGRect, offset: SIMD2<Float>) {
        EditPipeline.cropLayout(size: rotatedSize, settings.geometry)
    }

    /// Ancho / alto de la foto final.
    var outputAspect: CGFloat {
        let r = cropLayout.rect
        return r.width / max(r.height, 1)
    }

    /// Arrastrar la foto dentro del recorte. `displayWidth`: ancho en pantalla del recorte (puntos).
    func pan(from base: SIMD2<Float>, translation: CGSize, displayWidth: CGFloat) {
        let layout = cropLayout
        let size = rotatedSize
        let pxPerPoint = layout.rect.width / max(displayWidth, 1)
        var o = base
        o.x -= Float(translation.width * pxPerPoint / size.width)
        o.y += Float(translation.height * pxPerPoint / size.height)
        settings.geometry.offset = EditPipeline.clampOffset(o, size: size, crop: layout.rect.size, angle: layout.angle)
    }

    func rotate() {
        settings.geometry.quarterTurns = (settings.geometry.quarterTurns + 1) % 4
        settings.geometry.offset = .zero
        commit()
    }

    func flip() {
        settings.geometry.flipped.toggle()
        settings.geometry.offset.x = -settings.geometry.offset.x
        commit()
    }

    // MARK: Auto

    /// Ajuste automático de luz y balance de blancos, suave (como punto de partida).
    func auto() {
        var t = settings.tone
        let s = stats
        t.exposure = s.exposure
        t.contrast = 0.1
        t.highlights = s.highlights
        t.shadows = s.shadows
        t.whites = s.whites
        t.blacks = s.blacks
        t.temperature = s.temperature
        t.tint = s.tint
        t.vibrance = max(t.vibrance, 0.15)
        settings.tone = t
        commit()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: Guardar

    /// Revela la foto a tamaño completo y la guarda como foto nueva. `completion(miniatura)` en el hilo principal.
    func save(completion: @escaping (UIImage?) -> Void) {
        guard !saving else { return }
        saving = true
        let s = settings
        let source = self.source
        let properties = self.properties
        let proxy = self.proxy
        let seed = self.seed
        let chosenLUT = lut(named: s.tone.lutName)

        DispatchQueue.global(qos: .userInitiated).async {
            func fail(_ error: Error) {
                DispatchQueue.main.async {
                    self.saving = false
                    self.message = error.localizedDescription
                    completion(nil)
                }
            }
            do {
                let cube = s.tone.isIdentity ? nil : ColorEngine.makeCube(s.tone, lut: chosenLUT, size: EditorModel.exportCube)
                var image = EditPipeline.apply(source, settings: s, cube: cube, cubeSize: EditorModel.exportCube, seed: seed)
                image = image.settingProperties(PhotoProcessor.uprightProperties(properties, size: image.extent.size))
                let data = try PhotoProcessor.encode(image, colorSpace: EditorModel.outputSpace, context: EditorModel.context)

                let small = EditPipeline.apply(proxy, settings: s, cube: cube, cubeSize: EditorModel.exportCube, seed: seed)
                let k = 240 / max(small.extent.width, small.extent.height)
                let thumbImage = small.transformed(by: CGAffineTransform(scaleX: k, y: k))
                let thumb = EditorModel.context.createCGImage(thumbImage, from: thumbImage.extent)
                    .map { UIImage(cgImage: $0) } ?? UIImage()

                PhotoProcessor.addToLibrary(.photo(data)) { error in
                    if let error { fail(error); return }
                    DispatchQueue.main.async {
                        self.saving = false
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        completion(thumb)
                    }
                }
            } catch {
                fail(error)
            }
        }
    }
}

// MARK: - Datos para el botón Auto

private struct AutoStats {
    var exposure: Float = 0
    var highlights: Float = 0
    var shadows: Float = 0
    var whites: Float = 0
    var blacks: Float = 0
    var temperature: Float = 0
    var tint: Float = 0

    init(proxy: CIImage, context: CIContext) {
        let e = proxy.extent
        let scale = min(1, 256 / max(e.width, e.height))
        let small = proxy.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = max(1, Int(small.extent.width)), h = max(1, Int(small.extent.height))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small.atOrigin(), toBitmap: &bytes, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        let n = w * h
        var lumas = [Float](repeating: 0, count: n)
        var sum = SIMD3<Float>(repeating: 0)
        var count: Float = 0
        for i in 0..<n {
            let c = SIMD3<Float>(Float(bytes[i * 4]), Float(bytes[i * 4 + 1]), Float(bytes[i * 4 + 2])) / 255
            let lin = SIMD3(ColorEngine.toLin(c.x), ColorEngine.toLin(c.y), ColorEngine.toLin(c.z))
            let y = simd_dot(lin, ColorEngine.lumaWeights)
            lumas[i] = y
            // Para el balance de blancos: tonos medios y poco saturados (lo que "debería" ser gris).
            let mx = max(c.x, max(c.y, c.z)), mn = min(c.x, min(c.y, c.z))
            let l = ColorEngine.toGam(y)
            if l > 0.12, l < 0.92, mx > 0, (mx - mn) / mx < 0.45 {
                sum += lin
                count += 1
            }
        }
        lumas.sort()
        func pct(_ p: Float) -> Float { lumas[min(n - 1, max(0, Int(Float(n - 1) * p)))] }

        // Exposición: medio tono hacia ≈0,42, sin pasarse.
        let median = max(pct(0.5), 1e-4)
        var ev = log2f(ColorEngine.toLin(0.42) / median) * 0.7
        ev = min(max(ev, -1.5), 1.5)
        if abs(ev) < 0.08 { ev = 0 }
        exposure = (ev * 20).rounded() / 20

        let gain = exp2f(ev)
        func after(_ y: Float) -> Float { min(ColorEngine.toGam(y * gain), 1.2) }
        let p01 = after(pct(0.005)), p05 = after(pct(0.05)), p98 = after(pct(0.98)), p995 = after(pct(0.995))

        highlights = p98 > 0.9 ? -0.4 : -0.15
        shadows = p05 < 0.1 ? 0.3 : 0.12
        whites = min(max((0.96 - p995) * 1.4, -0.3), 0.4)
        blacks = min(max(-(p01 - 0.025) * 2.5, -0.4), 0.2)

        if count > Float(n) * 0.05 {
            let m = sum / count
            let t = log2f(max(m.z, 1e-4) / max(m.x, 1e-4)) / 0.64 * 0.5
            temperature = min(max(t, -0.4), 0.4)
            let tn = -log2f(max((m.x + m.z) / 2, 1e-4) / max(m.y, 1e-4)) / 0.22 * 0.5
            tint = min(max(tn, -0.3), 0.3)
        }
        func round2(_ v: Float) -> Float { (v * 100).rounded() / 100 }
        highlights = round2(highlights)
        shadows = round2(shadows)
        whites = round2(whites)
        blacks = round2(blacks)
        temperature = round2(temperature)
        tint = round2(tint)
    }
}
