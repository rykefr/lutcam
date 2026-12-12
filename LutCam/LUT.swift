import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Un LUT 3D cargado desde un archivo .cube.
final class LUT: Identifiable {
    let name: String
    let dimension: Int
    let cubeData: Data
    /// Archivo del que sale. Los LUTs añadidos por el usuario viven en Application Support/LUTs.
    let url: URL
    let isCustom: Bool

    var id: String { name }

    private static let lutColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Mayor tamaño que se pasa a Core Image; los de 65 (los de Resolve, por ejemplo) se reducen a 64.
    private static let maxDimension = 64

    init?(url: URL, custom: Bool = false) {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let text = String(decoding: raw, as: UTF8.self)

        var size = 0
        var values: [Float] = []

        for lineSub in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = lineSub.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first != "#" else { continue }

            if first.isLetter {
                if line.hasPrefix("LUT_3D_SIZE"), let last = line.split(whereSeparator: \.isWhitespace).last, let n = Int(last),
                   n > 1, n <= 256 {
                    size = n
                    values.reserveCapacity(n * n * n * 4)
                }
                continue
            }

            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 3,
                  let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else { continue }
            values.append(r)
            values.append(g)
            values.append(b)
            values.append(1)
        }

        guard size > 1, values.count == size * size * size * 4 else { return nil }
        if size > LUT.maxDimension {
            values = LUT.resample(values, from: size, to: LUT.maxDimension)
            size = LUT.maxDimension
        }

        self.name = url.deletingPathExtension().lastPathComponent
        self.dimension = size
        self.cubeData = values.withUnsafeBufferPointer { Data(buffer: $0) }
        self.url = url
        self.isCustom = custom
    }

    /// Cambia el tamaño del cubo con interpolación trilineal (rojo varía más rápido, como en .cube).
    private static func resample(_ src: [Float], from n: Int, to m: Int) -> [Float] {
        var out = [Float](repeating: 1, count: m * m * m * 4)
        let scale = Float(n - 1) / Float(m - 1)
        func at(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Float { src[((b * n + g) * n + r) * 4 + c] }
        for b in 0..<m {
            let fb = Float(b) * scale, b0 = min(Int(fb), n - 2), tb = fb - Float(b0)
            for g in 0..<m {
                let fg = Float(g) * scale, g0 = min(Int(fg), n - 2), tg = fg - Float(g0)
                for r in 0..<m {
                    let fr = Float(r) * scale, r0 = min(Int(fr), n - 2), tr = fr - Float(r0)
                    let o = ((b * m + g) * m + r) * 4
                    for c in 0..<3 {
                        let c00 = at(r0, g0, b0, c) * (1 - tr) + at(r0 + 1, g0, b0, c) * tr
                        let c10 = at(r0, g0 + 1, b0, c) * (1 - tr) + at(r0 + 1, g0 + 1, b0, c) * tr
                        let c01 = at(r0, g0, b0 + 1, c) * (1 - tr) + at(r0 + 1, g0, b0 + 1, c) * tr
                        let c11 = at(r0, g0 + 1, b0 + 1, c) * (1 - tr) + at(r0 + 1, g0 + 1, b0 + 1, c) * tr
                        let c0 = c00 * (1 - tg) + c10 * tg
                        let c1 = c01 * (1 - tg) + c11 * tg
                        out[o + c] = c0 * (1 - tb) + c1 * tb
                    }
                }
            }
        }
        return out
    }

    /// Aplica el LUT con una intensidad de 0 a 1.
    /// La mezcla se hace en espacio sRGB (con gamma), igual que VideoLUT / Blackmagic,
    /// para que "40 %" se vea como estás acostumbrado.
    func apply(to image: CIImage, intensity: Float) -> CIImage {
        let amount = max(0, min(1, intensity))
        if amount <= 0.001 { return image }

        let cube = CIFilter.colorCubeWithColorSpace()
        cube.inputImage = image
        cube.cubeDimension = Float(dimension)
        cube.cubeData = cubeData
        cube.colorSpace = LUT.lutColorSpace
        guard let graded = cube.outputImage else { return image }
        if amount >= 0.999 { return graded }

        let original = image.applyingFilter("CILinearToSRGBToneCurve")
        let target = graded.applyingFilter("CILinearToSRGBToneCurve")

        let mix = CIFilter.dissolveTransition()
        mix.inputImage = original
        mix.targetImage = target
        mix.time = amount
        guard let mixed = mix.outputImage else { return graded }

        return mixed.applyingFilter("CISRGBToneCurveToLinear").cropped(to: image.extent)
    }
}
