import SwiftUI
import AppKit
import QuartzCore
import IOKit
import IOKit.ps
import Darwin


@main
struct OmenMuxApp: App {
    fileprivate static let minimumWidth: CGFloat = 780
    fileprivate static let minimumHeight: CGFloat = 300

    private var defaultWindowSize: CGSize {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return CGSize(width: Self.minimumWidth, height: Self.minimumHeight)
        }
        let available = screen.visibleFrame.size
        return CGSize(
            width: min(available.width, max(Self.minimumWidth, (available.width * 0.60).rounded())),
            height: min(available.height, max(Self.minimumHeight, (available.height * 0.72).rounded()))
        )
    }

    var body: some Scene {
        let size = defaultWindowSize
        Window("OMEN MUX", id: "main") { MuxWindow() }
            .defaultSize(width: size.width, height: size.height)
            .windowResizability(.contentMinSize)
    }
}

private struct GlassBackdropRegions: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

private struct WindowBrighteningMask: View {
    let regions: [CGRect]
    let isDark: Bool
    var opaque = false
    var darkOpacity = 0.47

    var body: some View {
        Canvas { context, size in
            var path = Path()
            path.addRect(CGRect(origin: .zero, size: size))
            for region in regions where region.width > 2 && region.height > 2 {
                path.addRoundedRect(in: region.insetBy(dx: 1, dy: 1),
                                    cornerSize: CGSize(width: 21, height: 21))
            }
            context.fill(path, with: .color(opaque ? .white : (isDark ? .black.opacity(darkOpacity) : .white.opacity(0.11))),
                         style: FillStyle(eoFill: true))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct WindowBackdropMaterial: NSViewRepresentable {
    let reduceTransparency: Bool
    let regions: [CGRect]
    let showsMaterial: Bool

    func makeNSView(context: Context) -> BackdropLayersView {
        BackdropLayersView()
    }

    func updateNSView(_ view: BackdropLayersView, context: Context) {
        view.update(reduceTransparency: reduceTransparency, regions: regions, showsMaterial: showsMaterial)
    }

    final class BackdropLayersView: NSView {
        private let windowMaterial = NSVisualEffectView()
        private var reduceTransparency = false
        private var requestedRegions: [CGRect] = []
        private var lastSize = CGSize.zero
        private var lastRegions: [CGRect] = []
        private var lastReduceTransparency: Bool?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            windowMaterial.material = .menu
            windowMaterial.wantsLayer = true
            windowMaterial.blendingMode = .behindWindow
            windowMaterial.state = .active
            windowMaterial.frame = bounds
            windowMaterial.autoresizingMask = [.width, .height]
            addSubview(windowMaterial)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            updateMask()
        }

        func update(reduceTransparency: Bool, regions: [CGRect], showsMaterial: Bool) {
            self.reduceTransparency = reduceTransparency
            requestedRegions = regions.filter { $0.width > 2 && $0.height > 2 }
            windowMaterial.isHidden = !showsMaterial
            windowMaterial.state = reduceTransparency ? .inactive : .active
            updateWindow()
            updateMask()
        }

        private func updateMask() {
            let size = bounds.size
            guard size.width > 0, size.height > 0,
                  size != lastSize || requestedRegions != lastRegions ||
                    reduceTransparency != lastReduceTransparency else { return }
            lastSize = size
            lastRegions = requestedRegions
            lastReduceTransparency = reduceTransparency
            guard !reduceTransparency, !requestedRegions.isEmpty else {
                windowMaterial.maskImage = nil
                return
            }
            windowMaterial.maskImage = makeMask(size: size, regions: requestedRegions)
        }

        private func makeMask(size: CGSize, regions: [CGRect]) -> NSImage {
            NSImage(size: size, flipped: true) { rect in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.setBlendMode(.copy)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(rect)
                // The cards use only their native clear-glass backdrop filter;
                // do not stack the window's menu blur underneath them.
                context.setFillColor(gray: 1, alpha: 0)
                for region in regions {
                    let inset = region.insetBy(dx: 1, dy: 1)
                    context.addPath(CGPath(roundedRect: inset, cornerWidth: 21,
                                           cornerHeight: 21, transform: nil))
                    context.fillPath()
                }
                return true
            }
        }

        private func updateWindow() {
            window?.isOpaque = reduceTransparency
            window?.backgroundColor = reduceTransparency ? .windowBackgroundColor : .clear
            window?.titlebarAppearsTransparent = !reduceTransparency
            window?.titlebarSeparatorStyle = .none
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateWindow()
        }
    }
}

@available(macOS 26.0, *)
private struct NativeCardGlass: NSViewRepresentable {
    let cornerRadius: CGFloat
    var blurRadius: Double = 2.3

    func makeNSView(context: Context) -> TunedNativeCardGlassView {
        let view = TunedNativeCardGlassView(frame: .zero)
        view.style = .clear
        view.cornerRadius = cornerRadius
        view.blurRadius = blurRadius
        return view
    }

    func updateNSView(_ view: TunedNativeCardGlassView, context: Context) {
        view.style = .clear
        view.cornerRadius = cornerRadius
        view.blurRadius = blurRadius
        view.scheduleFilterTuning()
    }
}

@available(macOS 26.0, *)
private final class TunedNativeCardGlassView: NSGlassEffectView {
    var blurRadius = 2.3
    private var tuningScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleFilterTuning()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        scheduleFilterTuning()
    }

    override func layout() {
        super.layout()
        scheduleFilterTuning()
    }

    func scheduleFilterTuning() {
        guard !tuningScheduled else { return }
        tuningScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.tuningScheduled = false
            self?.tuneNativeGlassFilters()
        }
    }

    private func tuneNativeGlassFilters() {
        guard let layer else { return }
        let radius = blurRadius

        func visit(_ layer: CALayer) {
            if let filters = layer.filters {
                var changed = false
                for filter in filters {
                    let object = filter as AnyObject
                    guard let keys = object.value(forKey: "inputKeys") as? [String],
                          keys.contains("inputBlurOpacity0") else { continue }
                    var values: [String: Double] = [
                        "inputBlurRadius": radius,
                        "inputRefractionOpacity": 0.5,
                        "inputFaceColorMatrixWhite": 1,
                        "inputFaceColorMatrixBlack": 0,
                        "inputBleedOpacity": 0,
                        "inputShadowOpacity": 0
                    ]
                    for band in 0..<5 {
                        values["inputBlurOpacity\(band)"] = 1
                        values["inputBlurDistance\(band)"] = 0
                    }
                    for (key, value) in values where keys.contains(key) {
                        guard (object.value(forKey: key) as? NSNumber)?.doubleValue != value else { continue }
                        object.setValue(value, forKey: key)
                        changed = true
                    }
                    if keys.contains("inputFaceColorMatrixFillColor"),
                       let fill = object.value(forKey: "inputFaceColorMatrixFillColor"),
                       CFGetTypeID(fill as CFTypeRef) == CGColor.typeID {
                        let color = fill as! CGColor
                        if color.alpha != 0 {
                            object.setValue(CGColor(gray: 0, alpha: 0), forKey: "inputFaceColorMatrixFillColor")
                            changed = true
                        }
                    }
                }
                if changed {
                    layer.filters = filters
                    for filter in filters {
                        let object = filter as AnyObject
                        guard let keys = object.value(forKey: "inputKeys") as? [String],
                              keys.contains("inputBlurOpacity0"),
                              let name = object.value(forKey: "name") as? String,
                              !name.isEmpty else { continue }
                        layer.setValue(radius, forKeyPath: "filters.\(name).inputBlurRadius")
                    }
                }
            }
            layer.sublayers?.forEach(visit)
        }
        visit(layer)
    }
}

private struct SelectedModeBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

private struct CardHoverLighting: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @State private var size = CGSize.zero
    @State private var pointer = UnitPoint.center
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        let lightRadius = max(155, min(320, max(size.width, size.height) * 0.62))

        content
            .overlay {
                if !reduceTransparency {
                    ZStack {
                        shape.fill(
                            RadialGradient(stops: [
                                .init(color: .white.opacity(colorScheme == .dark ? 0.07 : 0.24), location: 0),
                                .init(color: Color(red: 0.80, green: 0.88, blue: 1).opacity(colorScheme == .dark ? 0.035 : 0.11), location: 0.48),
                                .init(color: .clear, location: 1)
                            ],
                                           center: pointer, startRadius: 0, endRadius: lightRadius)
                        )
                        shape.strokeBorder(
                            RadialGradient(colors: [.white.opacity(colorScheme == .dark ? 0.34 : 1),
                                                                    .white.opacity(colorScheme == .dark ? 0.14 : 0.46), .clear],
                                           center: pointer, startRadius: 0, endRadius: lightRadius),
                            lineWidth: 1
                        )
                    }
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .contentShape(shape)
            .onContinuousHover { phase in
                switch phase {
                case let .active(location):
                    guard size.width > 0, size.height > 0 else { return }
                    let next = UnitPoint(x: min(1, max(0, location.x / size.width)),
                                         y: min(1, max(0, location.y / size.height)))
                    if hovering {
                        pointer = next
                    } else {
                        pointer = next
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            hovering = true
                        }
                    }
                case .ended:
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                        hovering = false
                    }
                }
            }
    }
}

struct MuxWindow: View {
    @State private var metrics = Metrics()
    @State private var sampler = MonitorSampler()
    @State private var isFullScreen = false
    @State private var viewportHeight: CGFloat = 0
    @State private var tintedGlass = MuxWindow.systemUsesTintedGlass()

    private static func systemUsesTintedGlass() -> Bool {
        let preferences = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let setting = preferences?["NSGlassDiffusionSetting"] as? NSNumber
            ?? preferences?["NSLiquidGlassSetting"] as? NSNumber
        return setting?.boolValue ?? false
    }
    @State private var current = "正在读取…"
    @State private var feedback = ""
    @State private var available = false
    @State private var fanAvailable = false
    @State private var fanMode: UInt8?
    @State private var profile: UInt8?
    @State private var gamingProfileSubmitted = false
    @State private var profileWritable = false
    @State private var autonomous: Bool?
    @State private var onACPower = false
    @State private var cpuTemperature: UInt8?
    @State private var renewalPausedForTemperature: Bool?
    @State private var working = false
    @State private var restartPrompt = false
    @State private var panelVisible = true
    @State private var pendingMode: UInt8?
    @State private var gpuMode: UInt8?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    private var cardBorder: Color {
        Color.primary.opacity(contrast == .increased ? 0.42 : 0.12)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: isFullScreen ? 18 : 20) {
                HStack(alignment: .firstTextBaseline) {
                    Text("设备控制").font(.system(size: isFullScreen ? 38 : 32, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if isFullScreen {
                        Label("实时监控", systemImage: "waveform.path")
                            .font(.system(size: 16, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    if working {
                        ProgressView().controlSize(.small)
                        Text("正在应用设置…").font(.callout).foregroundStyle(supportingTextColor)
                    } else if !feedback.isEmpty {
                        Label(feedback, systemImage: "info.circle")
                            .font(.callout)
                            .foregroundStyle(supportingTextColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(feedback)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Label(onACPower ? "外接电源供电" : "未检测到外接电源",
                          systemImage: onACPower ? "powerplug" : "battery.50")
                        .font(.callout)
                        .foregroundStyle(supportingTextColor)
                }

                if isFullScreen {
                    HStack(alignment: .top, spacing: 22) {
                        controls
                            .frame(minWidth: 300, idealWidth: 340, maxWidth: 370)
                            .frame(height: max(0, fullScreenDashboardHeight - 62), alignment: .top)
                        monitoringPanel
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    controls
                    monitoringPanel
                }
            }
            .padding(isFullScreen ? 16 : 24)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        .frame(minWidth: OmenMuxApp.minimumWidth, minHeight: OmenMuxApp.minimumHeight)
        .backgroundPreferenceValue(GlassBackdropRegions.self) { anchors in
            GeometryReader { geometry in
                windowBackdrop(regions: anchors.map { geometry[$0] })
            }
            .ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        .onAppear {
            isFullScreen = NSApp.windows.contains { $0.styleMask.contains(.fullScreen) }
        }
        .toolbarBackgroundVisibility(reduceTransparency ? .automatic : .hidden, for: .windowToolbar)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeOcclusionStateNotification)) { _ in
            panelVisible = NSApp.occlusionState.contains(.visible)
        }
        .task(id: panelVisible) {
            guard panelVisible else { return }
            if !SystemActivity.darkWake { refresh() }
            while !Task.isCancelled {
                if SystemActivity.darkWake {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let systemTint = Self.systemUsesTintedGlass()
                if tintedGlass != systemTint { tintedGlass = systemTint }
                let (sample, snapshot) = await sampler.read()
                guard !Task.isCancelled else { return }
                metrics = sample
                refreshControls(snapshot: snapshot)
                let interval = onACPower && NSApp.isActive ? 1 : 2
                try? await Task.sleep(for: .seconds(interval), tolerance: .milliseconds(100))
            }
        }
        .alert("重启后应用新的显卡模式", isPresented: $restartPrompt) {
            Button("稍后重启", role: .cancel) {}
            Button("立即重启") { restart() }
        } message: {
            Text("显卡设置已保存。请先保存工作。")
        }
    }

    private var controls: some View {
        Group {
            if isFullScreen {
                VStack(alignment: .leading, spacing: 12) {
                    controlSection("性能模式", icon: "gauge.with.dots.needle.67percent",
                        status: profileStatus) {
                        modeButton("性能", selected: profile == 0) { selectProfile("performance") }
                            .disabled(autonomous == nil)
                        modeButton("平衡", selected: profile == 1) { selectProfile("balanced") }
                        modeButton("省电", selected: profile == 2) { selectProfile("economy") }
                            .disabled((gpuMode != 0 && gpuMode != 2) || pendingMode == 1 || autonomous == nil)
                    }
                    .disabled(!profileWritable || profile.map { $0 > 2 } != false || working)
                    .frame(maxHeight: .infinity, alignment: .center)
                    Divider().padding(.horizontal, 18)
                    controlSection("风扇控制", icon: "fan",
                        status: fanMode.map { $0 == 1 ? "全速" : "自动" } ?? "暂无读数") {
                        modeButton("自动", selected: fanMode == 0) { request("auto", action: "fan") }
                        modeButton("全速", selected: fanMode == 1) { request("max", action: "fan") }
                    }
                    .disabled(!fanAvailable || working)
                    .frame(maxHeight: .infinity, alignment: .center)
                    Divider().padding(.horizontal, 18)
                    controlSection("显卡模式", icon: "display", status: current) {
                        modeButton("核显", selected: gpuMode == 2) { request("integrated") }
                        modeButton("混合", selected: gpuMode == 0) { request("hybrid") }
                        modeButton("直连", selected: gpuMode == 1) { request("discrete") }.disabled(profile == 2).help("请先退出省电模式再切换直连")
                    }
                    .disabled(!available || working)
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .padding(14)
                .background(glassCard(Color.clear, elevation: 0.17))
                .anchorPreference(key: GlassBackdropRegions.self, value: .bounds) { [$0] }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    controlCard("性能模式", icon: "gauge.with.dots.needle.67percent", status: profileStatus) {
                        modeButton("性能", selected: profile == 0) { selectProfile("performance") }.disabled(autonomous == nil)
                        modeButton("平衡", selected: profile == 1) { selectProfile("balanced") }
                        modeButton("省电", selected: profile == 2) { selectProfile("economy") }
                            .disabled((gpuMode != 0 && gpuMode != 2) || pendingMode == 1 || autonomous == nil)
                    }.disabled(!profileWritable || profile.map { $0 > 2 } != false || working)
                    controlCard("风扇控制", icon: "fan", status: fanMode.map { $0 == 1 ? "全速" : "自动" } ?? "暂无读数") {
                        modeButton("自动", selected: fanMode == 0) { request("auto", action: "fan") }
                        modeButton("全速", selected: fanMode == 1) { request("max", action: "fan") }
                    }.disabled(!fanAvailable || working)
                    controlCard("显卡模式", icon: "display", status: current) {
                        modeButton("核显", selected: gpuMode == 2) { request("integrated") }
                        modeButton("混合", selected: gpuMode == 0) { request("hybrid") }
                        modeButton("直连", selected: gpuMode == 1) { request("discrete") }.disabled(profile == 2).help("请先退出省电模式再切换直连")
                    }.disabled(!available || working)
                }
            }
        }
    }

    @ViewBuilder private func controlSection<Actions: View>(_ title: String, icon: String,
                status: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.system(size: 20, weight: .semibold))
            Text(status).font(.system(size: 17, weight: .medium)).foregroundStyle(supportingTextColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 44, alignment: .topLeading)
            HStack(spacing: 7, content: actions)
                .backgroundPreferenceValue(SelectedModeBounds.self) { anchor in
                    GeometryReader { proxy in
                        if let anchor { slidingSelection(in: proxy[anchor]) }
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func windowBackdrop(regions: [CGRect]) -> some View {
        let useNativeGlass: Bool
        if #available(macOS 26, *) {
            useNativeGlass = !tintedGlass && !reduceTransparency
        } else {
            useNativeGlass = false
        }
        return WindowBackdropMaterial(reduceTransparency: reduceTransparency,
                                      regions: tintedGlass || useNativeGlass ? [] : regions,
                                      showsMaterial: !useNativeGlass)
            .overlay {
                if #available(macOS 26, *), useNativeGlass {
                    NativeCardGlass(cornerRadius: 0, blurRadius: 8)
                        .mask {
                            WindowBrighteningMask(regions: regions, isDark: isDark, opaque: true)
                        }
                }
            }
            .overlay {
                if reduceTransparency {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    WindowBrighteningMask(regions: regions, isDark: isDark,
                                          darkOpacity: useNativeGlass ? 0.70 : 0.47)
                }
            }
            .overlay {
                if isFullScreen {
                    ZStack {
                        LinearGradient(
                            colors: isDark
                                ? [Color(red: 0.08, green: 0.11, blue: 0.16),
                                   Color(red: 0.15, green: 0.12, blue: 0.19)]
                                : [Color(red: 0.91, green: 0.96, blue: 0.99),
                                   Color(red: 0.94, green: 0.91, blue: 0.97)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                        GeometryReader { geometry in
                            RadialGradient(
                                colors: [Color(red: 0.31, green: 0.65, blue: 0.73)
                                    .opacity(isDark ? 0.15 : 0.22), .clear],
                                center: UnitPoint(x: 0.15, y: 0.72),
                                startRadius: 0, endRadius: geometry.size.width * 0.48
                            )
                        }
                    }
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var fullScreenDashboardHeight: CGFloat { max(0, viewportHeight - 86) }

    private var fullScreenMetricHeight: CGFloat { max(220, (fullScreenDashboardHeight - 74) / 2) }

    private var monitoringPanel: some View {
        let fans = metrics.fanRows()
        let rates = metrics.networkRate.split(separator: "\n")
        let memoryPercent = metrics.memoryTotal > 0
            ? Int((Double(metrics.memoryUsed) / Double(metrics.memoryTotal) * 100).rounded())
            : 0
        let content = VStack(alignment: .leading, spacing: isFullScreen ? 12 : 18) {
            if !isFullScreen {
                Label("实时监控", systemImage: "waveform.path")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }

            HStack(alignment: .top, spacing: isFullScreen ? 12 : 28) {
                monitorReading("CPU", icon: "cpu",
                               usage: metrics.cpu,
                               temperature: metrics.cpuTemperature,
                               fan: fans.first)
                if metrics.hybrid {
                    hybridCard(fans.dropFirst().first)
                } else {
                monitorReading(metrics.gpuName, icon: "display",
                               usage: metrics.gpu,
                               temperature: metrics.gpuTemperature,
                               fan: fans.dropFirst().first)
                }
            }

            if isFullScreen {
                HStack(alignment: .top, spacing: 12) {
                    fullScreenMetricCard("内存", icon: "memorychip") {
                        HStack(spacing: 26) {
                            statusRing(percent: memoryPercent, tint: .blue, size: 184, label: "内存")
                            VStack(alignment: .leading, spacing: 10) {
                                Text(metrics.memorySummary)
                                    .font(.system(size: 38, weight: .semibold))
                                    .monospacedDigit()
                                Text("已用内存").font(.title3).foregroundStyle(supportingTextColor)
                            }
                        }
                    }
                    fullScreenMetricCard("网速", icon: "network") {
                        HStack(spacing: 24) {
                            networkRateVisual(title: "下载", value: rates.first.map { String($0.dropFirst(2)) } ?? "—", symbol: "arrow.down")
                            networkRateVisual(title: "上传", value: rates.dropFirst().first.map { String($0.dropFirst(2)) } ?? "—", symbol: "arrow.up")
                        }
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) {
                        memoryStatus(memoryPercent).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        networkStatus(rates).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        memoryStatus(memoryPercent)
                        networkStatus(rates)
                    }
                }
                .font(.callout)
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(contrast == .increased ? 0.11 : 0.055),
                            in: RoundedRectangle(cornerRadius: 11))
            }
        }
        .padding(isFullScreen ? 0 : 20)
        return content.background {
            if !isFullScreen {
                glassCard(Color.clear, elevation: isDark ? 0.16 : 0.23)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .modifier(CardHoverLighting(radius: 22))
        .anchorPreference(key: GlassBackdropRegions.self, value: .bounds) { [$0] }
    }

    private func hybridCard(_ fan: (String,String)?) -> some View {
        let content = VStack(alignment: .leading, spacing: isFullScreen ? 22 : 10) {
            HStack {
                Label("GPU", systemImage: "display")
                    .font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Label(fan?.1 ?? "—", systemImage: "fanblades").foregroundStyle(supportingTextColor)
            }.font(.system(size: isFullScreen ? 20 : 14, weight: .medium))
            Grid(horizontalSpacing: 10, verticalSpacing: isFullScreen ? 22 : 10) {
                GridRow {
                    Text("Iris Xe").gridColumnAlignment(.leading)
                    Text(metrics.gpu.map { $0 == 0 ? "<1%" : "\($0)%" } ?? "—").frame(maxWidth: .infinity, alignment: .trailing)
                    Text(metrics.gpuTemperature.map { "\($0) °C" } ?? "—").frame(maxWidth: .infinity, alignment: .trailing)
                }
                GridRow {
                    Text("RTX 3060")
                    Text(metrics.rtx.map { "\($0)%" } ?? "—").frame(maxWidth: .infinity, alignment: .trailing)
                    Text(metrics.rtxTemperature.map { "\($0) °C" } ?? "—").frame(maxWidth: .infinity, alignment: .trailing)
                }
            }.font(.system(size: isFullScreen ? 26 : 18, weight: .semibold)).monospacedDigit()
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .padding(isFullScreen ? 45 : 20)
        .frame(minHeight: isFullScreen ? fullScreenMetricHeight : 144)
        return glassCard(content, radius: 19, elevation: isDark ? 0.08 : 0.15, darkClearOpacity: 0.10)
    }

    private func monitorReading(_ title: String, icon: String, usage: Int?,
                                temperature: Int?, fan: (String, String)?) -> some View {
        let fanLabel = fan?.0.contains("启动时") == true ? "风扇 · 启动时" : "风扇"
        let content = VStack(alignment: .leading, spacing: isFullScreen ? 8 : 18) {
            Label(title, systemImage: icon)
                .font(.system(size: 18, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            let value = usage.map { title == "Iris Xe" && $0 == 0 ? "<1%" : "\($0)%" } ?? "—"
            if isFullScreen {
                HStack(spacing: 28) {
                    statusRing(percent: usage ?? 0, tint: .blue, size: 184, label: "使用率", display: value)
                    VStack(alignment: .leading, spacing: 32) {
                        metricColumn("温度", value: temperature.map { "\($0) °C" } ?? "—")
                        metricColumn(fanLabel, value: fan?.1 ?? "—")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    metricColumn("使用率", value: value)
                    metricColumn("温度", value: temperature.map { "\($0) °C" } ?? "—")
                    metricColumn(fanLabel, value: fan?.1 ?? "—")
                }
            }
        }
        .padding(isFullScreen ? 80 : 20)
        .frame(minHeight: isFullScreen ? fullScreenMetricHeight : 144, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        return glassCard(content, radius: 19, elevation: isDark ? 0.08 : 0.15,
                         darkClearOpacity: 0.10)
            .modifier(CardHoverLighting(radius: 19))
    }

    private func fullScreenMetricCard<Content: View>(_ title: String, icon: String,
                                                     @ViewBuilder content: () -> Content) -> some View {
        let card = VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: icon)
                .font(.system(size: 18, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(isFullScreen ? 80 : 24)
        .frame(maxWidth: .infinity, minHeight: fullScreenMetricHeight, alignment: .center)
        return glassCard(card, radius: 19, darkClearOpacity: 0.10)
            .modifier(CardHoverLighting(radius: 19))
    }

    private func networkRateVisual(title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(.blue.gradient)
                .frame(width: 68, height: 68)
                .background(.blue.opacity(0.12), in: Circle())
            Text(title).font(.title3.weight(.medium)).foregroundStyle(supportingTextColor)
            Text(value)
                .font(.system(size: 44, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusRing(percent: Int, tint: Color, size: CGFloat, label: String, display: String? = nil) -> some View {
        let reading = display ?? "\(percent)%"
        let normalized = CGFloat(min(100, max(0, percent))) / 100
        return ZStack {
            Circle().stroke(tint.opacity(0.13), lineWidth: max(8, size * 0.075))
            Circle()
                .trim(from: 0, to: normalized)
                .stroke(tint.gradient, style: StrokeStyle(lineWidth: max(8, size * 0.075), lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 2) {
                Text(reading)
                    .font(.system(size: size * 0.24, weight: .semibold))
                    .monospacedDigit()
                Text(label).font(.system(size: size * 0.095, weight: .medium))
                    .foregroundStyle(supportingTextColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(reading)")
    }

    private var supportingTextColor: Color {
        Color.primary.opacity(contrast == .increased ? 1 : (isDark ? 0.92 : 0.86))
    }

    private func metricColumn(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout.weight(.medium)).foregroundStyle(supportingTextColor)
            Text(value)
                .font(.system(size: isFullScreen ? 27 : 21, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func memoryStatus(_ percent: Int) -> some View {
        HStack(spacing: 9) {
            Label("内存", systemImage: "memorychip").foregroundStyle(supportingTextColor)
            Text("\(percent)% · \(metrics.memorySummary)")
        }
        .accessibilityElement(children: .combine)
    }

    private func networkStatus(_ rates: [Substring]) -> some View {
        HStack(spacing: 9) {
            Label("网络", systemImage: "network").foregroundStyle(supportingTextColor)
            Text("下载 " + (rates.first.map { String($0.dropFirst(2)) } ?? "—")).fontWeight(.medium)
            Text("上传 " + (rates.dropFirst().first.map { String($0.dropFirst(2)) } ?? "—")).fontWeight(.medium)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func controlCard<Actions: View>(_ title: String, icon: String, status: String,
                                            @ViewBuilder actions: () -> Actions) -> some View {
        let content = VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(status).font(.callout.weight(.medium)).foregroundStyle(supportingTextColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 34, alignment: .topLeading)
            HStack(spacing: 6, content: actions)
                .backgroundPreferenceValue(SelectedModeBounds.self) { anchor in
                    GeometryReader { proxy in
                        if let anchor {
                            slidingSelection(in: proxy[anchor])
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(isFullScreen ? 18 : 16)
        .frame(maxHeight: isFullScreen ? .infinity : nil)
        .frame(maxWidth: .infinity, alignment: .leading)
        glassCard(content, elevation: 0.17)
            .modifier(CardHoverLighting(radius: 22))
            .anchorPreference(key: GlassBackdropRegions.self, value: .bounds) { [$0] }
    }

    @ViewBuilder private func glassCard<Content: View>(_ content: Content, radius: CGFloat = 22, elevation: Double = 0.14,
                                                        darkClearOpacity: Double = 0.50) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        if #available(macOS 26, *), !reduceTransparency {
            content.background {
                ZStack {
                    if tintedGlass && !isDark {
                        shape.fill(.white.opacity(0.80))
                    } else {
                        shape.fill(.black.opacity(isDark ? (tintedGlass ? 0.50 : darkClearOpacity) : 0.065))
                    }
                    NativeCardGlass(cornerRadius: radius)
                }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .overlay {
                        shape.strokeBorder(
                            LinearGradient(colors: [
                                .white.opacity(isDark ? (contrast == .increased ? 0.28 : 0.16) : (contrast == .increased ? 0.90 : 0.72)),
                                .white.opacity(isDark ? 0.055 : (contrast == .increased ? 0.42 : 0.18)),
                                .black.opacity(isDark ? 0.36 : (contrast == .increased ? 0.30 : 0.22))
                            ], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                    }
                    .overlay {
                        shape.strokeBorder(
                            LinearGradient(colors: [.white.opacity(isDark ? 0.035 : 0.20), .clear,
                                                    .black.opacity(isDark ? 0.08 : 0.04)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 3
                        )
                        .blur(radius: 1.8)
                        .clipShape(shape)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .shadow(color: .black.opacity(isDark ? (elevation >= 0.20 ? 0.18 : 0.14)
                                                : (tintedGlass ? 0.07 : (elevation >= 0.20 ? 0.13 : 0.16))),
                    radius: elevation >= 0.20 ? 16 : 15, x: 0, y: 7)
        } else {
            content.background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay { shape.strokeBorder(cardBorder).allowsHitTesting(false) }
        }
    }

    private func buttonGlassSurface(_ fill: Color) -> some View {
        let shape = Capsule()
        return ZStack {
            if !reduceTransparency {
                shape.fill(.ultraThinMaterial)
            }
            shape.fill(fill)
            if !reduceTransparency {
                shape.fill(
                    LinearGradient(colors: [.white.opacity(isDark ? 0.08 : 0.22), .clear,
                                            .black.opacity(isDark ? 0.08 : 0.04)],
                                   startPoint: .top, endPoint: .bottom)
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func slidingSelection(in rect: CGRect) -> some View {
        let allowsStretch = !reduceMotion

        let systemFill = NSColor.selectedContentBackgroundColor
        let selectedFill = systemFill.usingColorSpace(.deviceRGB).map { color in
            NSColor(deviceHue: color.hueComponent,
                    saturation: min(1, color.saturationComponent * 1.18),
                    brightness: color.brightnessComponent,
                    alpha: color.alphaComponent)
        } ?? systemFill
        let capsule = buttonGlassSurface(
            Color(nsColor: selectedFill).opacity(reduceTransparency ? 1 : 0.96)
        )
            .overlay {
                Capsule().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.78), .white.opacity(0.19)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.8
                )
            }

        return capsule
            .frame(width: rect.width, height: rect.height)
            .keyframeAnimator(initialValue: 1.0, trigger: rect.midX) { view, stretch in
                view.scaleEffect(x: allowsStretch ? stretch : 1, y: 1)
            } keyframes: { _ in
                LinearKeyframe(1.0, duration: 0.025)
                CubicKeyframe(1.22, duration: 0.26)
                CubicKeyframe(0.96, duration: 0.39)
                SpringKeyframe(1.0, duration: 0.45, spring: .bouncy)
            }
            .position(x: rect.midX, y: rect.midY)
            .animation(reduceMotion ? nil : .spring(response: 0.90, dampingFraction: 0.82), value: rect)
    }

    private func modeButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            let label = ZStack {
                Label(title, systemImage: "checkmark")
                    .labelStyle(.titleAndIcon)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                    .opacity(selected ? 0 : 1)
                    .accessibilityHidden(true)
            }
            .font(.system(size: isFullScreen ? 17 : 15, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, isFullScreen ? 14 : 10)
            .frame(minHeight: isFullScreen ? 40 : 32)
            .foregroundStyle(selected ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
            .contentShape(Capsule())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: selected)
            label.background {
                if !selected {
                    if #available(macOS 26, *), !reduceTransparency {
                        buttonGlassSurface(.primary.opacity(isDark ? 0.03 : 0.09))
                            .overlay {
                                Capsule().strokeBorder(.white.opacity(isDark ? 0.20 : 0.30), lineWidth: 0.8)
                            }
                    } else {
                        Capsule().fill(.quaternary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .anchorPreference(key: SelectedModeBounds.self, value: .bounds) { selected ? $0 : nil }
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func refresh() {
        pendingMode = nil
        gpuMode = nil
        let service = findMuxService()
        guard service != IO_OBJECT_NULL else {
            current = "尚未加载 OMEN MUX 驱动"
            available = false
            return
        }
        defer { IOObjectRelease(service) }

        func value(_ name: String) -> UInt8? {
            let property = IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)
            return (property?.takeRetainedValue() as? NSNumber)?.uint8Value
        }
        let canWrite = IORegistryEntryCreateCFProperty(
            service, "OmenMuxDirectWriteEnabled" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? Bool
        guard let mode = value("OmenMuxModeByte") else {
            current = "固件未返回模式"
            available = false
            return
        }
        gpuMode = mode & 0x7f
        switch mode & 0x7f {
        case 0:
            if XeMode.verified {
                gpuMode = 2
                current = "当前：核显模式 · Xe"
            } else if XeMode.off {
                gpuMode = nil
                current = "核显模式未通过验证"
            } else { current = "当前：混合模式" }
        case 1: current = "当前：独显直连"
        default: current = String(format: "当前固件模式：0x%02x", mode)
        }
        available = canWrite == true && (mode & 0x7f) <= 1
        pendingMode = value("OmenMuxPendingMode")
        if XeMode.pending {
            pendingMode = XeMode.requested ? 2 : 0
            current += XeMode.requested ? "\n待重启：核显模式" : "\n待重启：混合模式"
        } else if let pending = pendingMode {
            current += pending == 0 ? "\n待重启确认：混合模式" : "\n待重启确认：独显直连"
        }
    }

    private func refreshControls(snapshot: MuxSnapshot? = MuxSnapshot.read()) {
        if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            let supply = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
            onACPower = supply == kIOPMACPowerKey
        } else {
            onACPower = false
        }
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        let status = sysctlbyname("debug.omen_hwp.autonomous", &value, &size, nil, 0)
        autonomous = status == 0 && size == MemoryLayout<Int32>.size ? value != 0 : nil

        fanAvailable = snapshot?.live == true && snapshot?.enabled("OmenFanControlEnabled") == true
        fanMode = snapshot?.fanMode
        gamingProfileSubmitted = snapshot?.accepted != nil
        profile = snapshot?.live == true ? snapshot?.profile : nil
        profileWritable = snapshot?.live == true && snapshot?.enabled("OmenPerformanceControlEnabled") == true
        cpuTemperature = snapshot?.temperature
        renewalPausedForTemperature = RenewalDisplay.paused()
    }

    private var profileStatus: String {
        guard let profile, profile <= 2 else { return "暂无读数" }
        let name = ["性能", "平衡", "省电"][Int(profile)]
        let policy = "当前：" + name + "模式"
        guard let autonomous else { return policy + "\n选频控制不可用" }
        guard profile == 0, autonomous else {
            return policy + (autonomous ? "\nP 核自动选频" : "\n系统选频")
        }
        guard profileWritable, gamingProfileSubmitted else { return policy + "\n固件续档不可用" }
        if !onACPower { return policy + "\n续档暂停，等待外接电源" }
        guard let cpuTemperature, cpuTemperature > 0 else { return policy + "\n续档暂停，等待读取温度" }
        guard let renewalPausedForTemperature else { return policy + "\n等待后台续档状态" }
        if renewalPausedForTemperature {
            return policy + "\n续档暂停，低于 \(PerformanceRenewal.temperatureLimit)°C 恢复"
        }
        if cpuTemperature >= PerformanceRenewal.temperatureLimit {
            return policy + "\n≥98°C 连续 15 秒后暂停续档"
        }
        return policy + "\nP 核自动选频 · 90 秒续档"
    }

    private func selectProfile(_ target: String) {
        guard !working, let executable = Bundle.main.url(forAuxiliaryExecutable: "omen-profile-service") else { return }
        working = true
        Task {
            let result = await Task.detached {
                Self.run(executable, arguments: ["--select", target])
            }.value
            refreshControls()
            working = false
            feedback = result.output
        }
    }

    private func request(_ target: String, action: String = "set") {
        if target == "integrated" && (gpuMode == 1 || pendingMode == 1) {
            feedback = "请先切换到混合模式并重启。"
            return
        }
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "omen-mux") else {
            feedback = "找不到显卡切换程序。"
            return
        }
        working = true
        Task {
            let result = await Task.detached {
                Self.run(executable, arguments: [action, target])
            }.value
            feedback = result.output
            working = false
            refresh()
            let expected: UInt8 = target == "integrated" ? 2 : (target == "hybrid" ? 0 : 1)
            if action == "set", result.success, pendingMode == expected {
                restartPrompt = true
            }
        }
    }

    private func restart() {
        working = true
        Task {
            let result = await Task.detached {
                Self.run(URL(fileURLWithPath: "/usr/bin/osascript"),
                         arguments: ["-e", "tell application \"System Events\" to restart"])
            }.value
            working = false
            if !result.success {
                feedback = "无法请求重启。请从苹果菜单选择重新启动。\n" + result.output
            }
        }
    }

    private nonisolated static func run(_ executable: URL, arguments: [String])
        -> (success: Bool, output: String) {
        runMuxCommand(executable, arguments, timeout: 45)
    }
}
