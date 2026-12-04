"""Convierte un LUT .cube pensado para V-Log (Panasonic) en uno que funciona
sobre fotos normales del iPhone (sRGB/Rec.709).

Para cada punto de la rejilla: sRGB -> lineal -> V-Gamut -> curva V-Log
-> se muestrea el LUT original (trilineal). El resultado es un .cube nuevo
del mismo tamaño que se aplica directamente a imagen normal.

Uso:  python vlog_to_rec709_lut.py entrada.cube salida.cube [stops]
      stops = ajuste de exposición opcional en pasos (ej. 0.5)
"""
import math, sys

def read_cube(path):
    n, data, title = 0, [], None
    for line in open(path, encoding="utf-8", errors="ignore"):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s[0].isalpha():
            if s.startswith("LUT_3D_SIZE"):
                n = int(s.split()[1])
            elif s.startswith("TITLE"):
                title = s
            continue
        data.append(tuple(float(v) for v in s.split()[:3]))
    assert n and len(data) == n ** 3, f"{path}: LUT 3D no valido"
    return n, data, title

def srgb_to_linear(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

def vlog_encode(x):
    if x < 0.01:
        return 5.6 * x + 0.125
    return 0.241514 * math.log10(x + 0.00873) + 0.598206

def primaries_to_xyz(r, g, b, w):
    def col(p):
        x, y = p
        return [x / y, 1.0, (1 - x - y) / y]
    R, G, B = col(r), col(g), col(b)
    m = [[R[i], G[i], B[i]] for i in range(3)]
    W = col(w)
    s = solve(m, W)
    return [[m[i][j] * s[j] for j in range(3)] for i in range(3)]

def solve(m, v):
    inv = invert(m)
    return [sum(inv[i][j] * v[j] for j in range(3)) for i in range(3)]

def invert(m):
    a, b, c = m[0]; d, e, f = m[1]; g, h, i = m[2]
    det = a*(e*i-f*h) - b*(d*i-f*g) + c*(d*h-e*g)
    return [[(e*i-f*h)/det, (c*h-b*i)/det, (b*f-c*e)/det],
            [(f*g-d*i)/det, (a*i-c*g)/det, (c*d-a*f)/det],
            [(d*h-e*g)/det, (b*g-a*h)/det, (a*e-b*d)/det]]

def matmul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]

D65 = (0.3127, 0.3290)
REC709_TO_XYZ = primaries_to_xyz((0.64, 0.33), (0.30, 0.60), (0.15, 0.06), D65)
VGAMUT_TO_XYZ = primaries_to_xyz((0.730, 0.280), (0.165, 0.840), (0.100, -0.030), D65)
REC709_TO_VGAMUT = matmul(invert(VGAMUT_TO_XYZ), REC709_TO_XYZ)

def sample(n, data, r, g, b):
    def idx(v):
        p = min(max(v, 0.0), 1.0) * (n - 1)
        i0 = min(int(p), n - 2)
        return i0, p - i0
    (ri, rf), (gi, gf), (bi, bf) = idx(r), idx(g), idx(b)
    out = [0.0, 0.0, 0.0]
    for dr, wr in ((0, 1 - rf), (1, rf)):
        for dg, wg in ((0, 1 - gf), (1, gf)):
            for db, wb in ((0, 1 - bf), (1, bf)):
                w = wr * wg * wb
                if w == 0:
                    continue
                c = data[(ri + dr) + (gi + dg) * n + (bi + db) * n * n]
                for k in range(3):
                    out[k] += w * c[k]
    return out

def main():
    src, dst = sys.argv[1], sys.argv[2]
    gain = 2 ** float(sys.argv[3]) if len(sys.argv) > 3 else 1.0
    n, data, title = read_cube(src)
    lines = [f"# Convertido de V-Log a entrada sRGB/Rec709 para LutCam", f"LUT_3D_SIZE {n}"]
    for bi in range(n):
        for gi in range(n):
            for ri in range(n):
                lin = [srgb_to_linear(v / (n - 1)) * gain for v in (ri, gi, bi)]
                vg = [sum(REC709_TO_VGAMUT[i][j] * lin[j] for j in range(3)) for i in range(3)]
                code = [vlog_encode(v) for v in vg]
                o = sample(n, data, *code)
                lines.append(" ".join(f"{min(max(v, 0.0), 1.0):.6f}" for v in o))
    with open(dst, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(lines) + "\n")

if __name__ == "__main__":
    main()
