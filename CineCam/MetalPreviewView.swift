import UIKit
import MetalKit
import CoreImage

/// 用 Metal 实时预览套了滤镜的 CIImage
final class MetalPreviewView: MTKView {
    private let ciContext: CIContext
    private let cmdQueue: MTLCommandQueue
    private var image: CIImage?
    private let imageLock = NSLock()

    init() {
        let dev = MTLCreateSystemDefaultDevice()!
        ciContext = CIContext(mtlDevice: dev)
        cmdQueue = dev.makeCommandQueue()!
        super.init(frame: .zero, device: dev)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        backgroundColor = .black
        isOpaque = true
        preferredFramesPerSecond = 60
        contentMode = .scaleAspectFill
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(_ img: CIImage) {
        imageLock.lock()
        image = img
        imageLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let drawable = currentDrawable,
              let rpd = currentRenderPassDescriptor,
              let cmd = cmdQueue.makeCommandBuffer() else { return }

        // 先清屏为黑色
        if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) {
            enc.endEncoding()
        }

        imageLock.lock()
        let img = image
        imageLock.unlock()

        if let img = img {
            let dSize = drawableSize
            let ext = img.extent
            if ext.width > 0, ext.height > 0, dSize.width > 0, dSize.height > 0 {
                // 保持比例铺满（aspect fill）
                let scale = max(dSize.width / ext.width, dSize.height / ext.height)
                let w = ext.width * scale
                let h = ext.height * scale
                let dest = CGRect(x: (dSize.width - w) / 2, y: (dSize.height - h) / 2, width: w, height: h)
                ciContext.render(img, toMTLTexture: drawable.texture, commandBuffer: cmd,
                                 bounds: dest, colorSpace: CGColorSpaceCreateDeviceRGB())
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }
}