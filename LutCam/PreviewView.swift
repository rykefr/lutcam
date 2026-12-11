import CoreImage
import MetalKit
import SwiftUI

/// Dibuja en pantalla el último fotograma de la cámara (ya con el LUT aplicado) usando Metal.
final class PreviewRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let context: CIContext?
    private let lock = NSLock()
    private var latest: CIImage?
    private var hasNewFrame = false
    /// false: rellena la vista (cámara). true: la imagen entera, con bandas negras (editor).
    let fit: Bool

    private static let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(fit: Bool = false) {
        self.fit = fit
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        self.queue = device?.makeCommandQueue()
        if let device {
            self.context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false, .name: "preview"])
        } else {
            self.context = nil
        }
        super.init()
    }

    func update(_ image: CIImage) {
        lock.lock()
        latest = image
        hasNewFrame = true
        lock.unlock()
    }

    /// Si cambia el tamaño de la vista, vuelve a dibujar el último fotograma.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lock.lock()
        if latest != nil { hasNewFrame = true }
        lock.unlock()
    }

    func draw(in view: MTKView) {
        lock.lock()
        let image = hasNewFrame ? latest : nil
        hasNewFrame = false
        lock.unlock()

        guard let image, let context, let queue,
              let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let size = view.drawableSize
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, size.width > 0, size.height > 0 else { return }

        // Rellenar la vista manteniendo proporción (la vista ya es 3:4 como el sensor),
        // o en el editor, que se vea la foto entera.
        let scale = fit
            ? min(size.width / extent.width, size.height / extent.height)
            : max(size.width / extent.width, size.height / extent.height)
        var output = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        output = output.transformed(by: CGAffineTransform(
            translationX: (size.width - output.extent.width) / 2,
            y: (size.height - output.extent.height) / 2))

        let destination = CIRenderDestination(
            width: Int(size.width),
            height: Int(size.height),
            pixelFormat: view.colorPixelFormat,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { drawable.texture })
        destination.colorSpace = PreviewRenderer.outputSpace

        do {
            _ = try context.startTask(toClear: destination)
            _ = try context.startTask(toRender: output, to: destination)
        } catch {
            return
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct PreviewView: UIViewRepresentable {
    let renderer: PreviewRenderer
    var fps = 30

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = fps
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.autoResizeDrawable = true
        view.backgroundColor = .black
        view.isOpaque = true
        view.delegate = renderer
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
