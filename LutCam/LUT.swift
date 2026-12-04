import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Un LUT 3D cargado desde un archivo .cube.
final class LUT: Identifiable {
    let name: String
    let dimension: Int
    let cubeData: Data

    var id: String { name }

    private static let lutColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init?(url: URL) {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let text = String(decoding: raw, as: UTF8.self)

        var size = 0
        var values: [Float] = []

        for lineSub in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = lineSub.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first != "#" else { continue }

            if first.isLetter {
                if line.hasPrefix("LUT_3D_SIZE"), let last = line.split(separator: " ").last, let n = Int(last) {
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

        self.name = url.deletingPathExtension().lastPathComponent
        self.dimension = size
        self.cubeData = values.withUnsafeBufferPointer { Data(buffer: $0) }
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
