import CoreImage
import Foundation
import simd

/// Rueda de color de la gradación (sombras, medios o luces).
struct GradeTone: Equatable {
    var hue: Float      // grados, 0…360
    var amount: Float = 0
}

/// Todos los ajustes "globales" del editor (los que solo dependen del color de cada píxel).
/// Se convierten en un único LUT 3D, así que da igual cuántos toques: cuesta lo mismo.
struct ToneParams: Equatable {
    // Luz
    var exposure: Float = 0      // EV, -3…3
    var contrast: Float = 0      // -1…1
    var highlights: Float = 0
    var shadows: Float = 0
    var whites: Float = 0
    var blacks: Float = 0
    // Color
    var temperature: Float = 0
    var tint: Float = 0
    var vibrance: Float = 0
    var saturation: Float = 0
    var dehaze: Float = 0
    // Mezcla de color: rojo, naranja, amarillo, verde, aguamarina, azul, morado, magenta
    var hslHue = [Float](repeating: 0, count: 8)
    var hslSat = [Float](repeating: 0, count: 8)
    var hslLum = [Float](repeating: 0, count: 8)
    // Gradación de color
    var gradeShadows = GradeTone(hue: 210)
    var gradeMidtones = GradeTone(hue: 30)
    var gradeHighlights = GradeTone(hue: 40)
    var gradeBalance: Float = 0
    // Perfil (uno de los LUTs de la app)
    var lutName: String?
    var lutAmount: Float = 0.4

    var hasLUT: Bool { lutName != nil && lutAmount > 0.001 }

    /// Sin ningún cambio de color: nos saltamos el LUT 3D.
    var isIdentity: Bool {
        var a = self
        let clean = ToneParams()
        a.gradeShadows.hue = clean.gradeShadows.hue
        a.gradeMidtones.hue = clean.gradeMidtones.hue
        a.gradeHighlights.hue = clean.gradeHighlights.hue
        if !hasLUT { a.lutName = nil; a.lutAmount = clean.lutAmount }
        return a == clean
    }
}

/// Construye el LUT 3D con todos los ajustes de color y tono.
/// Entrada y salida en sRGB con gamma. Misma matemática que la simulación con la que se afinó.
enum ColorEngine {
    static let lumaWeights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
    static let bandCenters: [Float] = [0, 30, 60, 120, 180, 225, 270, 315]

    /// Datos para CIColorCubeWithColorSpace (RGBA Float32, el rojo cambia más rápido).
    static func makeCube(_ p: ToneParams, lut: LUT?, size n: Int) -> Data {
        let engine = Prepared(p, lut: p.hasLUT ? lut : nil)
        var out = [Float](repeating: 1, count: n * n * n * 4)
        let scale = 1 / Float(n - 1)
        out.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: n) { b in
                for g in 0..<n {
                    for r in 0..<n {
                        let c = SIMD3<Float>(Float(r), Float(g), Float(b)) * scale
                        let o = engine.apply(c)
                        let i = ((b * n + g) * n + r) * 4
                        base[i] = o.x
                        base[i + 1] = o.y
                        base[i + 2] = o.z
                    }
                }
            }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: Funciones auxiliares

    @inline(__always) static func toLin(_ x: Float) -> Float {
        let x = max(x, 0)
        return x <= 0.04045 ? x / 12.92 : powf((x + 0.055) / 1.055, 2.4)
    }

    @inline(__always) static func toGam(_ x: Float) -> Float {
        let x = max(x, 0)
        return x <= 0.0031308 ? 12.92 * x : 1.055 * powf(x, 1 / 2.4) - 0.055
    }

    @inline(__always) static func toLin(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(toLin(c.x), toLin(c.y), toLin(c.z))
    }

    @inline(__always) static func toGam(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(toGam(c.x), toGam(c.y), toGam(c.z))
    }

    @inline(__always) static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    @inline(__always) static func clamp01(_ c: SIMD3<Float>) -> SIMD3<Float> {
        simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1))
    }

    /// (tono en grados, saturación, valor)
    static func rgbToHSV(_ c: SIMD3<Float>) -> (Float, Float, Float) {
        let mx = max(c.x, max(c.y, c.z))
        let mn = min(c.x, min(c.y, c.z))
        let d = mx - mn
        var h: Float = 0
        if d > 1e-9 {
            if mx == c.x {
                h = (c.y - c.z) / d
                if h < 0 { h += 6 }
            } else if mx == c.y {
                h = (c.z - c.x) / d + 2
            } else {
                h = (c.x - c.y) / d + 4
            }
            h *= 60
        }
        let s: Float = mx > 1e-9 ? d / mx : 0
        return (h.truncatingRemainder(dividingBy: 360), s, mx)
    }

    static func hsvToRGB(_ hue: Float, _ s: Float, _ v: Float) -> SIMD3<Float> {
        var h = hue.truncatingRemainder(dividingBy: 360)
        if h < 0 { h += 360 }
        h /= 60
        let i = Int(h.rounded(.down)) % 6
        let f = h - h.rounded(.down)
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch i {
        case 0: return SIMD3(v, t, p)
        case 1: return SIMD3(q, v, p)
        case 2: return SIMD3(p, v, t)
        case 3: return SIMD3(p, q, v)
        case 4: return SIMD3(t, p, v)
        default: return SIMD3(v, p, q)
        }
    }

    /// Las dos bandas de color vecinas de un tono y su peso (suman 1).
    @inline(__always) static func bands(_ h: Float) -> (Int, Int, Float, Float) {
        var i = 7
        for k in 0..<7 where h >= bandCenters[k] && h < bandCenters[k + 1] { i = k; break }
        let c0 = bandCenters[i]
        let c1 = i == 7 ? 360 : bandCenters[i + 1]
        var hh = h
        if i == 7 && hh < c0 { hh += 360 }
        let t = (hh - c0) / (c1 - c0)
        let w0 = 0.5 * (1 + cosf(.pi * t))
        return (i, (i + 1) % 8, w0, 1 - w0)
    }

    // MARK: Motor ya preparado para unos ajustes concretos

    private struct Prepared {
        let p: ToneParams
        let gains: SIMD3<Float>
        let roll: Float
        let lut: [Float]?
        let lutN: Int
        let doTone: Bool
        let contrastGamma: Float
        let contrastK: Float
        let dehazeA: Float
        let dehazeF: Float
        let satMul: Float
        let doHSL: Bool
        let grade: [(SIMD3<Float>, Float)]   // dirección de color (sin luminancia) y fuerza, por zona
        let balanceExp: Float

        init(_ p: ToneParams, lut: LUT?) {
            self.p = p
            // Balance de blancos + exposición, en luz lineal.
            var g = SIMD3<Float>(exp2f(0.32 * p.temperature), exp2f(-0.22 * p.tint), exp2f(-0.32 * p.temperature))
            g /= simd_dot(g, ColorEngine.lumaWeights)
            g *= exp2f(p.exposure)
            gains = g
            let white = max(g.x, max(g.y, g.z))
            roll = white > 1 ? min(1, (white - 1) / 0.5) : 0

            if let lut {
                lutN = lut.dimension
                var values = [Float](repeating: 0, count: lut.dimension * lut.dimension * lut.dimension * 3)
                lut.cubeData.withUnsafeBytes { raw in
                    let src = raw.bindMemory(to: Float.self)
                    for i in 0..<(values.count / 3) {
                        values[i * 3] = src[i * 4]
                        values[i * 3 + 1] = src[i * 4 + 1]
                        values[i * 3 + 2] = src[i * 4 + 2]
                    }
                }
                self.lut = values
            } else {
                lutN = 0
                self.lut = nil
            }

            doTone = [p.contrast, p.highlights, p.shadows, p.whites, p.blacks].contains { abs($0) > 1e-4 }
            contrastGamma = exp2f(p.contrast * 0.75)
            let pivot: Float = 0.45
            contrastK = powf(pivot, contrastGamma - 1) * powf(1 - pivot, 1 - contrastGamma)

            var sat: Float = 1
            if p.dehaze > 0 {
                dehazeA = 0.12 * p.dehaze
                dehazeF = 0
                sat *= 1 + 0.22 * p.dehaze
            } else if p.dehaze < 0 {
                dehazeA = 0
                dehazeF = 0.26 * -p.dehaze
                sat *= 1 - 0.4 * -p.dehaze
            } else {
                dehazeA = 0
                dehazeF = 0
            }
            satMul = sat * (1 + p.saturation)

            doHSL = (p.hslHue + p.hslSat + p.hslLum).contains { abs($0) > 1e-4 }

            var grade: [(SIMD3<Float>, Float)] = []
            for (tone, gain) in [(p.gradeShadows, Float(0.22)), (p.gradeMidtones, 0.16), (p.gradeHighlights, 0.2)] {
                let tint = ColorEngine.hsvToRGB(tone.hue, 1, 1)
                let offset = tint - SIMD3(repeating: simd_dot(tint, ColorEngine.lumaWeights))
                grade.append((offset, tone.amount * gain))
            }
            self.grade = grade
            balanceExp = exp2f(-p.gradeBalance)
        }

        func tone(_ input: Float) -> Float {
            var L = input
            if abs(p.contrast) > 1e-4 {
                let x = min(max(L, 0), 1)
                let a = powf(x, contrastGamma)
                let b = contrastK * powf(1 - x, contrastGamma)
                let s = a + b > 0 ? a / (a + b) : x
                L += (s - x) * 0.85
            }
            if abs(p.highlights) > 1e-4 {
                let c = min(max(L, 0), 1)
                let u = max(1 - L, 0)
                L = 1 - u * exp2f(-p.highlights * 1.4 * c * c)
            }
            if abs(p.shadows) > 1e-4 {
                let lc = max(L, 0)
                let d = 1 - min(lc, 1)
                L = lc * exp2f(p.shadows * 1.4 * d * d)
            }
            if abs(p.whites) > 1e-4 {
                let c = min(max(L, 0), 1)
                L += p.whites * 0.25 * c * c * c
            }
            if abs(p.blacks) > 1e-4 {
                let d = 1 - min(max(L, 0), 1)
                L += p.blacks * 0.15 * d * d * d
            }
            return L
        }

        func sampleLUT(_ c: SIMD3<Float>) -> SIMD3<Float> {
            guard let lut else { return c }
            let n = lutN
            let x = ColorEngine.clamp01(c) * Float(n - 1)
            let i0 = SIMD3<Int>(min(Int(x.x), n - 2), min(Int(x.y), n - 2), min(Int(x.z), n - 2))
            let f = x - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
            var out = SIMD3<Float>(repeating: 0)
            for db in 0...1 {
                let wb = db == 1 ? f.z : 1 - f.z
                for dg in 0...1 {
                    let wg = dg == 1 ? f.y : 1 - f.y
                    for dr in 0...1 {
                        let wr = dr == 1 ? f.x : 1 - f.x
                        let idx = ((i0.z + db) * n + (i0.y + dg)) * n + (i0.x + dr)
                        let v = SIMD3<Float>(lut[idx * 3], lut[idx * 3 + 1], lut[idx * 3 + 2])
                        out += v * (wr * wg * wb)
                    }
                }
            }
            return out
        }

        func apply(_ c: SIMD3<Float>) -> SIMD3<Float> {
            let W = ColorEngine.lumaWeights
            var lin = ColorEngine.toLin(c) * gains

            // Si la exposición sube, las luces se doblan suavemente en vez de quemarse de golpe.
            if roll > 0 {
                let k: Float = 0.75
                var r = lin
                for i in 0..<3 where r[i] > k {
                    r[i] = k + (1 - k) * (1 - expf(-(r[i] - k) / (1 - k)))
                }
                lin += (r - lin) * roll
            }

            if lut != nil {
                var g = ColorEngine.clamp01(ColorEngine.toGam(lin))
                let graded = sampleLUT(g)
                g += (graded - g) * p.lutAmount
                lin = ColorEngine.toLin(g)
            }

            // Tono sobre la luminancia, sin cambiar el color.
            if doTone {
                let Y = simd_dot(lin, W)
                let L2 = min(max(tone(ColorEngine.toGam(Y)), 0), 1.3)
                let Y2 = ColorEngine.toLin(L2)
                if Y > 1e-6 {
                    lin *= Y2 / Y
                } else {
                    lin = SIMD3(repeating: Y2)
                }
                let m = max(lin.x, max(lin.y, lin.z))
                if m > 1 {
                    if Y2 >= 1 {
                        lin = SIMD3(repeating: 1)
                    } else {
                        let f = (1 - Y2) / (m - Y2)
                        lin = SIMD3(repeating: Y2) + (lin - SIMD3(repeating: Y2)) * f
                    }
                }
            }

            var g = ColorEngine.toGam(lin)

            if dehazeA > 0 {
                g = (g - SIMD3(repeating: dehazeA)) / (1 - dehazeA)
            } else if dehazeF > 0 {
                g = g * (1 - dehazeF) + SIMD3(repeating: dehazeF * 0.8)
            }

            if abs(satMul - 1) > 1e-5 {
                let Y = simd_dot(g, W)
                g = SIMD3(repeating: Y) + (g - SIMD3(repeating: Y)) * satMul
            }

            if abs(p.vibrance) > 1e-4 {
                let (h, s, _) = ColorEngine.rgbToHSV(ColorEngine.clamp01(g))
                let (i, j, wi, wj) = ColorEngine.bands(h)
                let orange = (i == 1 ? wi : 0) + (j == 1 ? wj : 0)
                let skin = orange * ColorEngine.smoothstep(0.05, 0.25, s)
                let protect: Float = p.vibrance > 0 ? 1 - 0.6 * skin : 1
                let factor = max(0, 1 + p.vibrance * 1.3 * (1 - s) * (1 - s) * protect)
                let Y = simd_dot(g, W)
                g = SIMD3(repeating: Y) + (g - SIMD3(repeating: Y)) * factor
            }

            g = ColorEngine.clamp01(g)

            if doHSL {
                let (h, s, v) = ColorEngine.rgbToHSV(g)
                let (i, j, wi, wj) = ColorEngine.bands(h)
                let sw = ColorEngine.smoothstep(0.02, 0.2, s)
                let dh = (wi * p.hslHue[i] + wj * p.hslHue[j]) * 30 * sw
                let s2 = min(max(s * (1 + wi * p.hslSat[i] + wj * p.hslSat[j]), 0), 1)
                let v2 = min(max(v * exp2f((wi * p.hslLum[i] + wj * p.hslLum[j]) * 1.1 * sw * s), 0), 1)
                g = ColorEngine.hsvToRGB(h + dh, s2, v2)
            }

            if grade.contains(where: { $0.1 > 0 }) {
                let lb = powf(min(max(simd_dot(g, W), 0), 1), balanceExp)
                let weights: [Float] = [(1 - lb) * (1 - lb), 2 * lb * (1 - lb), lb * lb]
                for (k, (offset, amount)) in grade.enumerated() where amount > 0 {
                    g += offset * (amount * weights[k])
                }
            }

            return ColorEngine.clamp01(g)
        }
    }
}
