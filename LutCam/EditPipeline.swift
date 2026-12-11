import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import UIKit
import simd

// MARK: - Ajustes del editor

/// Formatos de recorte. La proporción es ancho/alto en vertical; en fotos horizontales se gira sola.
enum CropAspect: String, CaseIterable, Identifiable {
    case original = "Original"
    case square = "1:1"
    case fourFive = "4:5"
    case threeFour = "3:4"
    case twoThree = "2:3"
    case nineSixteen = "9:16"

    var id: String { rawValue }

    private var portrait: CGFloat {
        switch self {
        case .original: return 1
        case .square: return 1
        case .fourFive: return 4.0 / 5.0
        case .threeFour: return 3.0 / 4.0
        case .twoThree: return 2.0 / 3.0
        case .nineSixteen: return 9.0 / 16.0
        }
    }

    /// Ancho/alto del recorte para una imagen de este tamaño.
    func ratio(for size: CGSize, swapped: Bool) -> CGFloat {
        var r: CGFloat
        if self == .original {
            r = size.width / max(size.height, 1)
        } else {
            r = size.width >= size.height ? 1 / portrait : portrait
        }
        if swapped { r = 1 / r }
        return r
    }
}

struct GeometryParams: Equatable {
    var quarterTurns = 0                 // giros de 90° a la derecha
    var flipped = false
    var straighten: Float = 0            // grados, -45…45
    var aspect: CropAspect = .original
    var swapped = false                  // recorte en la otra orientación
    var zoom: Float = 1                  // 1…5
    var offset = SIMD2<Float>(0, 0)      // centro del recorte, en fracción del ancho/alto

    var isIdentity: Bool { self == GeometryParams() }
}

struct EffectParams: Equatable {
    var texture: Float = 0
    var clarity: Float = 0
    var sharpen: Float = 0
    var noise: Float = 0
    var vignette: Float = 0
    var grain: Float = 0
    var grainSize: Float = FilmLook.defaultGrainSize
    var bloom: Float = 0
}

struct EditSettings: Equatable {
    var tone = ToneParams()
    var fx = EffectParams()
    var geometry = GeometryParams()
}

// MARK: - Procesado

enum EditPipeline {
    /// Ajuste de proporción para que la vista previa (pequeña) y la foto final se vean igual.
    private static let referenceShort: CGFloat = 3024

    /// Gira, voltea, endereza y recorta.
    static func geometry(_ input: CIImage, _ g: GeometryParams) -> CIImage {
        var image = input.atOrigin()
        if g.isIdentity { return image }

        for _ in 0..<((g.quarterTurns % 4 + 4) % 4) {
            image = image.oriented(.right).atOrigin()
        }
        if g.flipped { image = image.mirroredHorizontally() }

        let layout = cropLayout(size: image.extent.size, g)
        let W = image.extent.width, H = image.extent.height
        var rotated = image
        if abs(layout.angle) > 0.0001 {
            let t = CGAffineTransform(translationX: -W / 2, y: -H / 2)
                .concatenating(CGAffineTransform(rotationAngle: layout.angle))
                .concatenating(CGAffineTransform(translationX: W / 2, y: H / 2))
            rotated = image.clampedToExtent().transformed(by: t)
        }
        let rect = layout.rect
        return rotated.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    /// Ángulo (radianes, sentido de Core Image) y rectángulo de recorte, ya dentro de la imagen.
    static func cropLayout(size: CGSize, _ g: GeometryParams) -> (angle: CGFloat, rect: CGRect, offset: SIMD2<Float>) {
        let W = size.width, H = size.height
        let angle = -CGFloat(g.straighten) * .pi / 180
        let r = g.aspect.ratio(for: size, swapped: g.swapped)
        let c = abs(cos(angle)), s = abs(sin(angle))
        // El rectángulo más grande con esa proporción que cabe dentro de la foto girada.
        let hMax = min(W / (r * c + s), H / (r * s + c))
        let zoom = CGFloat(max(1, g.zoom))
        let h = (hMax / zoom).rounded(.down)
        let w = min((r * h).rounded(.down), W)
        let offset = clampOffset(g.offset, size: size, crop: CGSize(width: w, height: h), angle: angle)
        let cx = W / 2 + CGFloat(offset.x) * W
        let cy = H / 2 + CGFloat(offset.y) * H
        let rect = CGRect(x: (cx - w / 2).rounded(), y: (cy - h / 2).rounded(), width: max(w, 1), height: max(h, 1))
        return (angle, rect, offset)
    }

    /// Mueve el recorte lo más cerca posible de lo pedido sin salirse de la foto.
    static func clampOffset(_ wanted: SIMD2<Float>, size: CGSize, crop: CGSize, angle: CGFloat) -> SIMD2<Float> {
        let W = size.width, H = size.height
        func fits(_ dx: CGFloat, _ dy: CGFloat) -> Bool {
            let ca = cos(angle), sa = sin(angle)
            for sx in [-1.0, 1.0] as [CGFloat] {
                for sy in [-1.0, 1.0] as [CGFloat] {
                    let x = sx * crop.width / 2 + dx
                    let y = sy * crop.height / 2 + dy
                    let u = x * ca + y * sa
                    let v = -x * sa + y * ca
                    if abs(u) > W / 2 + 0.5 || abs(v) > H / 2 + 0.5 { return false }
                }
            }
            return true
        }
        func search(_ fit: (CGFloat) -> Bool) -> CGFloat {
            if fit(1) { return 1 }
            var lo: CGFloat = 0, hi: CGFloat = 1
            for _ in 0..<18 {
                let mid = (lo + hi) / 2
                if fit(mid) { lo = mid } else { hi = mid }
            }
            return lo
        }
        let wantX = CGFloat(wanted.x) * W
        let wantY = CGFloat(wanted.y) * H
        let ty = search { fits(0, wantY * $0) }
        let y = wantY * ty
        let tx = search { fits(wantX * $0, y) }
        let x = wantX * tx
        return SIMD2(Float(x / max(W, 1)), Float(y / max(H, 1)))
    }

    /// Todo el revelado. `cube` es el LUT 3D de ColorEngine (o nil si no hay cambios de color).
    static func apply(_ input: CIImage, settings: EditSettings, cube: Data?, cubeSize: Int, seed: CGPoint) -> CIImage {
        var image = geometry(input, settings.geometry)
        let extent = image.extent
        let short = min(extent.width, extent.height)
        let unit = short / referenceShort
        let fx = settings.fx

        if fx.noise > 0.005 {
            let f = CIFilter.noiseReduction()
            f.inputImage = image.clampedToExtent()
            f.noiseLevel = 0.01 + 0.07 * fx.noise
            f.sharpness = 0.3
            if let out = f.outputImage { image = out.cropped(to: extent) }
        }

        image = FilmEffects.bloom(image, amount: fx.bloom)

        if let cube {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = image
            f.cubeDimension = Float(cubeSize)
            f.cubeData = cube
            f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            if let out = f.outputImage { image = out }
        }

        image = detail(image, amount: fx.texture, radius: 7.5 * unit, boost: 0.9, soften: 0.7)
        image = detail(image, amount: fx.clarity, radius: 55 * unit, boost: 0.5, soften: 0.45)

        if fx.sharpen > 0.005 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = image.clampedToExtent()
            f.sharpness = 1.1 * fx.sharpen
            f.radius = Float(max(1, 1.6 * unit))
            if let out = f.outputImage { image = out.cropped(to: extent) }
        }

        image = vignette(image, amount: fx.vignette)
        image = FilmEffects.grain(image, amount: fx.grain, size: fx.grainSize, seed: seed)
        return image.cropped(to: extent)
    }

    /// Textura / claridad: más contraste local (positivo) o suavizado (negativo).
    private static func detail(_ image: CIImage, amount: Float, radius: CGFloat, boost: Float, soften: Float) -> CIImage {
        guard abs(amount) > 0.005 else { return image }
        let extent = image.extent
        if amount > 0 {
            let f = CIFilter.unsharpMask()
            f.inputImage = image.clampedToExtent()
            f.radius = Float(max(radius, 0.5))
            f.intensity = amount * boost
            return f.outputImage?.cropped(to: extent) ?? image
        }
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: Double(max(radius, 0.5))).cropped(to: extent)
        let mix = CIFilter.dissolveTransition()
        mix.inputImage = image
        mix.targetImage = blurred
        mix.time = -amount * soften
        return mix.outputImage?.cropped(to: extent) ?? image
    }

    /// Viñeta elíptica: negativo oscurece los bordes, positivo los aclara.
    private static func vignette(_ image: CIImage, amount: Float) -> CIImage {
        guard abs(amount) > 0.005 else { return image }
        let extent = image.extent
        let edge = amount < 0
            ? CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(-amount) * 0.85)
            : CIColor(red: 1, green: 1, blue: 1, alpha: CGFloat(amount) * 0.55)
        let g = CIFilter.radialGradient()
        g.center = .zero
        g.radius0 = 0.5
        g.radius1 = 1.45
        g.color0 = CIColor(red: edge.red, green: edge.green, blue: edge.blue, alpha: 0)
        g.color1 = edge
        guard let unit = g.outputImage else { return image }
        let mask = unit
            .transformed(by: CGAffineTransform(scaleX: extent.width / 2, y: extent.height / 2))
            .transformed(by: CGAffineTransform(translationX: extent.midX, y: extent.midY))
            .cropped(to: extent)
        return mask.composited(over: image)
    }
}

extension CIImage {
    /// La misma imagen con la esquina en (0, 0).
    func atOrigin() -> CIImage {
        transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
}
