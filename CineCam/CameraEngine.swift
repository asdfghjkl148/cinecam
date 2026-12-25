import Foundation
import AVFoundation
import CoreImage
import UIKit
import Photos

/// 电影相机引擎：AVCaptureSession 取流 → CoreImage 套滤镜/斑马纹/遮幅 → Metal 预览 + AVAssetWriter 录制
final class CameraEngine: NSObject, ObservableObject {

    let session = AVCaptureSession()
    let previewView = MetalPreviewView()

    private let sessionQueue = DispatchQueue(label: "cinecam.session")
    private let videoQueue = DispatchQueue(label: "cinecam.video")
    private let audioQueue = DispatchQueue(label: "cinecam.audio")
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let stateLock = NSLock()

    private var device: AVCaptureDevice?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    // 录制
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var recActive = false
    private var currentURL: URL?
    private var recordStartDate: Date?

    // 最新一帧（不含斑马纹，用于拍照）
    private var latestClean: CIImage?

    // MARK: - 对外状态

    @Published var isConfigured = false
    @Published var isRecording = false
    @Published var recordingElapsed: TimeInterval = 0
    @Published var filter: FilmFilter = .tealOrange
    @Published var showGrid = false
    @Published var showLevel = false
    @Published var showZebra = false
    @Published var letterbox = false
    @Published var toast: String?
    @Published var diagText = ""
    @Published var framesFlowing = false

    // 诊断计数
    private var frameCount = 0
    private var configNote = "未开始"

    // 横竖屏
    private var landscape = false
    private var videoOrientation: AVCaptureVideoOrientation = .portrait
    private var trackingOrientation = false
    private var orientationObserver: NSObjectProtocol?

    // 手动参数
    @Published var frameRate: Double = 30
    @Published var iso: Float = 100
    @Published var isoMin: Float = 20
    @Published var isoMax: Float = 1600
    @Published var shutterIndex: Int = 0
    @Published var kelvin: Double = 5500
    @Published var focus: Float = 0.5
    @Published var zoom: CGFloat = 1.0
    @Published var zoomMax: CGFloat = 6.0
    @Published var manualExposure = false
    @Published var manualWB = false
    @Published var manualFocus = false

    let shutterOptions: [Double] = [1.0 / 1000, 1.0 / 500, 1.0 / 250, 1.0 / 120, 1.0 / 60, 1.0 / 48, 1.0 / 30, 1.0 / 24]

    var shutterText: String {
        let s = shutterOptions[min(max(shutterIndex, 0), shutterOptions.count - 1)]
        return "1/\(Int((1.0 / s).rounded()))s"
    }

    // MARK: - 权限 + 配置

    func requestPermissionAndStart() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                DispatchQueue.main.async { self.showToast("没有相机权限，请到 设置 → CineCam 里打开") }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    self.startOrientationTracking()
                    self.updateVideoOrientation()
                    self.configureIfNeeded()
                }
            }
        }
    }

    // MARK: - 横竖屏

    /// 界面几何方向变化时调用（主线程）。录制中旋转会先保存当前这段再切换
    func setLandscape(_ isLandscape: Bool) {
        if landscape != isLandscape {
            if isRecording { stopRecording() }
            landscape = isLandscape
        }
        updateVideoOrientation()
    }

    /// 按当前界面方向更新取流方向（主线程调用）
    func updateVideoOrientation() {
        var o: AVCaptureVideoOrientation = .portrait
        if let scene = activeWindowScene() {
            switch scene.interfaceOrientation {
            case .landscapeLeft: o = .landscapeRight
            case .landscapeRight: o = .landscapeLeft
            case .portraitUpsideDown: o = .portraitUpsideDown
            default: o = .portrait
            }
        }
        let oIsLandscape = (o == .landscapeLeft || o == .landscapeRight)
        if oIsLandscape != landscape {
            // 旋转动画过程中 scene 方向可能还是旧的，以界面几何为准
            o = landscape ? .landscapeRight : .portrait
        }
        videoOrientation = o
        sessionQueue.async { [weak self] in
            guard let self = self,
                  let conn = self.videoOutput.connection(with: .video),
                  conn.isVideoOrientationSupported else { return }
            if conn.videoOrientation != o {
                conn.videoOrientation = o
            }
        }
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private func startOrientationTracking() {
        guard !trackingOrientation else { return }
        trackingOrientation = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self?.updateVideoOrientation()
            }
        }
    }

    deinit {
        if let ob = orientationObserver { NotificationCenter.default.removeObserver(ob) }
        if trackingOrientation { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
    }

    func configureIfNeeded() {
        let initialOrientation = videoOrientation
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isConfigured { return }

            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority

            guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let vInput = try? AVCaptureDeviceInput(device: dev),
                  self.session.canAddInput(vInput) else {
                self.session.commitConfiguration()
                self.configNote = "找不到后置摄像头"
                DispatchQueue.main.async { self.showToast("找不到后置摄像头") }
                return
            }
            self.session.addInput(vInput)
            self.device = dev

            // 麦克风
            var hasMic = false
            if let mic = AVCaptureDevice.default(for: .audio),
               let aInput = try? AVCaptureDeviceInput(device: mic),
               self.session.canAddInput(aInput) {
                self.session.addInput(aInput)
                hasMic = true
            }

            // 视频输出
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
            var outOK = self.session.canAddOutput(self.videoOutput)
            if outOK {
                self.session.addOutput(self.videoOutput)
                if let conn = self.videoOutput.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = initialOrientation
                }
            }

            // 音频输出
            self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
            if self.session.canAddOutput(self.audioOutput) {
                self.session.addOutput(self.audioOutput)
            }

            // 1080p，优先 24fps，没有就用 30fps。放在加完输入输出之后设，避免被 session 改回默认格式
            var chosenFPS: Double = 30
            var fmtNote = ""
            let candidates = dev.formats.filter { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return d.width == 1920 && d.height == 1080
            }
            func supports(_ f: AVCaptureDevice.Format, _ fps: Double) -> Bool {
                return f.videoSupportedFrameRateRanges.contains { r in r.minFrameRate <= fps + 0.01 && fps <= r.maxFrameRate + 0.01 }
            }
            let fmt = candidates.first(where: { supports($0, 24) && supports($0, 30) })
                ?? candidates.first(where: { supports($0, 30) })
                ?? candidates.first
            if let f = fmt {
                do {
                    try dev.lockForConfiguration()
                    dev.activeFormat = f
                    chosenFPS = supports(f, 24) ? 24 : 30
                    let dur = CMTime(value: 1, timescale: Int32(chosenFPS))
                    dev.activeVideoMinFrameDuration = dur
                    dev.activeVideoMaxFrameDuration = dur
                    dev.unlockForConfiguration()
                } catch {
                    fmtNote = "设格式失败:\(error.localizedDescription)"
                }
            } else {
                fmtNote = "没找到1080p格式"
            }

            self.session.commitConfiguration()
            self.session.startRunning()

            let fd = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
            let conn = self.videoOutput.connection(with: .video)
            let connOK = conn?.isEnabled == true
            self.configNote = "格式\(fd.width)x\(fd.height)@\(Int(chosenFPS)) 输出\(outOK ? "✓" : "✗") 连接\(connOK ? "✓" : "✗") 麦克风\(hasMic ? "✓" : "✗") \(fmtNote)"

            let isoMin = dev.activeFormat.minISO
            let isoMax = min(dev.activeFormat.maxISO, 3200)
            let curISO = min(max(dev.iso, isoMin), isoMax)
            let curShutter = CMTimeGetSeconds(dev.exposureDuration)
            let shIdx = self.shutterOptions.enumerated().min(by: { abs($0.element - curShutter) < abs($1.element - curShutter) })?.offset ?? 4
            let zMax = min(dev.maxAvailableVideoZoomFactor, 8.0)

            DispatchQueue.main.async {
                self.frameRate = chosenFPS
                self.isoMin = isoMin
                self.isoMax = isoMax
                self.iso = curISO
                self.shutterIndex = shIdx
                self.zoomMax = zMax
                self.isConfigured = true
            }

            // 看门狗：3 秒内一帧都没来就提示看诊断
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                self.stateLock.lock()
                let fc = self.frameCount
                self.stateLock.unlock()
                if fc == 0 {
                    self.showToast("相机没出画面：点左上角 CineCam 看诊断信息")
                }
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    // MARK: - 手动参数

    func applyManualExposure() {
        let isoV = iso
        let sh = shutterOptions[min(max(shutterIndex, 0), shutterOptions.count - 1)]
        sessionQueue.async { [weak self] in
            guard let self = self, let d = self.device else { return }
            do {
                try d.lockForConfiguration()
                if self.manualExposure {
                    let dur = CMTime(value: Int64(sh * 1_000_000), timescale: 1_000_000)
                    let clamped = min(max(dur, d.activeFormat.minExposureDuration), d.activeFormat.maxExposureDuration)
                    let clampedISO = min(max(isoV, d.activeFormat.minISO), d.activeFormat.maxISO)
                    d.setExposureModeCustom(duration: clamped, iso: clampedISO, completionHandler: nil)
                } else {
                    if d.isExposureModeSupported(.continuousAutoExposure) {
                        d.exposureMode = .continuousAutoExposure
                    }
                }
                d.unlockForConfiguration()
            } catch { }
        }
    }

    func applyWhiteBalance() {
        let k = kelvin
        sessionQueue.async { [weak self] in
            guard let self = self, let d = self.device else { return }
            do {
                try d.lockForConfiguration()
                if self.manualWB, d.isWhiteBalanceModeSupported(.locked) {
                    let t = min(max(k, 2500.0), 9000.0)
                    let maxG = Float(d.maxWhiteBalanceGain)
                    let red = min(maxG, max(1.0, Float(pow(t / 5500.0, 0.6))))
                    let blue = min(maxG, max(1.0, Float(pow(5500.0 / t, 0.6))))
                    let gains = AVCaptureDevice.WhiteBalanceGains(redGain: red, greenGain: 1.0, blueGain: blue)
                    d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    d.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                d.unlockForConfiguration()
            } catch { }
        }
    }

    func applyFocus() {
        let pos = focus
        sessionQueue.async { [weak self] in
            guard let self = self, let d = self.device else { return }
            do {
                try d.lockForConfiguration()
                if self.manualFocus, d.isFocusModeSupported(.locked) {
                    d.setFocusModeLocked(lensPosition: min(max(pos, 0), 1), completionHandler: nil)
                } else if d.isFocusModeSupported(.continuousAutoFocus) {
                    d.focusMode = .continuousAutoFocus
                }
                d.unlockForConfiguration()
            } catch { }
        }
    }

    func applyZoom() {
        let z = zoom
        sessionQueue.async { [weak self] in
            guard let self = self, let d = self.device else { return }
            do {
                try d.lockForConfiguration()
                let clamped = min(max(z, 1.0), min(d.maxAvailableVideoZoomFactor, 8.0))
                d.videoZoomFactor = clamped
                d.unlockForConfiguration()
            } catch { }
        }
    }

    // MARK: - 取流

    private func processFrame(_ sampleBuffer: CMSampleBuffer) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var img = CIImage(cvPixelBuffer: pb)

        img = filter.apply(to: img)

        stateLock.lock()
        latestClean = img
        frameCount += 1
        stateLock.unlock()

        var out = img
        if letterbox { out = FilmFilter.letterbox(out) }
        if showZebra { out = FilmFilter.zebra(on: out) }

        previewView.present(out)

        stateLock.lock()
        let rec = recActive
        stateLock.unlock()
        if rec {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writeVideoFrame(out, pts: pts)
        }
    }

    private func writeVideoFrame(_ img: CIImage, pts: CMTime) {
        stateLock.lock()
        let w = writer
        let vi = videoInput
        let ad = adaptor
        let started = sessionStarted
        stateLock.unlock()

        guard let writer = w, writer.status == .writing, let vi = vi, vi.isReadyForMoreMediaData, let ad = ad else { return }
        if !started {
            writer.startSession(atSourceTime: pts)
            stateLock.lock(); sessionStarted = true; stateLock.unlock()
        }
        guard let pool = ad.pixelBufferPool else { return }
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        guard let out = pbOut else { return }
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(out), height: CVPixelBufferGetHeight(out))
        ciContext.render(img, to: out, bounds: rect, colorSpace: CGColorSpaceCreateDeviceRGB())
        ad.append(out, withPresentationTime: pts)
    }

    // MARK: - 录制

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard !isRecording else { return }
        guard let dev = device else { showToast("相机还没准备好"); return }
        let dims = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        let longSide = Int(max(dims.width, dims.height))
        let shortSide = Int(min(dims.width, dims.height))
        // 取流已经按当前界面方向旋转：横屏 1920×1080，竖屏 1080×1920
        let isLand = landscape
        let vw = isLand ? longSide : shortSide
        let vh = isLand ? shortSide : longSide

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cinecam-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: url)

        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let vSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: vw,
                AVVideoHeightKey: vh
            ]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            vi.expectsMediaDataInRealTime = true
            let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: vw,
                kCVPixelBufferHeightKey as String: vh
            ])
            let aSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128000
            ]
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            ai.expectsMediaDataInRealTime = true

            if writer.canAdd(vi) { writer.add(vi) }
            if writer.canAdd(ai) { writer.add(ai) }
            guard writer.startWriting() else {
                showToast("录制启动失败")
                return
            }

            stateLock.lock()
            self.writer = writer
            self.videoInput = vi
            self.audioInput = ai
            self.adaptor = ad
            self.sessionStarted = false
            self.recActive = true
            self.currentURL = url
            stateLock.unlock()

            DispatchQueue.main.async {
                self.recordStartDate = Date()
                self.recordingElapsed = 0
                self.isRecording = true
            }
        } catch {
            showToast("录制启动失败")
        }
    }

    private func stopRecording() {
        stateLock.lock()
        recActive = false
        let w = writer
        stateLock.unlock()
        guard let writer = w else {
            DispatchQueue.main.async { self.isRecording = false }
            return
        }
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            // 给音频线程一点时间结束在途的 append
            usleep(60000)
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            let url = self.currentURL
            writer.finishWriting {
                let ok = writer.status == .completed
                self.stateLock.lock()
                self.writer = nil
                self.videoInput = nil
                self.audioInput = nil
                self.adaptor = nil
                self.sessionStarted = false
                self.currentURL = nil
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.recordStartDate = nil
                }
                if ok, let url = url {
                    self.saveVideoToPhotos(url)
                } else {
                    self.showToast("录制保存失败")
                }
            }
        }
    }

    func updateRecordingTimer() {
        guard isRecording, let start = recordStartDate else { return }
        let t = Date().timeIntervalSince(start)
        if abs(t - recordingElapsed) > 0.4 { recordingElapsed = t }
    }

    // MARK: - 拍照

    func capturePhoto() {
        stateLock.lock()
        let img = latestClean
        stateLock.unlock()
        guard let img = img else {
            showToast("还没准备好")
            return
        }
        let ext = img.extent
        guard let cg = ciContext.createCGImage(img, from: ext) else {
            showToast("拍照失败")
            return
        }
        let ui = UIImage(cgImage: cg)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                self?.showToast("没有相册权限")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: ui)
            }) { ok, _ in
                self?.showToast(ok ? "照片已保存到相册" : "照片保存失败")
            }
        }
    }

    private func saveVideoToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                self?.showToast("没有相册权限，视频保存在临时目录")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, err in
                self?.showToast(ok ? "视频已保存到相册" : "视频保存失败：\(err?.localizedDescription ?? "")")
            }
        }
    }

    // MARK: - 诊断

    func refreshDiag(includeAverage: Bool) {
        stateLock.lock()
        let fc = frameCount
        stateLock.unlock()

        let flowing = fc > 0
        if flowing != framesFlowing { framesFlowing = flowing }

        let ext = previewView.lastImageExtent
        var lines: [String] = []
        lines.append("帧 \(fc) · 绘制成功 \(previewView.drawOK)/\(previewView.drawAttempts)")
        lines.append("图像 \(Int(ext.width))×\(Int(ext.height)) · 屏幕画布 \(Int(previewView.drawableSize.width))×\(Int(previewView.drawableSize.height))")
        lines.append("相机 \(session.isRunning ? "运行中" : "未运行")")
        lines.append(configNote)
        if previewView.lastError != "-" {
            lines.append("渲染异常: \(previewView.lastError)")
        }
        if includeAverage {
            lines.append("滤镜后画面均值 \(debugAverageRGB())")
        }
        let text = lines.joined(separator: "\n")
        if text != diagText { diagText = text }
    }

    /// 把最新一帧（套过滤镜）缩到 8×8 读一下平均颜色，用来判断是“画面本身是黑的”还是“显示环节出问题”
    private func debugAverageRGB() -> String {
        stateLock.lock()
        let img = latestClean
        stateLock.unlock()
        guard let img = img else { return "暂无图像" }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 8,
            kCVPixelBufferHeightKey as String: 8
        ]
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOut) == kCVReturnSuccess,
              let buf = pbOut else { return "缓冲创建失败" }
        ciContext.render(img, to: buf, bounds: CGRect(x: 0, y: 0, width: 8, height: 8), colorSpace: CGColorSpaceCreateDeviceRGB())
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf)?.assumingMemoryBound(to: UInt8.self) else { return "读取失败" }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        var r = 0, g = 0, b = 0
        for y in 0..<8 {
            for x in 0..<8 {
                let p = base + y * bpr + x * 4
                b += Int(p[0]); g += Int(p[1]); r += Int(p[2])
            }
        }
        return "R\(r / 64) G\(g / 64) B\(b / 64)"
    }

    // MARK: - 提示

    func showToast(_ msg: String) {
        DispatchQueue.main.async {
            self.toast = msg
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                if self.toast == msg { self.toast = nil }
            }
        }
    }
}

// MARK: - 视频 / 音频输出代理

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            stateLock.lock()
            let rec = recActive
            let started = sessionStarted
            let writerRef = writer
            let ai = audioInput
            stateLock.unlock()
            guard rec, started, let w = writerRef, w.status == .writing, let ai = ai, ai.isReadyForMoreMediaData else { return }
            ai.append(sampleBuffer)
            return
        }
        processFrame(sampleBuffer)
    }
}