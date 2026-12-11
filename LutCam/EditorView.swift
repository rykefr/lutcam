import SwiftUI
import simd

enum EditorTab: String, CaseIterable, Identifiable {
    case profiles = "Perfiles"
    case light = "Luz"
    case color = "Color"
    case mix = "Mezcla"
    case grading = "Gradación"
    case detail = "Detalle"
    case effects = "Efectos"
    case crop = "Recortar"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .profiles: return "camera.filters"
        case .light: return "sun.max"
        case .color: return "thermometer.medium"
        case .mix: return "drop.halffull"
        case .grading: return "circle.circle"
        case .detail: return "triangle"
        case .effects: return "sparkles"
        case .crop: return "crop.rotate"
        }
    }
}

struct EditorView: View {
    @ObservedObject var editor: EditorModel
    /// Al cerrar: la miniatura de la foto guardada, o nil si se cancela.
    let onClose: (UIImage?) -> Void

    @State private var tab: EditorTab = .light
    @State private var confirmDiscard = false
    @State private var band = 0
    @State private var zone = 0
    @State private var pinchBase: Float?
    @State private var panBase: SIMD2<Float>?

    private let panelHeight: CGFloat = 252

    var body: some View {
        VStack(spacing: 0) {
            topBar
            imageArea
            panel
                .frame(height: panelHeight, alignment: .top)
                .padding(.top, 10)
            tabBar
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .confirmationDialog("¿Descartar los cambios?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Descartar", role: .destructive) { onClose(nil) }
            Button("Seguir editando", role: .cancel) {}
        }
        .alert("Aviso", isPresented: Binding(
            get: { editor.message != nil },
            set: { if !$0 { editor.message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editor.message ?? "")
        }
    }

    // MARK: Barra superior

    private var topBar: some View {
        HStack(spacing: 18) {
            Button {
                if editor.hasChanges { confirmDiscard = true } else { onClose(nil) }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            Spacer(minLength: 0)
            Button { editor.undo() } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 36, height: 40)
            }
            .disabled(!editor.canUndo)
            Button { editor.redo() } label: {
                Image(systemName: "arrow.uturn.forward").frame(width: 36, height: 40)
            }
            .disabled(!editor.canRedo)
            Button { editor.auto() } label: {
                Label("Auto", systemImage: "wand.and.stars")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            Spacer(minLength: 0)
            Button {
                editor.save { thumb in
                    if let thumb { onClose(thumb) }
                }
            } label: {
                ZStack {
                    Text("Guardar").opacity(editor.saving ? 0 : 1)
                    if editor.saving { ProgressView().tint(.black) }
                }
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Capsule().fill(Color.yellow))
            }
            .disabled(editor.saving)
        }
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 52)
    }

    // MARK: Foto

    private var imageArea: some View {
        GeometryReader { geo in
            let fitted = fittedSize(aspect: editor.outputAspect, in: geo.size)
            ZStack {
                PreviewView(renderer: editor.renderer, fps: 60)

                if tab == .crop {
                    CropGrid()
                        .frame(width: fitted.width, height: fitted.height)
                        .allowsHitTesting(false)
                }

                if editor.showOriginal {
                    VStack {
                        Text("Original")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.black.opacity(0.6)))
                            .padding(.top, 10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            // Mantén el dedo sobre la foto para ver la original.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !editor.showOriginal { editor.showOriginal = true } }
                    .onEnded { _ in editor.showOriginal = false },
                including: tab == .crop ? .none : .all
            )
            // En Recortar: arrastra para mover el encuadre y pellizca para acercar.
            .simultaneousGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if panBase == nil { panBase = editor.cropLayout.offset }
                        editor.pan(from: panBase ?? .zero, translation: value.translation, displayWidth: fitted.width)
                    }
                    .onEnded { _ in
                        panBase = nil
                        editor.commit()
                    },
                including: tab == .crop ? .all : .none
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        if pinchBase == nil { pinchBase = editor.settings.geometry.zoom }
                        editor.settings.geometry.zoom = min(5, max(1, (pinchBase ?? 1) * Float(scale)))
                    }
                    .onEnded { _ in
                        pinchBase = nil
                        editor.commit()
                    },
                including: tab == .crop ? .all : .none
            )
        }
        .padding(.horizontal, 6)
    }

    private func fittedSize(aspect: CGFloat, in size: CGSize) -> CGSize {
        guard aspect > 0, size.width > 0, size.height > 0 else { return .zero }
        if size.width / size.height > aspect {
            return CGSize(width: size.height * aspect, height: size.height)
        }
        return CGSize(width: size.width, height: size.width / aspect)
    }

    // MARK: Pestañas

    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(EditorTab.allCases) { item in
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { tab = item }
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: item.icon).font(.system(size: 18))
                                Text(item.rawValue).font(.system(size: 10, weight: .medium))
                            }
                            .foregroundStyle(tab == item ? Color.yellow : Color.white.opacity(0.75))
                            .frame(width: 62, height: 50)
                        }
                        .id(item)
                    }
                }
                .padding(.horizontal, 8)
            }
            .onChange(of: tab) { _, value in
                withAnimation { proxy.scrollTo(value, anchor: .center) }
            }
        }
        .frame(height: 56)
    }

    @ViewBuilder
    private var panel: some View {
        VStack(spacing: 0) {
            switch tab {
            case .profiles: profilesPanel
            case .light: lightPanel
            case .color: colorPanel
            case .mix: mixPanel
            case .grading: gradingPanel
            case .detail: detailPanel
            case .effects: effectsPanel
            case .crop: cropPanel
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
    }

    private func slider(_ title: String, _ keyPath: WritableKeyPath<EditSettings, Float>,
                        range: ClosedRange<Float> = -1...1, defaultValue: Float = 0,
                        format: @escaping (Float) -> String = EditSlider.signedPercent,
                        track: [Color]? = nil) -> some View {
        EditSlider(title: title, value: editor.binding(keyPath), range: range, defaultValue: defaultValue,
                   format: format, track: track) { editor.commit() }
    }

    private func resetButton(_ action: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Restablecer") {
                action()
                editor.commit()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.6))
        }
        .frame(height: 18)
    }

    // MARK: Perfiles (LUTs)

    private var profilesPanel: some View {
        VStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    profileItem(name: nil, title: "Ninguno", image: editor.baseThumb)
                    ForEach(editor.luts) { lut in
                        profileItem(name: lut.name, title: lut.name, image: editor.lutThumbs[lut.name])
                    }
                }
                .padding(.vertical, 2)
            }
            slider("Intensidad", \.tone.lutAmount, range: 0...1, defaultValue: Float(CameraModel.defaultIntensity),
                   format: EditSlider.percent)
                .disabled(editor.settings.tone.lutName == nil)
                .opacity(editor.settings.tone.lutName == nil ? 0.4 : 1)
            Text("Mantén el dedo sobre la foto para ver la original.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    private func profileItem(name: String?, title: String, image: UIImage?) -> some View {
        let selected = editor.settings.tone.lutName == name
        return Button { editor.selectLUT(name) } label: {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08))
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .frame(width: 68, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.yellow : .clear, lineWidth: 2))
                Text(title)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.yellow : Color.white.opacity(0.8))
                    .lineLimit(1)
                    .frame(width: 70)
            }
        }
    }

    // MARK: Luz

    private var lightPanel: some View {
        VStack(spacing: 0) {
            HistogramView(histogram: editor.histogram)
                .frame(height: 38)
                .padding(.bottom, 6)
            slider("Exposición", \.tone.exposure, range: -3...3, format: EditSlider.stops)
            slider("Contraste", \.tone.contrast)
            slider("Altas luces", \.tone.highlights)
            slider("Sombras", \.tone.shadows)
            slider("Blancos", \.tone.whites)
            slider("Negros", \.tone.blacks)
        }
    }

    // MARK: Color

    private var colorPanel: some View {
        VStack(spacing: 0) {
            resetButton {
                editor.settings.tone.temperature = 0
                editor.settings.tone.tint = 0
                editor.settings.tone.vibrance = 0
                editor.settings.tone.saturation = 0
            }
            slider("Temperatura", \.tone.temperature,
                   track: [Color(red: 0.25, green: 0.5, blue: 1), Color(white: 0.85), Color(red: 1, green: 0.8, blue: 0.2)])
            slider("Matiz", \.tone.tint,
                   track: [Color(red: 0.2, green: 0.85, blue: 0.3), Color(white: 0.85), Color(red: 0.95, green: 0.3, blue: 0.85)])
            slider("Intensidad", \.tone.vibrance)
            slider("Saturación", \.tone.saturation)
        }
    }

    // MARK: Mezcla de color (HSL)

    private static let bandNames = ["Rojo", "Naranja", "Amarillo", "Verde", "Aguamarina", "Azul", "Morado", "Magenta"]
    private static let bandHues: [Double] = [0, 30, 60, 120, 180, 225, 270, 315]

    private func hueColor(_ degrees: Double, saturation: Double = 0.85, brightness: Double = 1) -> Color {
        var h = degrees.truncatingRemainder(dividingBy: 360)
        if h < 0 { h += 360 }
        return Color(hue: h / 360, saturation: saturation, brightness: brightness)
    }

    private var mixPanel: some View {
        let hue = EditorView.bandHues[band]
        return VStack(spacing: 0) {
            HStack {
                ForEach(0..<8, id: \.self) { i in
                    Button { band = i } label: {
                        Circle()
                            .fill(hueColor(EditorView.bandHues[i]))
                            .frame(width: 26, height: 26)
                            .overlay(Circle().stroke(Color.white, lineWidth: band == i ? 2.5 : 0).padding(-4))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 40)
            HStack {
                Text(EditorView.bandNames[band])
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
                Button("Restablecer") {
                    editor.settings.tone.hslHue = Array(repeating: 0, count: 8)
                    editor.settings.tone.hslSat = Array(repeating: 0, count: 8)
                    editor.settings.tone.hslLum = Array(repeating: 0, count: 8)
                    editor.commit()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
            }
            .frame(height: 22)
            slider("Tono", \.tone.hslHue[band],
                   track: [hueColor(hue - 30), hueColor(hue), hueColor(hue + 30)])
            slider("Saturación", \.tone.hslSat[band],
                   track: [hueColor(hue, saturation: 0, brightness: 0.6), hueColor(hue)])
            slider("Luminancia", \.tone.hslLum[band],
                   track: [hueColor(hue, brightness: 0.25), hueColor(hue), hueColor(hue, saturation: 0.25)])
        }
    }

    // MARK: Gradación de color

    private var gradingPanel: some View {
        let zones: [(String, WritableKeyPath<EditSettings, GradeTone>)] = [
            ("Sombras", \.tone.gradeShadows), ("Medios", \.tone.gradeMidtones), ("Luces", \.tone.gradeHighlights),
        ]
        let path = zones[zone].1
        let defaultHue = EditSettings()[keyPath: path].hue
        let rainbow = stride(from: 0.0, through: 360.0, by: 45.0).map { hueColor($0) }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { i in
                    let tone = editor.settings[keyPath: zones[i].1]
                    Button { zone = i } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(tone.amount > 0.005 ? hueColor(Double(tone.hue), saturation: Double(0.3 + 0.7 * tone.amount)) : Color.white.opacity(0.25))
                                .frame(width: 12, height: 12)
                            Text(zones[i].0).font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(zone == i ? Color.black : Color.white)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Capsule().fill(zone == i ? Color.yellow : Color.white.opacity(0.1)))
                    }
                }
            }
            .frame(height: 42)
            slider("Tono", path.appending(path: \.hue), range: 0...360, defaultValue: defaultHue,
                   format: { "\(Int($0.rounded()))°" }, track: rainbow)
            slider("Intensidad", path.appending(path: \.amount), range: 0...1, format: EditSlider.percent)
            slider("Equilibrio", \.tone.gradeBalance)
            resetButton {
                let clean = ToneParams()
                editor.settings.tone.gradeShadows = clean.gradeShadows
                editor.settings.tone.gradeMidtones = clean.gradeMidtones
                editor.settings.tone.gradeHighlights = clean.gradeHighlights
                editor.settings.tone.gradeBalance = 0
            }
        }
    }

    // MARK: Detalle y efectos

    private var detailPanel: some View {
        VStack(spacing: 0) {
            resetButton {
                editor.settings.fx.texture = 0
                editor.settings.fx.clarity = 0
                editor.settings.fx.sharpen = 0
                editor.settings.fx.noise = 0
            }
            slider("Textura", \.fx.texture)
            slider("Claridad", \.fx.clarity)
            slider("Nitidez", \.fx.sharpen, range: 0...1, format: EditSlider.percent)
            slider("Reducir ruido", \.fx.noise, range: 0...1, format: EditSlider.percent)
        }
    }

    private var effectsPanel: some View {
        VStack(spacing: 0) {
            resetButton {
                editor.settings.tone.dehaze = 0
                editor.settings.fx.vignette = 0
                editor.settings.fx.grain = 0
                editor.settings.fx.grainSize = FilmLook.defaultGrainSize
                editor.settings.fx.bloom = 0
            }
            slider("Neblina", \.tone.dehaze)
            slider("Viñeta", \.fx.vignette)
            slider("Grano", \.fx.grain, range: 0...1, format: EditSlider.percent)
            slider("Tamaño grano", \.fx.grainSize, range: 0...1, defaultValue: FilmLook.defaultGrainSize,
                   format: EditSlider.percent)
                .opacity(editor.settings.fx.grain < 0.005 ? 0.45 : 1)
            slider("Bloom", \.fx.bloom, range: 0...1, format: EditSlider.percent)
        }
    }

    // MARK: Recortar

    private var cropPanel: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CropAspect.allCases) { aspect in
                        let selected = editor.settings.geometry.aspect == aspect
                        Button {
                            if selected, aspect != .original, aspect != .square {
                                editor.settings.geometry.swapped.toggle()
                            } else {
                                editor.settings.geometry.aspect = aspect
                                editor.settings.geometry.swapped = false
                            }
                            editor.settings.geometry.offset = .zero
                            editor.commit()
                        } label: {
                            Text(aspect.rawValue)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(selected ? Color.black : Color.white)
                                .padding(.horizontal, 14)
                                .frame(height: 30)
                                .background(Capsule().fill(selected ? Color.yellow : Color.white.opacity(0.1)))
                        }
                    }
                }
            }
            slider("Enderezar", \.geometry.straighten, range: -45...45, format: { String(format: "%.1f°", $0) })
            HStack(spacing: 0) {
                cropAction("Girar", icon: "rotate.right") { editor.rotate() }
                cropAction("Voltear", icon: "arrow.left.and.right.righttriangle.left.righttriangle.right") { editor.flip() }
                cropAction("Vertical/Horiz.", icon: "rectangle.portrait.rotate") {
                    editor.settings.geometry.swapped.toggle()
                    editor.settings.geometry.offset = .zero
                    editor.commit()
                }
                .disabled(editor.settings.geometry.aspect == .square)
                cropAction("Restablecer", icon: "arrow.counterclockwise") {
                    editor.settings.geometry = GeometryParams()
                    editor.commit()
                }
            }
            Text("Arrastra para mover el encuadre y pellizca para acercar.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    private func cropAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 18))
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 48)
        }
    }
}

// MARK: - Slider

/// Slider "relativo": arrastra en cualquier punto y el valor se mueve desde donde estaba (no salta).
/// Doble toque en el nombre o en el número → vuelve al valor por defecto.
struct EditSlider: View {
    let title: String
    @Binding var value: Float
    var range: ClosedRange<Float> = -1...1
    var defaultValue: Float = 0
    var format: (Float) -> String = EditSlider.signedPercent
    var track: [Color]?
    var onEnd: () -> Void = {}

    @State private var dragBase: Float?

    static func signedPercent(_ v: Float) -> String {
        let n = Int((v * 100).rounded())
        return n > 0 ? "+\(n)" : "\(n)"
    }

    static func percent(_ v: Float) -> String { "\(Int((v * 100).rounded()))" }

    static func stops(_ v: Float) -> String {
        let s = String(format: "%+.2f", v).replacingOccurrences(of: ".", with: ",")
        return abs(v) < 0.005 ? "0,00" : s
    }

    private var span: Float { range.upperBound - range.lowerBound }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 92, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { reset() }

            GeometryReader { geo in
                let thumb: CGFloat = 20
                let usable = max(geo.size.width - thumb, 1)
                let t = CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / span)
                let t0 = CGFloat((defaultValue - range.lowerBound) / span)
                ZStack(alignment: .leading) {
                    if let track {
                        Capsule()
                            .fill(LinearGradient(colors: track, startPoint: .leading, endPoint: .trailing))
                            .frame(height: 4)
                            .padding(.horizontal, thumb / 2)
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                            .frame(height: 3)
                            .padding(.horizontal, thumb / 2)
                        Rectangle()
                            .fill(Color.yellow)
                            .frame(width: abs(t - t0) * usable, height: 3)
                            .offset(x: thumb / 2 + min(t, t0) * usable)
                    }
                    Circle()
                        .fill(Color.white)
                        .frame(width: thumb, height: thumb)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .offset(x: t * usable)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if dragBase == nil { dragBase = value }
                            let delta = Float(g.translation.width / usable) * span
                            var v = min(max((dragBase ?? value) + delta, range.lowerBound), range.upperBound)
                            if abs(v - defaultValue) < span * 0.012 { v = defaultValue }
                            if v != value {
                                if v == defaultValue { UISelectionFeedbackGenerator().selectionChanged() }
                                value = v
                            }
                        }
                        .onEnded { _ in
                            dragBase = nil
                            onEnd()
                        }
                )
            }

            Text(format(value))
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(abs(value - defaultValue) > 0.0001 ? Color.yellow : Color.white.opacity(0.6))
                .frame(width: 46, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { reset() }
        }
        .frame(height: 34)
    }

    private func reset() {
        value = defaultValue
        UISelectionFeedbackGenerator().selectionChanged()
        onEnd()
    }
}

// MARK: - Histograma

struct HistogramView: View {
    let histogram: Histogram?

    var body: some View {
        Canvas { context, size in
            guard let h = histogram else { return }
            func shape(_ values: [Float]) -> Path {
                var path = Path()
                let n = values.count
                path.move(to: CGPoint(x: 0, y: size.height))
                for (i, v) in values.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(n - 1)
                    path.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(v))))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.closeSubpath()
                return path
            }
            context.blendMode = .plusLighter
            context.fill(shape(h.red), with: .color(Color(red: 1, green: 0.2, blue: 0.2).opacity(0.55)))
            context.fill(shape(h.green), with: .color(Color(red: 0.2, green: 1, blue: 0.3).opacity(0.55)))
            context.fill(shape(h.blue), with: .color(Color(red: 0.25, green: 0.45, blue: 1).opacity(0.6)))
            context.fill(shape(h.luma), with: .color(Color.white.opacity(0.18)))
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Cuadrícula de recorte (regla de los tercios)

struct CropGrid: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Path { p in
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3, y = h * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 0.7)
            Rectangle().stroke(Color.white.opacity(0.9), lineWidth: 1.5)
        }
    }
}
