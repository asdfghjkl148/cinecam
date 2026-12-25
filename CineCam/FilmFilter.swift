import Foundation
import CoreImage
import UIKit

/// 电影感滤镜：用 3D LUT（CIColorCube）+ 暗角 实现，实时套在预览和成片上
enum FilmFilter: String, CaseIterable, Identifiable {
    case none
    case tealOrange
    case kodak
    case warm
    case cold
    case mono
    case vintage

    var id: String { rawValue }

    var name: String {
        switch self {
        case .none: return "原片"
        case .tealOrange: return "青橙电影"
        case .kodak: return "柯达胶片"
        case .warm: return "暖阳"
        case .cold: return "冷调"
        case .mono: return "黑白"
        case .vintage: return "老胶片"
        }
    }

    // MARK: 套用滤镜

    func apply(to image: CIImage) -> CIImage {
        var out = image
        if self != .none {
            if let cube = FilmFilter.colorCube(for: self) {
                out = cube.applyingFilter("CIColorCube", parameters: [
                    "inputCubeDimension": 32,
                    "inputCubeData": cube
                ])
            }
        }
        switch self {
        case .kodak:
            out = out.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.6, kCIInputRadiusKey: 2.2])
        case .vintage:
            out = out.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.3, kCIInputRadiusKey: 1.8])
        case .tealOrange:
            out = out.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.5, kCIInputRadiusKey: 2.4])
        case .warm:
            out = out.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.35, kCIInputRadiusKey: 2.6])
        default:
            break
        }
        return out
    }

    // MARK: 3D LUT 生成

    private static var cubeCache: [FilmFilter: Data] = [:]

    private static func colorCube(for f: FilmFilter) -> Data? {
        if let d = cubeCache[f] { return d }
        let dim = 32
        var data = [Float](repeating: 0, count: dim * dim * dim * 4)
        var i = 0
        for z in 0..<dim {
            let b = Float(z) / Float(dim - 1)
            for y in 0..<dim {
                let g = Float(y) / Float(dim - 1)
                for x in 0..<dim {
                    let r = Float(x) / Float(dim - 1)
                    let o = grade(r: r, g: g, b: b, kind: f)
                    data[i] = o.0; data[i + 1] = o.1; data[i + 2] = o.2; data[i + 3] = 1
                    i += 4
                }
            }
        }
        let d = data.withUnsafeBufferPointer { Data(buffer: $0) }
        cubeCache[f] = d
        return d
    }

    private static func sCurve(_ x: Float, _ k: Float) -> Float {
        return (x - 0.5) * k + 0.5
    }

    private static func grade(r r0: Float, g g0: Float, b b0: Float, kind: FilmFilter) -> (Float, Float, Float) {
        var r = r0, g = g0, b = b0
        let luma = max(0, min(1, 0.2126 * r + 0.7152 * g + 0.0722 * b))
        switch kind {
        case .none:
            break

        case .tealOrange:
            // 暗部偏青、亮部偏橙，再加一点对比
            let sh = pow(max(0, 1 - luma), 2.0)
            let hi = pow(luma, 2.0)
            r += 0.11 * hi - 0.09 * sh
            g += 0.02 * hi + 0.03 * sh
            b += -0.11 * hi + 0.15 * sh
            r = sCurve(r, 1.14); g = sCurve(g, 1.14); b = sCurve(b, 1.14)

        case .kodak:
            // 暖调胶片：高光偏暖、暗部略抬、对比温和
            r = r * 1.04 + 0.02
            g = g * 1.00 + 0.015
            b = b * 0.93 + 0.025
            let hi = pow(luma, 3.0)
            r += 0.05 * hi
            g += 0.02 * hi
            r = sCurve(r, 1.08); g = sCurve(g, 1.08); b = sCurve(b, 1.08)

        case .warm:
            r = r * 1.07 + 0.035
            g = g * 1.02 + 0.02
            b = b * 0.90 + 0.005

        case .cold:
            r = r * 0.93
            g = g * 1.00 + 0.01
            b = b * 1.09 + 0.045
            r = sCurve(r, 1.06); g = sCurve(g, 1.06); b = sCurve(b, 1.06)

        case .mono:
            let l = max(0, min(1, sCurve(luma, 1.28)))
            r = l; g = l; b = l

        case .vintage:
            // 泛黄褪色 + 低饱和，老胶片味道
            r = r * 0.92 + 0.065
            g = g * 0.90 + 0.055
            b = b * 0.80 + 0.040
            let gray = luma
            r = r * 0.72 + gray * 0.28
            g = g * 0.72 + gray * 0.28
            b = b * 0.72 + gray * 0.28
        }
        return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
    }

    // MARK: - 斑马纹（高光斜条纹提示）

    private static let stripeTile: CIImage = {
        let n = 12
        var px = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let on = ((x + y) % n) < 4
                let i = (y * n + x) * 4
                if on {
                    px[i] = 255; px[i + 1] = 235; px[i + 2] = 0; px[i + 3] = 255
                } else {
                    px[i] = 0; px[i + 1] = 0; px[i + 2] = 0; px[i + 3] = 255
                }
            }
        }
        let data = Data(px)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            return CIImage(color: .clear)
        }
        let ci = CIImage(cgImage: cg)
        return ci.applyingFilter("CIAffineTile", parameters: [kCIInputTransformKey: CGAffineTransform.identity])
    }()

    static func zebra(on image: CIImage, threshold: Double = 0.9) -> CIImage {
        guard let monoF = CIFilter(name: "CIColorControls") else { return image }
        monoF.setValue(image, forKey: kCIInputImageKey)
        monoF.setValue(0.0, forKey: kCIInputSaturationKey)
        guard let mono = monoF.outputImage,
              let thF = CIFilter(name: "CIColorThreshold") else { return image }
        thF.setValue(mono, forKey: kCIInputImageKey)
        thF.setValue(threshold, forKey: "inputThreshold")
        guard let mask = thF.outputImage?.cropped(to: image.extent),
              let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(stripeTile.cropped(to: image.extent), forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return (blend.outputImage ?? image).cropped(to: image.extent)
    }

    // MARK: - 2.39:1 宽银幕遮幅（上下黑边）

    static func letterbox(_ image: CIImage) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let contentH = (e.width / 2.39).rounded()
        let bar = max(0, (e.height - contentH) / 2)
        let crop = CGRect(x: e.minX, y: e.minY + bar, width: e.width, height: contentH)
        let cropped = image.cropped(to: crop)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: e)
        return cropped.composited(over: black).cropped(to: e)
    }
}