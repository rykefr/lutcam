import AVKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var camera: CameraModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var pinchBase: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusID = 0
    @State private var showFX = false

    private let headerHeight: CGFloat = 52
    private var tall: Bool { camera.aspect == .sixteenNine }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // En 4:3 el visor va debajo de la cabecera; en 16:9 ocupa casi toda la pantalla
            // y la cabecera y los controles van encima, como en la cámara del iPhone.
            GeometryReader { geo in
                ZStack(alignment: .top) {
                    viewfinder
                        .frame(width: geo.size.width, height: geo.size.width / camera.aspect.portraitRatio)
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
            }

            if camera.cameraDenied {
                deniedView
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .modifier(VolumeButtonShutter { camera.capture() })
        .onAppear { camera.start() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: camera.start()
            case .background: camera.stop()
            default: break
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
                Text(camera.currentLUT?.name ?? "Cargando…")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    ForEach(camera.luts.indices, id: \.self) { i in
                        Circle()
                            .fill(i == camera.lutIndex ? Color.yellow : Color.white.opacity(0.3))
                            .frame(width: 5, height: 5)
                    }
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
                PreviewView(renderer: camera.renderer)

                if let p = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.yellow, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(p)
                        .allowsHitTesting(false)
                }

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
                DragGesture(minimumDistance: 25)
                    .onEnded { value in
                        let dx = value.translation.width
                        guard abs(dx) > abs(value.translation.height), abs(dx) > 50 else { return }
                        if dx < 0 { camera.nextLUT() } else { camera.previousLUT() }
                    }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        if pinchBase == nil { pinchBase = camera.zoomFactor }
                        camera.setZoom((pinchBase ?? 1) * scale, animated: false)
                    }
                    .onEnded { _ in pinchBase = nil }
            )
        }
    }

    // MARK: Controles

    private var controls: some View {
        VStack(spacing: 20) {
            if showFX {
                fxPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            zoomBar
            intensityBar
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
            aspectButton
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

    /// Abre/cierra los ajustes de grano y bloom. Amarillo si hay alguno activo.
    private var fxButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showFX.toggle() }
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
        .disabled(camera.switching)
    }

    private var intensityBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "circle.lefthalf.filled")
                .foregroundStyle(.white.opacity(0.7))
            Slider(value: $camera.intensity, in: 0...1)
                .tint(.yellow)
            Text("\(Int((camera.intensity * 100).rounded()))%")
                .font(.system(size: 15, weight: .medium).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 50, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { camera.intensity = CameraModel.defaultIntensity }
        }
        .padding(.horizontal, 24)
    }

    private var shutterButton: some View {
        Button { camera.capture() } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
                Circle().fill(Color.white).frame(width: 64, height: 64)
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
