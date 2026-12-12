import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var camera: CameraModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var pinchBase: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusID = 0
    @State private var showFX = false
    @State private var showVideoSettings = false
    @State private var pickerShown = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var editor: EditorModel?
    @State private var opening = false
    /// Gesto en el visor: horizontal cambia de LUT, vertical la intensidad. Se decide al empezar a mover el dedo.
    @State private var dragAxis: Axis?
    @State private var dragStartIntensity = 0.0
    @State private var showIntensityHUD = false
    @State private var hudID = 0
    @State private var showLUTList = false

    private static let haptic = UISelectionFeedbackGenerator()

    private let headerHeight: CGFloat = 52
    private var tall: Bool { camera.mode == .video || camera.aspect == .sixteenNine }
    /// Ancho / alto del visor en vertical.
    private var viewRatio: CGFloat { camera.mode == .video ? 9.0 / 16.0 : camera.aspect.portraitRatio }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // En 4:3 el visor va debajo de la cabecera; en 16:9 ocupa casi toda la pantalla
            // y la cabecera y los controles van encima, como en la cámara del iPhone.
            GeometryReader { geo in
                ZStack(alignment: .top) {
                    viewfinder
                        .frame(width: geo.size.width, height: geo.size.width / viewRatio)
                        .clipped()
                        .padding(.top, tall ? 0 : headerHeight)

                    VStack(spacing: 0) {
                        header
                            .frame(height: headerHeight)
                            .background(tall ? Color.black.opacity(0.35) : Color.clear)
                        Spacer(minLength: 0)
                        controls
                            .padding(.top, 16)
                            .padding(.bottom, 10)
                            .background {
                                if tall {
                                    LinearGradient(colors: [.clear, .black.opacity(0.65)],
                                                   startPoint: .top, endPoint: .bottom)
                                }
                            }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .animation(.easeInOut(duration: 0.25), value: camera.aspect)
                .animation(.easeInOut(duration: 0.25), value: camera.mode)
            }

            if camera.cameraDenied {
                deniedView
            }

            if opening {
                ZStack {
                    Color.black.opacity(0.7).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text("Abriendo foto…")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .modifier(VolumeButtonShutter { if editor == nil, !opening { camera.shutterPressed() } })
        .onAppear { camera.start() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: if editor == nil, !opening { camera.start() }
            case .background: camera.stop()
            default: break
            }
        }
        .photosPicker(isPresented: $pickerShown, selection: $pickedItem, matching: .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            pickedItem = nil
            openEditor(item)
        }
        .sheet(isPresented: $showLUTList) {
            LUTListView(camera: camera)
        }
        .fullScreenCover(item: $editor, onDismiss: { camera.start() }) { model in
            EditorView(editor: model) { thumb in
                if let thumb { camera.setThumbnail(thumb) }
                editor = nil
            }
        }
        .alert("Aviso", isPresented: Binding(
            get: { camera.message != nil },
            set: { if !$0 { camera.message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(camera.message ?? "")
        }
    }

    // MARK: Cabecera: nombre del LUT

    private var header: some View {
        HStack {
            Button { camera.previousLUT() } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            Spacer()
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    // Toca el nombre → lista de LUTs (y añadir los tuyos).
                    Button { showLUTList = true } label: {
                        HStack(spacing: 4) {
                            Text(camera.currentLUT?.name ?? "Cargando…")
                                .font(.system(size: 17, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .foregroundStyle(.white)
                    }
                    .disabled(camera.recording)
                    if camera.currentLUT != nil {
                        // Doble toque en el % → vuelve al 40 %.
                        Text("\(percent)%")
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.yellow)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                camera.intensity = CameraModel.defaultIntensity
                                flashIntensityHUD()
                            }
                    }
                }
                if camera.luts.count <= 30 {
                    HStack(spacing: 5) {
                        ForEach(camera.luts.indices, id: \.self) { i in
                            Circle()
                                .fill(i == camera.lutIndex ? Color.yellow : Color.white.opacity(0.3))
                                .frame(width: 5, height: 5)
                        }
                    }
                } else {
                    Text("\(camera.lutIndex + 1) / \(camera.luts.count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer()
            Button { camera.nextLUT() } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
        }
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 12)
    }

    // MARK: Visor

    private var viewfinder: some View {
        GeometryReader { geo in
            ZStack {
                PreviewView(renderer: camera.renderer, fps: 60)

                if let p = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.yellow, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(p)
                        .allowsHitTesting(false)
                }

                intensityHUD
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, 18)
                    .opacity(showIntensityHUD ? 1 : 0)
                    .animation(.easeOut(duration: showIntensityHUD ? 0.1 : 0.4), value: showIntensityHUD)
                    .allowsHitTesting(false)

                Color.black
                    .opacity(camera.shutterFlash ? 0.85 : 0)
                    .animation(.easeOut(duration: 0.12), value: camera.shutterFlash)
                    .allowsHitTesting(false)

                // Fundido al cambiar entre cámara trasera y frontal.
                Color.black
                    .opacity(camera.switching ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: camera.switching)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                camera.focus(at: location, in: geo.size)
                focusPoint = location
                focusID += 1
                let current = focusID
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    if focusID == current { focusPoint = nil }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        guard pinchBase == nil else { return }
                        if dragAxis == nil {
                            let dx = value.translation.width, dy = value.translation.height
                            dragAxis = abs(dy) > abs(dx) ? .vertical : .horizontal
                            if dragAxis == .vertical {
                                dragStartIntensity = camera.intensity
                                Self.haptic.prepare()
                                hudID += 1
                                showIntensityHUD = true
                            }
                        }
                        guard dragAxis == .vertical else { return }
                        // Como el volumen: arriba más, abajo menos. Recorrer ~60 % del visor va de 0 a 100.
                        let span = max(Double(geo.size.height) * 0.6, 240)
                        let raw = dragStartIntensity - Double(value.translation.height) / span
                        let next = (min(1, max(0, raw)) * 100).rounded() / 100
                        guard next != camera.intensity else { return }
                        let oldStep = Int((camera.intensity * 100).rounded()) / 10
                        let newStep = Int((next * 100).rounded()) / 10
                        camera.intensity = next
                        if newStep != oldStep || next == 0 || next == 1 { Self.haptic.selectionChanged() }
                    }
                    .onEnded { value in
                        let axis = dragAxis
                        dragAxis = nil
                        if axis == .vertical {
                            hideIntensityHUD()
                            return
                        }
                        guard pinchBase == nil else { return }
                        let dx = value.translation.width
                        guard abs(dx) > abs(value.translation.height), abs(dx) > 50 else { return }
                        if dx < 0 { camera.nextLUT() } else { camera.previousLUT() }
                    }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        if pinchBase == nil {
                            pinchBase = camera.zoomFactor
                            // Si el primer dedo ya estaba cambiando la intensidad, se deja como estaba.
                            if dragAxis == .vertical {
                                camera.intensity = dragStartIntensity
                                hideIntensityHUD()
                            }
                        }
                        camera.setZoom((pinchBase ?? 1) * scale, animated: false)
                    }
                    .onEnded { _ in pinchBase = nil }
            )
        }
    }

    // MARK: Editor

    private func openEditor(_ item: PhotosPickerItem) {
        opening = true
        camera.stop()
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            await MainActor.run {
                guard let data else {
                    opening = false
                    camera.message = "No se pudo abrir la foto."
                    camera.start()
                    return
                }
                EditorModel.open(data: data, luts: camera.luts) { model in
                    opening = false
                    if let model {
                        editor = model
                    } else {
                        camera.message = "No se pudo abrir la foto."
                        camera.start()
                    }
                }
            }
        }
    }

    // MARK: Controles

    private var controls: some View {
        VStack(spacing: 16) {
            if showFX {
                fxPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if showVideoSettings && camera.mode == .video {
                videoPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            zoomBar
            modeRow
            HStack {
                thumbnailButton
                Spacer()
                shutterButton
                Spacer()
                flipButton
            }
            .padding(.horizontal, 30)
        }
    }

    private var zoomBar: some View {
        HStack(spacing: 0) {
            Group {
                if camera.mode == .video { videoButton } else { aspectButton }
            }
            .frame(width: 64, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                ForEach(camera.zoomStops) { stop in
                    let active = camera.isActive(stop)
                    Button { camera.setZoom(stop.factor) } label: {
                        Text(active ? "\(camera.zoomLabel)×" : stop.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(active ? Color.yellow : Color.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(active ? 0.18 : 0.1)))
                    }
                }
            }
            Spacer(minLength: 0)
            fxButton
                .frame(width: 64, alignment: .trailing)
        }
        .frame(height: 40)
        .padding(.horizontal, 24)
    }

    /// 4:3 ↔ 16:9
    private var aspectButton: some View {
        Button { camera.toggleAspect() } label: {
            Text(camera.aspect.rawValue)
                .font(.system(size: 13, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 52, height: 30)
                .background(Capsule().fill(Color.white.opacity(0.1)))
                .overlay(Capsule().stroke(Color.white.opacity(0.5), lineWidth: 1))
        }
    }

    /// Resolución y fps del vídeo, p. ej. "4K·30". Abre/cierra el panel para cambiarlos.
    private var videoButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                showVideoSettings.toggle()
                if showVideoSettings { showFX = false }
            }
        } label: {
            Text("\(camera.activeVideo.resolution.rawValue)·\(camera.activeVideo.fps)")
                .font(.system(size: 12, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 60, height: 30)
                .background(Capsule().fill(Color.white.opacity(showVideoSettings ? 0.3 : 0.1)))
                .overlay(Capsule().stroke(Color.white.opacity(0.5), lineWidth: 1))
        }
        .disabled(camera.recording)
    }

    private var videoPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("Calidad")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 62, alignment: .leading)
                ForEach(VideoResolution.allCases) { res in
                    chip(res == .uhd ? "4K" : "1080p", selected: camera.videoResolution == res) {
                        camera.setVideo(resolution: res)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text("FPS")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 62, alignment: .leading)
                ForEach(VideoSettings.frameRates, id: \.self) { fps in
                    chip("\(fps)", selected: camera.videoFPS == fps) { camera.setVideo(fps: fps) }
                }
                Spacer(minLength: 0)
            }
            if camera.activeVideo.resolution != camera.videoResolution || camera.activeVideo.fps != camera.videoFPS {
                Text("Esta cámara no llega a \(camera.videoResolution.rawValue) a \(camera.videoFPS) fps: graba a \(camera.activeVideo.resolution.rawValue) a \(camera.activeVideo.fps) fps.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.6)))
        .padding(.horizontal, 12)
        .disabled(camera.recording)
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(selected ? Color.black : Color.white)
                .frame(minWidth: 44)
                .padding(.horizontal, 6)
                .frame(height: 30)
                .background(Capsule().fill(selected ? Color.yellow : Color.white.opacity(0.12)))
        }
    }

    /// "Editar" a la izquierda; FOTO / VÍDEO en el centro (o el tiempo de grabación).
    private var modeRow: some View {
        ZStack {
            if let start = camera.recordingStart {
                RecordingTimer(start: start)
            } else {
                HStack(spacing: 24) {
                    modeButton("FOTO", .photo)
                    modeButton("VÍDEO", .video)
                }
            }
            HStack {
                editButton
                Spacer()
            }
        }
        .frame(height: 30)
        .padding(.horizontal, 24)
    }

    private func modeButton(_ title: String, _ mode: CaptureMode) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                showVideoSettings = false
                camera.setMode(mode)
            }
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .kerning(1)
                .foregroundStyle(camera.mode == mode ? Color.yellow : Color.white.opacity(0.75))
                .frame(height: 30)
        }
        .disabled(camera.switching)
    }

    /// Abre la galería para editar una foto.
    private var editButton: some View {
        Button { pickerShown = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                Text("Editar")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Capsule().fill(Color.white.opacity(0.1)))
        }
        .opacity(camera.recording ? 0 : 1)
        .disabled(camera.recording || opening)
    }

    /// Abre/cierra los ajustes de grano y bloom. Amarillo si hay alguno activo.
    private var fxButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                showFX.toggle()
                if showFX { showVideoSettings = false }
            }
        } label: {
            let active = !camera.look.isOff
            Image(systemName: "camera.filters")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(active ? Color.black : Color.white)
                .frame(width: 52, height: 30)
                .background(Capsule().fill(active ? Color.yellow : Color.white.opacity(showFX ? 0.3 : 0.1)))
                .overlay(Capsule().stroke(Color.white.opacity(active ? 0 : 0.5), lineWidth: 1))
        }
    }

    /// Grano (cantidad y tamaño) y bloom. Doble toque en el % → lo deja como al principio.
    private var fxPanel: some View {
        VStack(spacing: 6) {
            fxRow("Grano", value: $camera.look.grain, reset: 0)
            fxRow("Tamaño", value: $camera.look.grainSize, reset: FilmLook.defaultGrainSize)
                .opacity(camera.look.grain < 0.005 ? 0.45 : 1)
            fxRow("Bloom", value: $camera.look.bloom, reset: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.6)))
        .padding(.horizontal, 12)
    }

    private func fxRow(_ title: String, value: Binding<Float>, reset: Float) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 62, alignment: .leading)
            Slider(value: value, in: 0...1)
                .tint(.yellow)
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .font(.system(size: 14, weight: .medium).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 44, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { value.wrappedValue = reset }
        }
        .frame(height: 30)
    }

    /// Cámara trasera ↔ frontal (selfie).
    private var flipButton: some View {
        Button { camera.switchCamera() } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .rotationEffect(.degrees(camera.position == .front ? 180 : 0))
                .animation(.easeInOut(duration: 0.3), value: camera.position)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Color.white.opacity(0.1)))
        }
        .disabled(camera.switching || camera.recording)
    }

    // MARK: Intensidad (deslizar arriba/abajo en el visor)

    private var percent: Int { Int((camera.intensity * 100).rounded()) }

    /// Barra vertical tipo volumen del iPhone, a la derecha del visor, mientras se desliza.
    private var intensityHUD: some View {
        VStack(spacing: 10) {
            Text("\(percent)%")
                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 3)
            ZStack(alignment: .bottom) {
                Capsule().fill(.ultraThinMaterial)
                Capsule()
                    .fill(Color.yellow)
                    .frame(height: 190 * camera.intensity)
            }
            .frame(width: 10, height: 190)
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.35), radius: 4)
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 3)
        }
    }

    private func hideIntensityHUD() {
        hudID += 1
        let current = hudID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if hudID == current { showIntensityHUD = false }
        }
    }

    private func flashIntensityHUD() {
        showIntensityHUD = true
        hideIntensityHUD()
    }

    private var shutterButton: some View {
        Button { camera.shutterPressed() } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
                if camera.mode == .photo {
                    Circle().fill(Color.white).frame(width: 64, height: 64)
                } else {
                    // Vídeo: círculo rojo; grabando, cuadrado rojo (como la cámara del iPhone).
                    RoundedRectangle(cornerRadius: camera.recording ? 6 : 32)
                        .fill(Color.red)
                        .frame(width: camera.recording ? 30 : 64, height: camera.recording ? 30 : 64)
                        .animation(.easeInOut(duration: 0.2), value: camera.recording)
                }
            }
        }
        .buttonStyle(ShutterStyle())
    }

    private var thumbnailButton: some View {
        Button {
            if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.1))
                if let thumb = camera.thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                }
                if camera.savingCount > 0 {
                    Color.black.opacity(0.4)
                    ProgressView().tint(.white)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var deniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.system(size: 40))
            Text("LUT Cam necesita acceso a la cámara.")
                .font(.headline)
            Button("Abrir Ajustes") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

/// Tiempo de grabación (mm:ss).
/// Todos los LUTs: tocar uno lo pone; "Añadir" importa archivos .cube desde Archivos;
/// los tuyos se borran deslizando a la izquierda.
private struct LUTListView: View {
    @ObservedObject var camera: CameraModel
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var busy = false
    @State private var notice: String?

    private var builtIn: [LUT] { camera.luts.filter { !$0.isCustom } }
    private var custom: [LUT] { camera.luts.filter { $0.isCustom } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { importing = true } label: {
                        HStack {
                            Label("Añadir LUT (.cube)", systemImage: "plus.circle.fill")
                            Spacer()
                            if busy { ProgressView() }
                        }
                    }
                    .disabled(busy)
                } footer: {
                    Text("Elige uno o varios archivos .cube desde Archivos (iCloud, descargas…). Se guardan dentro de la app.")
                }

                Section {
                    if custom.isEmpty {
                        Text("Aún no has añadido ninguno.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(custom) { lut in row(lut) }
                        .onDelete { offsets in
                            let doomed = offsets.map { custom[$0] }
                            doomed.forEach { camera.deleteLUT($0) }
                        }
                } header: {
                    Text("Mis LUTs")
                } footer: {
                    if !custom.isEmpty { Text("Desliza a la izquierda para borrar uno.") }
                }

                Section("Incluidos") {
                    ForEach(builtIn) { lut in row(lut) }
                }
            }
            .navigationTitle("LUTs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                busy = true
                camera.importLUTs(from: urls) { added, failed in
                    busy = false
                    if failed.isEmpty {
                        dismiss()
                    } else {
                        let list = failed.joined(separator: ", ")
                        notice = added > 0
                            ? "Añadidos \(added). No se pudieron leer: \(list). Tienen que ser LUTs 3D en formato .cube."
                            : "No se pudo leer: \(list). Tiene que ser un LUT 3D en formato .cube."
                    }
                }
            }
            .alert("Aviso", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func row(_ lut: LUT) -> some View {
        Button {
            if let i = camera.luts.firstIndex(where: { $0 === lut }) { camera.selectLUT(at: i) }
            dismiss()
        } label: {
            HStack {
                Text(lut.name).foregroundStyle(.primary)
                Spacer()
                if camera.currentLUT === lut {
                    Image(systemName: "checkmark").foregroundStyle(Color.yellow)
                }
            }
        }
    }
}

private struct RecordingTimer: View {
    let start: Date

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let total = max(0, Int(context.date.timeIntervalSince(start)))
            let text = total >= 3600
                ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                : String(format: "%02d:%02d", total / 60, total % 60)
            HStack(spacing: 7) {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(text)
            }
            .font(.system(size: 15, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Capsule().fill(Color.red.opacity(0.35)))
        }
    }
}

private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Botones de volumen como disparador (iOS 18+).
private struct VolumeButtonShutter: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onCameraCaptureEvent { event in
                if event.phase == .ended { action() }
            }
        } else {
            content
        }
    }
}
