import AVKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var camera: CameraModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var pinchBase: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusID = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                    .frame(height: 52)
                viewfinder
                Spacer(minLength: 12)
                controls
            }
            .padding(.bottom, 10)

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
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipped()
    }

    // MARK: Controles

    private var controls: some View {
        VStack(spacing: 20) {
            zoomBar
            intensityBar
            HStack {
                thumbnailButton
                Spacer()
                shutterButton
                Spacer()
                Color.clear.frame(width: 56, height: 56)
            }
            .padding(.horizontal, 30)
        }
    }

    private var zoomBar: some View {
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
        .frame(height: 40)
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
