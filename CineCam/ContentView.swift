import SwiftUI
import AVFoundation
import CoreMotion
import UIKit

// MARK: - 水平仪（陀螺仪/加速度计）

final class LevelMonitor: ObservableObject {
    @Published var roll: Double = 0
    private let mm = CMMotionManager()

    func start() {
        guard mm.isAccelerometerAvailable else { return }
        mm.accelerometerUpdateInterval = 1.0 / 20.0
        mm.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let a = data?.acceleration else { return }
            self?.roll = atan2(a.x, -a.y) * 180.0 / .pi
        }
    }

    func stop() {
        mm.stopAccelerometerUpdates()
    }
}

// MARK: - 预览视图包装

struct CameraPreviewView: UIViewRepresentable {
    let view: MetalPreviewView
    func makeUIView(context: Context) -> MetalPreviewView { view }
    func updateUIView(_ uiView: MetalPreviewView, context: Context) {}
}

// MARK: - 主界面

struct ContentView: View {
    @StateObject private var engine = CameraEngine()
    @StateObject private var level = LevelMonitor()
    @State private var panel: PanelKind? = nil
    @State private var showFilters = false
    @State private var showDebug = false

    enum PanelKind: String {
        case iso = "ISO"
        case shutter = "快门"
        case wb = "白平衡"
        case focus = "对焦"
        case zoom = "变焦"
    }

    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraPreviewView(view: engine.previewView)
                .ignoresSafeArea()

            // 网格
            if engine.showGrid {
                GeometryReader { geo in
                    Path { p in
                        for i in 1...2 {
                            let x = geo.size.width * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: geo.size.height))
                            let y = geo.size.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: geo.size.width, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.35), lineWidth: 1)
                }
                .allowsHitTesting(false)
            }

            // 水平仪
            if engine.showLevel {
                GeometryReader { geo in
                    let leveled = abs(level.roll) < 1.5
                    ZStack {
                        Capsule()
                            .fill(leveled ? Color.green : Color.white)
                            .frame(width: 160, height: 2)
                            .rotationEffect(.degrees(level.roll))
                        Rectangle()
                            .fill(leveled ? Color.green : Color.white)
                            .frame(width: 2, height: 12)
                    }
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .allowsHitTesting(false)
            }

            // 前端控制层
            VStack(spacing: 0) {
                topBar
                chipsRow
                Spacer()
                if let p = panel {
                    controlPanel(p)
                }
                if showFilters {
                    filterStrip
                }
                bottomBar
            }

            if showDebug {
                VStack(alignment: .leading, spacing: 5) {
                    Text("诊断（再点左上角 CineCam 关闭）")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.yellow)
                    ForEach(Array(engine.diagText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 14)
                .padding(.top, 56)
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .onReceive(timer) { _ in
            engine.updateRecordingTimer()
            engine.refreshDiag(includeAverage: showDebug)
        }
        .onAppear {
            engine.requestPermissionAndStart()
        }
        .onDisappear {
            engine.stopSession()
            level.stop()
        }
        .onChange(of: engine.showLevel) { on in
            if on { level.start() } else { level.stop() }
        }
        .overlay(alignment: .top) {
            if let t = engine.toast {
                Text(t)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .padding(.top, 74)
                    .transition(.opacity)
            }
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack {
            Button {
                showDebug.toggle()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(engine.framesFlowing ? Color.green : Color.gray)
                        .frame(width: 7, height: 7)
                    Text("CineCam")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
            Spacer()
            if engine.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    Text(timeString(engine.recordingElapsed))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
            Spacer()
            Text("1080P · \(Int(engine.frameRate))FPS")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(Color.black.opacity(0.35))
    }

    private var chipsRow: some View {
        HStack(spacing: 8) {
            chip("网格", engine.showGrid) { engine.showGrid.toggle() }
            chip("水平仪", engine.showLevel) { engine.showLevel.toggle() }
            chip("斑马纹", engine.showZebra) { engine.showZebra.toggle() }
            chip("2.39", engine.letterbox) { engine.letterbox.toggle() }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.35))
    }

    private func chip(_ title: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? Color.black : Color.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(on ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
        }
    }

    // MARK: 右侧参数按钮

    private func sideButton(_ title: String, _ kind: PanelKind) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) {
                panel = (panel == kind) ? nil : kind
            }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(panel == kind ? Color.black : Color.white)
                .frame(width: 54, height: 34)
                .background(panel == kind ? Color.yellow : Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: 参数面板

    private func controlPanel(_ p: PanelKind) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(p.rawValue)
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                switch p {
                case .iso, .shutter:
                    toggleButton(engine.manualExposure ? "手动" : "自动") {
                        engine.manualExposure.toggle()
                        engine.applyManualExposure()
                    }
                case .wb:
                    toggleButton(engine.manualWB ? "手动" : "自动") {
                        engine.manualWB.toggle()
                        engine.applyWhiteBalance()
                    }
                case .focus:
                    toggleButton(engine.manualFocus ? "手动" : "自动") {
                        engine.manualFocus.toggle()
                        engine.applyFocus()
                    }
                case .zoom:
                    EmptyView()
                }
            }

            switch p {
            case .iso:
                HStack {
                    Slider(value: Binding(get: { Double(engine.iso) },
                                          set: { engine.iso = Float($0) }),
                           in: Double(engine.isoMin)...Double(engine.isoMax), step: 10,
                           onEditingChanged: { editing in if !editing { engine.applyManualExposure() } })
                    Text("\(Int(engine.iso))")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: 52, alignment: .trailing)
                }
                .disabled(!engine.manualExposure)
                .opacity(engine.manualExposure ? 1 : 0.4)

            case .shutter:
                HStack {
                    Slider(value: Binding(get: { Double(engine.shutterIndex) },
                                          set: { engine.shutterIndex = Int($0.rounded()) }),
                           in: 0...Double(engine.shutterOptions.count - 1), step: 1,
                           onEditingChanged: { editing in if !editing { engine.applyManualExposure() } })
                    Text(engine.shutterText)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: 60, alignment: .trailing)
                }
                .disabled(!engine.manualExposure)
                .opacity(engine.manualExposure ? 1 : 0.4)

            case .wb:
                HStack {
                    Slider(value: Binding(get: { engine.kelvin },
                                          set: { engine.kelvin = $0 }),
                           in: 2500...9000, step: 50,
                           onEditingChanged: { editing in if !editing { engine.applyWhiteBalance() } })
                    Text("\(Int(engine.kelvin))K")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: 60, alignment: .trailing)
                }
                .disabled(!engine.manualWB)
                .opacity(engine.manualWB ? 1 : 0.4)

            case .focus:
                HStack {
                    Text("近")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                    Slider(value: Binding(get: { Double(engine.focus) },
                                          set: { engine.focus = Float($0) }),
                           in: 0...1,
                           onEditingChanged: { editing in if !editing { engine.applyFocus() } })
                    Text("远")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .disabled(!engine.manualFocus)
                .opacity(engine.manualFocus ? 1 : 0.4)

            case .zoom:
                HStack {
                    Slider(value: Binding(get: { Double(engine.zoom) },
                                          set: { engine.zoom = CGFloat($0) }),
                           in: 1...Double(engine.zoomMax), step: 0.1,
                           onEditingChanged: { editing in if !editing { engine.applyZoom() } })
                    Text(String(format: "%.1fx", engine.zoom))
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(width: 52, alignment: .trailing)
                }
            }
        }
        .padding(14)
        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func toggleButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.yellow, in: Capsule())
        }
    }

    // MARK: 滤镜条

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FilmFilter.allCases) { f in
                    Button {
                        engine.filter = f
                    } label: {
                        Text(f.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(engine.filter == f ? Color.black : Color.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(engine.filter == f ? Color.yellow : Color.black.opacity(0.55), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .padding(.bottom, 4)
    }

    // MARK: 底栏

    private var bottomBar: some View {
        HStack(alignment: .center) {
            // 右侧参数按钮竖列放在底栏上方右侧，这里放拍照
            Button {
                engine.capturePhoto()
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 20))
                    Text("照片")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(width: 64, height: 52)
            }

            Spacer()

            // 录制键
            Button {
                engine.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 4)
                        .frame(width: 76, height: 76)
                    if engine.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.red)
                            .frame(width: 30, height: 30)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 60, height: 60)
                    }
                }
            }
            .disabled(!engine.isConfigured)

            Spacer()

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    showFilters.toggle()
                    if showFilters { panel = nil }
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "camera.filters")
                        .font(.system(size: 20))
                    Text(engine.filter.name)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(showFilters ? Color.yellow : Color.white)
                .frame(width: 64, height: 52)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .background(Color.black.opacity(0.55))
        .overlay(alignment: .topTrailing) {
            // 参数按钮竖列（放在底栏右侧上方）
            VStack(spacing: 8) {
                sideButton("ISO", .iso)
                sideButton("快门", .shutter)
                sideButton("白平衡", .wb)
                sideButton("对焦", .focus)
                sideButton("变焦", .zoom)
            }
            .padding(.trailing, 10)
            .offset(y: -240)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}