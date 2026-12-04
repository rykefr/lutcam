import CoreGraphics
import CoreImage
import Foundation
import UIKit

/// Ajustes de "película": grano y bloom. Son los mismos para todos los LUTs.
struct FilmLook: Equatable {
    /// Cantidad de grano, 0…1.
    var grain: Float = 0
    /// Tamaño del grano, 0…1 (fino → grueso).
    var grainSize: Float = FilmLook.defaultGrainSize
    /// Brillo difuso alrededor de las luces, 0…1.
    var bloom: Float = 0

    static let defaultGrainSize: Float = 0.35

    var isOff: Bool { grain < 0.005 && bloom < 0.005 }

    static func load() -> FilmLook {
        let d = UserDefaults.standard
        var look = FilmLook()
        if let v = d.object(forKey: "fx.grain") as? Double { look.grain = Float(v) }
        if let v = d.object(forKey: "fx.grainSize") as? Double { look.grainSize = Float(v) }
        if let v = d.object(forKey: "fx.bloom") as? Double { look.bloom = Float(v) }
        return look
    }

    func save() {
        let d = UserDefaults.standard
        d.set(Double(grain), forKey: "fx.grain")
        d.set(Double(grainSize), forKey: "fx.grainSize")
        d.set(Double(bloom), forKey: "fx.bloom")
    }
}

/// Grano y bloom con filtros de Core Image.
/// Los tamaños van en proporción al lado corto de la imagen, así el visor (≈1080 px)
/// y la foto (≈3024 px) se ven igual a pantalla completa.
enum FilmEffects {
    private static let referenceShort: CGFloat = 3024   // lado corto de una foto de 12 MP
    private static let minCell: CGFloat = 1.5           // grano fino (px en la foto de referencia)
    private static let maxCell: CGFloat = 6             // grano grueso
    private static let maxStd: CGFloat = 0.075          // fuerza del grano al 100 % (valores sRGB)
    private static let smoothingLoss: CGFloat = 0.49    // fuerza que se pierde al ampliar y suavizar el ruido
    private static let bloomThreshold: CGFloat = 0.5    // a partir de aquí (lineal) una zona "brilla"
    private static let bloomGain: CGFloat = 1.2

    /// Ruido uniforme 0…1 (gris, opaco) en un mosaico de 1024 px que se repite hasta el infinito.
    /// Se hace a mano (sin CIRandomGenerator) para tener el alfa a 1 y valores sin gestión de color.
    private static let noise: CIImage = {
        let side = 1024
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<(side * side) {
            let v = UInt8.random(in: 0...255, using: &rng)
            bytes[i * 4] = v
            bytes[i * 4 + 1] = v
            bytes[i * 4 + 2] = v
        }
        let tile = CIImage(bitmapData: Data(bytes), bytesPerRow: side * 4,
                           size: CGSize(width: side, height: side), format: .RGBA8, colorSpace: nil)
        return tile.applyingFilter("CIAffineTile", parameters: [
            kCIInputTransformKey: NSValue(cgAffineTransform: .identity),
        ])
    }()

    /// Primero el bloom (es luz de la escena, el LUT lo colorea), luego el LUT, luego el grano encima.
    static func bloom(_ image: CIImage, amount: Float) -> CIImage {
        guard amount > 0.005 else { return image }
        let extent = image.extent
        let short = min(extent.width, extent.height)
        guard short > 32 else { return image }

        // Solo las luces: (x - umbral) / (1 - umbral), recortado a 0…1.
        let gain = 1 / (1 - bloomThreshold)
        let bias = -bloomThreshold * gain
        let highlights = image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
            ])
            .applyingFilter("CIColorClamp")

        // Se difumina en pequeño (≈320 px de lado corto): igual de rápido en el visor y en la foto.
        let k = min(1, 320 / short)
        var small = highlights
        if k < 1 {
            small = highlights.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: k, kCIInputAspectRatioKey: 1,
            ])
        }
        let smallExtent = small.extent
        let tight = small.clampedToExtent().applyingGaussianBlur(sigma: Double(0.012 * short * k)).cropped(to: smallExtent)
        let wide = small.clampedToExtent().applyingGaussianBlur(sigma: Double(0.045 * short * k)).cropped(to: smallExtent)
        var glow = tight.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: wide, kCIInputTimeKey: 0.5,
        ])
        if k < 1 {
            glow = glow
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
                .cropped(to: extent)
        }

        let s = CGFloat(amount) * bloomGain
        glow = glow
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            .applyingFilter("CIColorClamp")

        // "Trama" (screen): suma luz sin pasarse de blanco.
        return glow
            .applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: extent)
    }

    /// Grano monocromo, más visible en los tonos medios que en negros y blancos (como en la película).
    /// `seed` desplaza el ruido para que en el visor el grano se mueva en cada fotograma.
    static func grain(_ image: CIImage, amount: Float, size: Float, seed: CGPoint) -> CIImage {
        guard amount > 0.005 else { return image }
        let extent = image.extent
        let short = min(extent.width, extent.height)
        guard short > 32 else { return image }

        var cell = (minCell + (maxCell - minCell) * CGFloat(max(0, min(1, size)))) / referenceShort * short
        var strength = CGFloat(amount) * maxStd
        if cell < minCell {
            // En el visor el grano es más fino que un píxel de pantalla: se ve más suave, igual que la foto a pantalla completa.
            strength *= cell / minCell
            cell = minCell
        }

        let k = strength / (0.2887 * smoothingLoss)
        let gray = noise
            .transformed(by: CGAffineTransform(translationX: seed.x.rounded(), y: seed.y.rounded()))
            .transformed(by: CGAffineTransform(scaleX: cell, y: cell))
            .applyingGaussianBlur(sigma: Double(0.4 * cell))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0.5 - 0.5 * k, y: 0.5 - 0.5 * k, z: 0.5 - 0.5 * k, w: 1),
            ])
            .applyingFilter("CIColorClamp")
            .cropped(to: extent)

        // "Superponer" (overlay) en espacio sRGB: 0.5 no cambia nada; el efecto es máximo en los medios tonos.
        return gray
            .applyingFilter("CIOverlayBlendMode", parameters: [
                kCIInputBackgroundImageKey: image.applyingFilter("CILinearToSRGBToneCurve"),
            ])
            .applyingFilter("CISRGBToneCurveToLinear")
            .cropped(to: extent)
    }

    static func randomSeed() -> CGPoint {
        CGPoint(x: CGFloat(Int.random(in: 0..<1024)), y: CGFloat(Int.random(in: 0..<1024)))
    }
}
