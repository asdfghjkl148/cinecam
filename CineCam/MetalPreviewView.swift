import UIKit
import MetalKit
import CoreImage
import CoreVideo

/// 用 Metal 画一张带纹理的四边形来显示「套了滤镜的 CIImage」。
/// 流程：CIImage --CIContext.render--> CVPixelBuffer(32BGRA) --CVMetalTextureCache--> MTLTexture --> 着色器画满屏幕
/// 不再让 Core Image 直接往 MTKView 的 drawable 上画，避开真机上出现的黑屏问题。
final class MetalPreviewView: MTKView {

    private let ciContext: CIContext
    private let cmdQueue: MTLCommandQueue

    private var pipeline: MTLRenderPipelineState?
    private var texCache: CVMetalTextureCache?
    private var pbPool: CVPixelBufferPool?
    private var pbPoolSize = CGSize.zero

    private var image: CIImage?
    private let imageLock = NSLock()

    // MARK: 诊断信息（只在主线程读写）
    private(set) var drawAttempts = 0
    private(set) var drawOK = 0
    private(set) var lastError = "-"
    private(set) var lastImageExtent = CGSize.zero

    private struct PVert {
        var x: Float, y: Float, z: Float, w: Float
        var u: Float, v: Float
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CineVIn {
        packed_float4 pos;
        packed_float2 uv;
    };

    struct CineVOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex CineVOut cinecam_vs(const device CineVIn *verts [[buffer(0)]], uint vid [[vertex_id]]) {
        CineVOut o;
        o.pos = float4(verts[vid].pos);
        o.uv = float2(verts[vid].uv);
        return o;
    }

    fragment float4 cinecam_fs(CineVOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 c = tex.sample(s, in.uv);
        return float4(c.rgb, 1.0);
    }
    """

    init() {
        let dev = MTLCreateSystemDefaultDevice()!
        ciContext = CIContext(mtlDevice: dev)
        cmdQueue = dev.makeCommandQueue()!
        super.init(frame: .zero, device: dev)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = true
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        backgroundColor = .black
        isOpaque = true
        preferredFramesPerSecond = 60
        autoResizeDrawable = true

        setupPipeline(dev: dev)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupPipeline(dev: MTLDevice) {
        var cache: CVMetalTextureCache?
        let st = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        if st == kCVReturnSuccess {
            texCache = cache
        } else {
            lastError = "纹理缓存失败(\(st))"
        }
        do {
            let lib = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "cinecam_vs")
            desc.fragmentFunction = lib.makeFunction(name: "cinecam_fs")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            lastError = "管线失败:\(error.localizedDescription)"
        }
    }

    /// 每来一帧滤镜后的画面就调用（在视频队列上）
    func present(_ img: CIImage) {
        imageLock.lock()
        image = img
        imageLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay()
        }
    }

    private func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        return st == kCVReturnSuccess ? pool : nil
    }

    override func draw(_ rect: CGRect) {
        drawAttempts += 1
        guard let drawable = currentDrawable,
              let rpd = currentRenderPassDescriptor,
              let cmd = cmdQueue.makeCommandBuffer() else {
            lastError = "拿不到画布"
            return
        }
        defer {
            cmd.present(drawable)
            cmd.commit()
        }

        imageLock.lock()
        let img = image
        imageLock.unlock()

        guard let pipeline = pipeline, let texCache = texCache, let img = img else {
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) { enc.endEncoding() }
            return
        }

        let ext = img.extent
        let iw = Int(ext.width.rounded())
        let ih = Int(ext.height.rounded())
        lastImageExtent = CGSize(width: iw, height: ih)
        guard iw > 0, ih > 0 else {
            lastError = "图像尺寸为0"
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) { enc.endEncoding() }
            return
        }

        // 1) 把滤镜后的 CIImage 渲染到一块 BGRA 像素缓冲（尺寸和图像一致，1:1）
        let poolSize = CGSize(width: iw, height: ih)
        if pbPool == nil || pbPoolSize != poolSize {
            pbPool = makePool(width: iw, height: ih)
            pbPoolSize = poolSize
        }
        guard let pool = pbPool else {
            lastError = "像素缓冲池创建失败"
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) { enc.endEncoding() }
            return
        }
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else {
            lastError = "像素缓冲创建失败"
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) { enc.endEncoding() }
            return
        }
        let pbRect = CGRect(x: 0, y: 0, width: iw, height: ih)
        ciContext.render(img, to: pb, bounds: pbRect, colorSpace: CGColorSpaceCreateDeviceRGB())

        // 2) 像素缓冲 → Metal 纹理
        var cvTex: CVMetalTexture?
        let tst = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache, pb, nil,
                                                            .bgra8Unorm, iw, ih, 0, &cvTex)
        guard tst == kCVReturnSuccess, let cvTex = cvTex, let texture = CVMetalTextureGetTexture(cvTex) else {
            lastError = "纹理创建失败(\(tst))"
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) { enc.endEncoding() }
            return
        }

        // 3) 计算 aspect fill 的纹理坐标（铺满屏幕、不变形、多余部分裁掉）
        let dw = max(drawableSize.width, 1)
        let dh = max(drawableSize.height, 1)
        let imgAspect = CGFloat(iw) / CGFloat(ih)
        let viewAspect = dw / dh
        var uMin: Float = 0, vMin: Float = 0, uRange: Float = 1, vRange: Float = 1
        if imgAspect > viewAspect {
            let f = Float(viewAspect / imgAspect)
            uMin = (1 - f) / 2; uRange = f
        } else {
            let f = Float(imgAspect / viewAspect)
            vMin = (1 - f) / 2; vRange = f
        }
        // 像素缓冲第 0 行对应图像底部；Metal 纹理 v=0 在顶部 → 顶点 v 用「上=0、下=1」映射
        // 三角形条：左上、左下、右上、右下
        var verts: [PVert] = [
            PVert(x: -1, y:  1, z: 0, w: 1, u: uMin,           v: vMin),
            PVert(x: -1, y: -1, z: 0, w: 1, u: uMin,           v: vMin + vRange),
            PVert(x:  1, y:  1, z: 0, w: 1, u: uMin + uRange,  v: vMin),
            PVert(x:  1, y: -1, z: 0, w: 1, u: uMin + uRange,  v: vMin + vRange)
        ]

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            lastError = "编码器创建失败"
            return
        }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&verts, length: MemoryLayout<PVert>.stride * 4, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        drawOK += 1
    }
}