//
//  AIPanelView.swift
//  boringNotch
//
//  AI 面板：调用本机 notch-ai 服务（.work/notch-ai/server.js）。
//  服务负责持有模型凭据，这里只访问 127.0.0.1。
//

import AppKit
import AVFoundation
import Speech
import SwiftUI

// MARK: - AI 面板
// 调用本机 notch-ai 服务（.work/notch-ai/server.js）。
// 放在 ContentView.swift 内是为了不手改 .xcodeproj 的 target 文件列表。
/// 首页快捷输入 → AI 页的一次性交接（避免两处各写一套发送逻辑）
@MainActor
/// 诊断日志：本地服务落盘（app 沙箱内的文件外部读不到，TCC 会拦）
/// 服务不在线时静默失败，绝不影响功能。
func dlog(_ format: String, _ args: CVarArg...) {
    let msg = String(format: format, arguments: args)
    guard let url = URL(string: "http://127.0.0.1:47821/api/log") else { return }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.timeoutInterval = 2
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["msg": msg])
    URLSession.shared.dataTask(with: req).resume()
}

// MARK: - 语音输入（Apple 端上识别，支持停顿后续说）
/// 关键设计：SFSpeechRecognizer 的「一段话说完」会 finalize，但用户还没说完。
/// 所以引擎常开、每个识别任务结束后把文本累积到 committed，再开新任务接着听；
/// 只有用户主动停止（打字/提交/收起）才真正关麦。
@MainActor
final class VoiceInput: ObservableObject {
    static let shared = VoiceInput()
    @Published private(set) var isListening = false
    @Published private(set) var lastError: String?
    private(set) var latestText: String = ""

    var onText: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var starting = false
    private var userStopped = true
    private var tapInstalled = false
    /// 续听单飞锁：段落结束和任务报错都会调 restartTask，不加锁会并发开两个任务互相覆盖
    private var restarting = false
    /// 已确认的文本（跨多次识别任务累积）
    private var committed = ""

    func toggle() { isListening ? stop() : start() }

    func start() {
        guard !isListening, !starting else { return }
        starting = true
        userStopped = false
        committed = ""
        latestText = ""
        lastError = nil

        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.starting = false
                    self.lastError = "语音识别未授权（系统设置 → 隐私与安全性 → 语音识别）"
                    dlog("[Voice] 未授权 raw=%d", status.rawValue)
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    Task { @MainActor in
                        guard granted else {
                            self.starting = false
                            self.lastError = "麦克风未授权（系统设置 → 隐私与安全性 → 麦克风）"
                            dlog("[Voice] 麦克风未授权")
                            return
                        }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        defer { starting = false }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), rec.isAvailable else {
            lastError = "本机中文语音识别不可用"
            dlog("[Voice] recognizer 不可用")
            return
        }
        recognizer = rec

        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        dlog("[Voice] 输入格式 %.0fHz %dch", fmt.sampleRate, fmt.channelCount)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            lastError = "没有可用的麦克风输入"
            cleanup()
            return
        }

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
                self?.request?.append(buffer)
            }
            tapInstalled = true
        }
        engine.prepare()
        if !engine.isRunning {
            do { try engine.start() } catch {
                lastError = "麦克风启动失败：\(error.localizedDescription)"
                dlog("[Voice] 引擎启动失败 %@", error.localizedDescription)
                cleanup()
                return
            }
        }

        isListening = true
        dlog("[Voice] 开始监听 onDevice=%d", rec.supportsOnDeviceRecognition ? 1 : 0)
        startTask()
    }

    /// 开一段新的识别任务（引擎保持运行，音频不断流）
    private func startTask() {
        guard let rec = recognizer, isListening, !userStopped else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    let seg = result.bestTranscription.formattedString
                    let combined = self.committed + seg
                    self.latestText = combined
                    self.onText?(combined)

                    if result.isFinal {
                        // 这一段说完了，但用户可能还要接着说：累积后自动续听
                        self.committed = combined
                        dlog("[Voice] 段落结束，累积 %d 字，续听", combined.count)
                        self.restartTask()
                    }
                }
                if error != nil, !self.userStopped {
                    dlog("[Voice] 任务错误，续听：%@", error?.localizedDescription ?? "")
                    self.restartTask()
                }
            }
        }
    }

    private func restartTask() {
        guard isListening, !userStopped, !restarting else { return }
        restarting = true
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.restarting = false
            self?.startTask()
        }
    }

    func stop() {
        guard isListening || starting else { return }
        userStopped = true
        isListening = false
        starting = false
        restarting = false
        dlog("[Voice] 停止监听（累积 %d 字）", committed.count)
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        committed = ""
    }

    private func cleanup() {
        isListening = false
        starting = false
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        request = nil
        task = nil
    }
}

/// 打开态的基准内容高度：首页要给快捷输入条留位置，AI 页沿用同一基准，
/// 两页互切时高度不动（一缩就可能把鼠标裁出面板 → 自动收起）
let panelBaselineHeight: CGFloat = openNotchSize.height

final class AIQuickSubmit: ObservableObject {
    static let shared = AIQuickSubmit()
    private var queued: String?

    func queue(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        queued = t.isEmpty ? nil : t
    }

    func take() -> String? {
        defer { queued = nil }
        return queued
    }
}

/// 面板高度必须「视图层 + 窗口层」一起改：只改 vm.notchSize 会被窗口高度裁掉，
/// 只改窗口则会和 NotchShape 的圆角对不上。窗口上沿固定贴屏幕顶端。
@MainActor
enum PanelHeightCoordinator {

    private static var pendingTarget: CGFloat?
    private static var pendingVM: BoringViewModel?
    private static var pendingWindow: NSWindow?
    private static var pollTimer: Timer?

    /// 缩小的时机很关键：面板底边往上一收，鼠标若正落在被收掉的那一段，
    /// SwiftUI 立刻判定 onHover(false)，100ms 后把面板关掉（表现为「切页时抽一下然后自己消失」）。
    /// 所以缩小前先看指针在不在新范围内，不在就挂起，等指针移开再收。
    /// force=true：切页时用。此时 ContentView 已抑制「离场即关闭」，可以直接收缩。
    static func apply(contentHeight: CGFloat, vm: BoringViewModel, window: NSWindow?, force: Bool = false) {
        guard vm.notchState == .open else { return }
        let target = max(panelBaselineHeight, min(contentHeight, maxPanelContentHeight))
        guard abs(target - vm.notchSize.height) > 0.5 else { clearPending(); return }

        if target > vm.notchSize.height {
            clearPending()
            dlog("[PanelHeight] 撑高 %.0f -> %.0f", vm.notchSize.height, target)
            setHeight(target, vm: vm, window: window)
        } else if force || canShrinkSafely(to: target, window: window) {
            dlog("[PanelHeight] 收回到 %.0f", target)
            setHeight(target, vm: vm, window: window)
            clearPending()
        } else {
            dlog("[PanelHeight] 指针在待收区域，挂起缩到 %.0f", target)
            pendingTarget = target
            pendingVM = vm
            pendingWindow = window
            startPolling()
        }
    }

    static func reset(vm: BoringViewModel, window: NSWindow?) {
        clearPending()
        vm.setPanelContentHeight(openNotchSize.height)
        resizeWindow(toContentHeight: openNotchSize.height, window: window)
    }

    /// 指针必须落在缩小后的可视范围内（留 14px 余量），否则会触发 onHover(false)
    private static func canShrinkSafely(to target: CGFloat, window: NSWindow?) -> Bool {
        guard let w = window, let screenFrame = (w.screen ?? NSScreen.main)?.frame else { return true }
        let y = NSEvent.mouseLocation.y
        let bottom = screenFrame.maxY - (target + shadowPadding)
        return y > bottom + 14 && y < screenFrame.maxY
    }

    private static func startPolling() {
        guard pollTimer == nil else { return }
        let deadline = Date().addingTimeInterval(3.0)
        dlog("[PanelHeight] 观察指针最多 3s，等它离开待收区域")
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in tick(deadline: deadline) }
        }
    }

    private static func tick(deadline: Date) {
        guard let target = pendingTarget, let vm = pendingVM else { clearPending(); return }
        guard vm.notchState == .open, Date() < deadline else {
            dlog("[PanelHeight] 放弃挂起的缩小")
            clearPending()
            return
        }
        if canShrinkSafely(to: target, window: pendingWindow) {
            dlog("[PanelHeight] 指针已移开，收回到 %.0f", target)
            setHeight(target, vm: vm, window: pendingWindow)
            clearPending()
        }
    }

    private static func clearPending() {
        pendingTarget = nil
        pendingVM = nil
        pendingWindow = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private static func setHeight(_ content: CGFloat, vm: BoringViewModel, window: NSWindow?) {
        let growing = content > vm.notchSize.height
        let spring = Animation.spring(response: 0.42, dampingFraction: 0.86, blendDuration: 0)

        // 顺序很关键：SwiftUI 的根视图会被内容撑高，如果窗口还没跟上，
        // 内容就会在矮窗口里垂直居中（日志实测 y=-191 → 0），表现为整体下沉。
        // 所以长高时先把窗口撑到位，再让内容长；缩小时反过来，形状先收、窗口延迟 0.5s 再收。
        if growing {
            resizeWindow(toContentHeight: content, window: window)
            withAnimation(spring) { vm.setPanelContentHeight(content) }
        } else {
            withAnimation(spring) { vm.setPanelContentHeight(content) }
            resizeWindow(toContentHeight: content, window: window)
        }
    }

    /// WindowProbe 有时还没回调（视图刚插入），兜底从 NSApp 里找刘海窗口
    private static func notchWindow(_ candidate: NSWindow?) -> NSWindow? {
        if let candidate { return candidate }
        let found = NSApp.windows.first { $0 is BoringNotchSkyLightWindow }
        if found == nil { dlog("[PanelHeight] NSApp 里也找不到刘海窗口（共 %d 个窗口）", NSApp.windows.count) }
        return found
    }

    private static func resizeWindow(toContentHeight content: CGFloat, window candidate: NSWindow?) {
        guard let w = notchWindow(candidate), let screenFrame = (w.screen ?? NSScreen.main)?.frame else {
            dlog("[PanelHeight] 拿不到窗口/屏幕，跳过 reshape")
            return
        }
        let target = content + shadowPadding
        guard abs(w.frame.height - target) > 0.5 else { return }

        var f = w.frame
        let shrinking = target < f.height
        f.size.height = target
        f.origin.y = screenFrame.maxY - target
        f.origin.x = screenFrame.midX - f.size.width / 2

        dlog("[PanelHeight] 窗口高度 %.0f -> %.0f（内容 %.0f，宿主视图 %.0f）", w.frame.height, target, content, w.contentView?.frame.height ?? -1)
        if shrinking {
            // 等形状的 spring 收完再收窗口，否则动画中途内容会被裁
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { w.setFrame(f, display: true) }
        } else {
            w.setFrame(f, display: true)
        }
    }
}

struct AIMessage: Codable {
    let role: String
    let content: String
}

struct AIRequest: Encodable {
    let question: String
    let web: Bool
    let history: [AIMessage]
}

struct AISource: Decodable {
    let title: String?
    let url: String?
}

/// 服务端从回答里剥出来的动作：open（开网页）/ remind（一次性提醒）/ widget（注册打卡小组件）
/// 字段全部可选，避免服务端新增动作类型时整条响应解码失败
struct AIAction: Decodable {
    let type: String
    let url: String?
    let inMinutes: Int?
    let text: String?
    let title: String?
    let glyph: String?
    let unit: String?
    let goal: Int?
    let remindEveryMinutes: Int?
    let remindText: String?
    let resetDaily: Bool?
    let quietStartHour: Int?
    let quietEndHour: Int?
}

/// 本机书签/历史命中（只用于面板展示，不会发给模型）
struct LocalHit: Decodable {
    let title: String?
    let url: String?
    let source: String?
}

struct AIResponse: Decodable {
    let answer: String?
    let error: String?
    let searchProvider: String?
    let sources: [AISource]?
    let actions: [AIAction]?
    let localHits: [LocalHit]?
}

/// 回答下方可以点的链接
struct AILink: Codable, Identifiable, Hashable {
    var id: String { url }
    let title: String
    let url: String
    /// 「Chrome 书签」这类来源备注（本机匹配才有）
    var note: String? = nil
}

struct AITurn: Identifiable {
    let id = UUID()
    let question: String
    let answer: String
    let provider: String
    var links: [AILink] = []
    /// 本机书签/历史的命中（本地匹配，未经过模型）
    var localHits: [AILink] = []
}

@MainActor
struct AIPanelView: View {
    @State private var question: String = ""
    @State private var errorText: String = ""
    @State private var isLoading: Bool = false
    @FocusState private var inputFocused: Bool
    @ObservedObject private var store = AIChatStore.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @EnvironmentObject private var vm: BoringViewModel
    @State private var pendingQuestion: String = ""
    @State private var failedQuestion: String = ""
    /// 「已在浏览器打开 N 个链接」这类动作回执
    @State private var openedNote: String = ""
    @ObservedObject private var voice = VoiceInput.shared
    @State private var useWeb: Bool = true
    /// 语音写入输入框时，别把它当成“用户打字”从而停掉监听
    @State private var voiceWriting = false
    @State private var hostWindow: NSWindow?
    /// ScrollView 内内容的自然高度（与视口无关，所以不会形成反馈环）
    @State private var contentHeight: CGFloat = 0
    /// 已经申请过的面板高度，避免重复 setFrame
    @State private var appliedHeight: CGFloat = 0
    /// 窗口对象还没到手时最多重试几次（AI 页 onAppear 早于视图挂到窗口上）
    @State private var windowRetries: Int = 0
    /// 上一次主动申请高度的时间，用来忽略自家动画期间的高度回调
    @State private var lastApplyAt: Date = .distantPast

    /// 本地服务目录（内含 server.js），自启时用
    @AppStorage("aiServiceDir") private var aiServiceDir: String =
        "/Users/zzzyy/Developer/MINIMAX/.work/notch-ai"

    private let endpoint = URL(string: "http://127.0.0.1:47821/api/ask")!

    /// 服务端把「跳过检索」标成 skipped、失败标成 none，这些都不该显示成来源
    static func providerLabel(_ p: String) -> String? {
        switch p {
        case "tavily": return "Tavily"
        case "local": return "本机书签/历史"
        case "bing": return "必应"
        case "": return nil
        case "none", "skipped": return nil
        default: return p
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let ve = voice.lastError {
                            Text(ve)
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                        }

                        if !openedNote.isEmpty {
                            Text(openedNote)
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                        }

                        if store.turns.isEmpty && pendingQuestion.isEmpty && errorText.isEmpty {
                            Text("输入问题后回车（⌘↵ 也可）。服务未启动时：cd .work/notch-ai && ./start.sh")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }

                        ForEach(store.turns) { turn in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("问：" + turn.question)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                MarkdownText(text: turn.answer)
                                    .font(.system(size: 11))
                                if !turn.links.isEmpty { linkRows(turn.links) }
                                if !turn.localHits.isEmpty {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("本机匹配（只在本地检索，未发送给模型）")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.tertiary)
                                        linkRows(turn.localHits)
                                    }
                                    .padding(.top, 3)
                                }
                                // 只有真拿到检索结果才标来源：none/skipped 都不是「来源」
                                if let label = Self.providerLabel(turn.provider) {
                                    Text("来源：" + label)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .id(turn.id)
                            Divider()
                        }

                        if !pendingQuestion.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("问：" + pendingQuestion)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                if isLoading {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.small)
                                        Text("思考中…").font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .id("pending")
                        }

                        if !errorText.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                if !failedQuestion.isEmpty {
                                    Text("问：" + failedQuestion)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(errorText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.red)
                            }
                            .id("aiError")
                        }

                        Color.clear.frame(height: 1).id("aiBottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        // ScrollView 的内容按理想高度布局，这里量到的就是「全文需要多高」
                        GeometryReader { g in
                            Color.clear
                                .onAppear { reportContentHeight(g.size.height) }
                                .onChange(of: g.size.height) { _, h in reportContentHeight(h) }
                        }
                    )
                }
                .onChange(of: store.turns.last?.id) { _, _ in
                    withAnimation { proxy.scrollTo("aiBottom", anchor: .bottom) }
                }
                .onAppear {
                    // 打开面板时定位到最新一条
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        proxy.scrollTo("aiBottom", anchor: .bottom)
                    }
                }
                .onChange(of: isLoading) { _, loading in
                    if loading { withAnimation { proxy.scrollTo("aiBottom", anchor: .bottom) } }
                }
            }
            Divider()
            HStack(spacing: 6) {
                Button {
                    voice.toggle()
                } label: {
                    Image(systemName: voice.isListening ? "mic.fill" : "mic")
                        .foregroundStyle(voice.isListening ? Color.red : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(voice.isListening ? "正在听…点一下停止" : "语音输入（Apple 端上识别）")

                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                TextField("问点什么…", text: $question)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .disabled(isLoading)
                    .onSubmit { Task { await send() } }
                Button(action: { useWeb.toggle() }) {
                    Image(systemName: useWeb ? "globe.badge.chevron.backward" : "globe")
                        .foregroundStyle(useWeb ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(useWeb ? "允许联网：由模型判断这条问题要不要真搜" : "不联网：只用模型自身知识")

                Button(action: {
                    AISettingsWindowController.shared.show()
                }) {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("AI 设置")

                Button(action: {
                    SharingStateManager.shared.aiPanelPinned = false
                    vm.close()
                }) {
                    Image(systemName: "xmark")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("关闭")

                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Button("问") { Task { await send() } }
                        .buttonStyle(.borderless)
                        .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WindowProbe { hostWindow = $0 })
        .onAppear {
            // 刚进 AI 页不算“正在使用”，仍然允许鼠标移开后自动收起
            updatePin()
            voice.onText = { text in
                voiceWriting = true
                question = text
                voiceWriting = false
            }
            applyPanelHeight()          // 历史里的长回答，进来就按内容高度撑开
            if let queued = AIQuickSubmit.shared.take() {
                question = queued
                Task { await send() }
            }
            focusInput()
            // 启动统一交给 ContentView 的 notchState 钩子；这里只把已识别到的文字补进来
            if !voice.latestText.isEmpty { question = voice.latestText }
        }
        .onDisappear {
            voice.stop()
            SharingStateManager.shared.aiPanelPinned = false
            // 只在面板已经关闭时收回窗口：切页时缩高会把鼠标裁出面板 → 自动收起
            if vm.notchState == .closed {
                resetPanelHeight()
                hostWindow?.resignKey()      // 键盘焦点还回上一个 app
            }
        }
        .onChange(of: vm.notchState) { _, state in
            if state == .closed { resetPanelHeight() }
        }
        .onChange(of: vm.notchSize.height) { _, h in
            // 别处再次调用 open() 会把高度重置回基准（日志实测：620 → 226，且没有经过我们）。
            // 这里补回来，否则第二次进 AI 页就永远长不高。
            guard vm.notchState == .open, contentHeight > 0 else { return }
            guard Date().timeIntervalSince(lastApplyAt) > 0.6 else { return }
            guard h < targetHeight - 8 else { return }
            dlog("[AIPanel] 高度被外部重置为 %.0f，重新申请 %.0f", h, targetHeight)
            applyPanelHeight(force: true)
        }
        .onChange(of: hostWindow) { _, w in
            guard w != nil else { return }
            appliedHeight = 0      // 窗口刚到手，允许用同一目标高度再申请一次（否则会被去重挡掉）
            windowRetries = 0
            applyPanelHeight()
        }
        .onChange(of: question) { _, new in
            updatePin()
            // 用户自己打字 → 停止语音，避免一边说一边被覆盖
            if voice.isListening, !voiceWriting, !new.isEmpty { voice.stop() }
        }
        .onChange(of: isLoading) { _, _ in updatePin() }
        .onChange(of: errorText) { _, _ in updatePin() }
    }

    // MARK: - 自适应高度
    // 高度是三层联动的：vm.notchSize（裁剪/形状） + 窗口 frame（内容上限） + ContentView 的 maxHeight。
    // 只改视图层会脱节（内容被裁、圆角丢失），所以这里三层一起改：先量内容高度，
    // 再给 viewModel 设新高度，最后按「上沿贴屏幕顶」重设窗口 frame。

    /// 顶部输入行 + 分隔线 + 间距 + 底部内边距的固定高度（估多了只是多几像素空白，估少了会裁）
    private let chromeHeight: CGFloat = 74

    /// 把小组件标题转成稳定 id（中文保留，空格与符号折叠成 -）
    private static func slug(_ title: String) -> String {
        let mapped = title.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "-"
        }
        let s = String(mapped).split(separator: "-").joined(separator: "-")
        return s.isEmpty ? "w" : s
    }

    /// 送进历史的助手消息：正文 + 本轮可打开的链接。
    /// 不带链接的话，用户接着说「打开这些项目」时模型手里没有 URL，只能重新搜（结果可能不同）。
    private static func historyText(_ turn: AITurn) -> String {
        guard !turn.links.isEmpty else { return turn.answer }
        let list = turn.links.prefix(6).map { "- \($0.title): \($0.url)" }.joined(separator: "\n")
        return turn.answer + "\n\n（本轮可打开的链接：\n" + list + "）"
    }

    /// 把服务端 sources 转成可点链接（去重、截断标题）
    private static func links(from sources: [AISource]?) -> [AILink] {
        var seen = Set<String>()
        var out: [AILink] = []
        for s in sources ?? [] {
            guard let url = s.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty, seen.insert(url).inserted else { continue }
            let title = (s.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(AILink(title: title.isEmpty ? url : title, url: url))
        }
        return Array(out.prefix(6))
    }

    /// 回答下方的链接行：点一下直接用系统默认浏览器打开（不占面板，也不需要用户复制粘贴）
    @ViewBuilder
    private func linkRows(_ links: [AILink]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(links) { link in
                Button {
                    if let u = URL(string: link.url) {
                        dlog("[AILink] 打开 %@", link.url)
                        NSWorkspace.shared.open(u)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.right.square").font(.system(size: 9))
                        Text(link.title)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let note = link.note {
                            Text("· " + note)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(link.url)
            }
        }
        .padding(.top, 2)
    }

    private func reportContentHeight(_ h: CGFloat) {
        guard abs(h - contentHeight) > 0.5 else { return }
        contentHeight = h
        dlog("[AIPanel] 内容自然高度 %.1f", h)
        applyPanelHeight()
    }

    /// 面板想要的高度（内容 + 固定 chrome，夹在基准与上限之间）
    private var targetHeight: CGFloat {
        min(max(contentHeight + chromeHeight, panelBaselineHeight), maxPanelContentHeight)
    }

    private func applyPanelHeight(force: Bool = false) {
        guard vm.notchState == .open, contentHeight > 0 else { return }
        if hostWindow == nil {
            // 视图刚插入、WindowProbe 还没回调：隔一小会儿再来，别静默放弃
            guard windowRetries < 6 else { return }
            windowRetries += 1
            dlog("[AIPanel] 还没有窗口，第 %d 次重试", windowRetries)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { applyPanelHeight() }
            return
        }
        let target = targetHeight
        if !force, abs(target - appliedHeight) <= 0.5 { return }
        appliedHeight = target
        lastApplyAt = Date()
        dlog("[AIPanel] 内容 %.0f -> 面板 %.0f", contentHeight, target)
        PanelHeightCoordinator.apply(contentHeight: target, vm: vm, window: hostWindow)
    }

    private func resetPanelHeight() {
        appliedHeight = 0
        contentHeight = 0
        PanelHeightCoordinator.reset(vm: vm, window: hostWindow)
    }

    /// 抢键盘焦点：面板是 nonactivating panel，只调一次 makeKey() 会静默失败，
    /// 所以强制激活 app、orderFront、makeKey 三步都做，并在失败时重试。
    private func focusInput(attempt: Int = 0) {
        guard let w = hostWindow else {
            if attempt < 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { focusInput(attempt: attempt + 1) }
            }
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        w.orderFrontRegardless()
        w.makeKey()
        inputFocused = true
        let responder = w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog("[Focus] AI 第 %d 次 isKey=%d responder=%@", attempt, w.isKeyWindow ? 1 : 0, responder)
        if !w.isKeyWindow, attempt < 4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focusInput(attempt: attempt + 1) }
        }
    }

    /// 只有“输入框里有内容”或“正在等回答”时才阻止自动收起。
    private func updatePin() {
        let typing = !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // 错误信息在屏时也要保持展开，否则用户看到“问了但什么都没发生”
        SharingStateManager.shared.aiPanelPinned = typing || isLoading || !errorText.isEmpty
    }

    private func send() async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isLoading else { return }

        voice.stop()
        pendingQuestion = q          // 失败时也保留问题文本，用户能看到自己问了什么
        question = ""
        errorText = ""
        openedNote = ""
        isLoading = true
        updatePin()

        await ensureService()

        do {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 180     // 必须大于服务端 120s 上游超时，否则必然先超时
            // 带上最近 3 轮，支持「那明天呢」这类追问
            let history = store.turns.suffix(3).flatMap { turn in
                [AIMessage(role: "user", content: turn.question),
                 AIMessage(role: "assistant", content: Self.historyText(turn))]
            }
            req.httpBody = try JSONEncoder().encode(
                AIRequest(question: q, web: useWeb, history: history))

            let (data, resp) = try await URLSession.shared.data(for: req)
            let parsed = try? JSONDecoder().decode(AIResponse.self, from: data)

            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                // 服务端把真正原因放在 error 里（如“上游超时”“模型未配置”），别只报状态码
                errorText = parsed?.error
                    ?? "服务返回 HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                failedQuestion = pendingQuestion
                pendingQuestion = ""
                isLoading = false
                updatePin()
                return
            }

            let trimmed = (parsed?.answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if let err = parsed?.error {
                errorText = err
                failedQuestion = pendingQuestion
                pendingQuestion = ""
            } else if parsed == nil {
                // 2xx 但正文解不出来：别把“（空回复）”写进历史
                let raw = String(data: data.prefix(200), encoding: .utf8) ?? ""
                errorText = "服务返回了无法解析的内容" + (raw.isEmpty ? "" : "：" + raw)
                failedQuestion = pendingQuestion
                pendingQuestion = ""
            } else if trimmed.isEmpty {
                errorText = "模型返回了空回复，可重试或换模型"
                failedQuestion = pendingQuestion
                pendingQuestion = ""
            } else {
                // 答案立刻落库：面板收起不会丢这一轮
                let links = Self.links(from: parsed?.sources)
                let hits = (parsed?.localHits ?? []).compactMap { h -> AILink? in
                    guard let u = h.url?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return nil }
                    let t = (h.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return AILink(title: t.isEmpty ? u : t, url: u, note: h.source)
                }
                if !hits.isEmpty { dlog("[AIPanel] 本机命中 %d 条（未发给模型）", hits.count) }
                store.append(question: q, answer: trimmed,
                             provider: parsed?.searchProvider ?? "", links: links, localHits: hits)

                // 模型判定的动作（服务端已做白名单与限量）
                var notes: [String] = []
                var opened = 0
                for a in parsed?.actions ?? [] {
                    switch a.type {
                    case "open":
                        if let s = a.url, let u = URL(string: s) {
                            dlog("[AIAction] open %@", s)
                            NSWorkspace.shared.open(u)
                            opened += 1
                        }
                    case "remind":
                        if let t = a.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !t.isEmpty, let m = a.inMinutes {
                            WidgetStore.shared.schedule(text: t, inMinutes: Double(m))
                            notes.append("\(m) 分钟后提醒你「\(t)」")
                        }
                    case "widget":
                        if let title = a.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                            let spec = CheckinWidget(
                                id: Self.slug(title),
                                title: title,
                                glyph: a.glyph ?? "✅",
                                unit: a.unit ?? "次",
                                goal: max(1, min(99, a.goal ?? 1)),
                                remindEveryMinutes: a.remindEveryMinutes,
                                remindText: a.remindText ?? title,
                                resetDaily: a.resetDaily ?? true,
                                quietStartHour: a.quietStartHour,
                                quietEndHour: a.quietEndHour)
                            WidgetStore.shared.upsert(spec)
                            notes.append("首页加了「\(title)」打卡")
                        }
                    default:
                        dlog("[AIAction] 未知动作 %@", a.type)
                    }
                }
                if opened > 0 { notes.insert("已在浏览器打开 \(opened) 个链接", at: 0) }
                openedNote = notes.joined(separator: "；")
                pendingQuestion = ""
                failedQuestion = ""
            }
        } catch let urlError as URLError where urlError.code == .timedOut {
            errorText = "本地服务超时（180s），可能是上游慢或网络卡住"
            failedQuestion = pendingQuestion
            pendingQuestion = ""
        } catch is URLError {
            errorText = "连不上本地服务。这个 app 是沙盒的，无法自己拉起服务，请先在终端运行 notch-ai"
            failedQuestion = pendingQuestion
            pendingQuestion = ""
        } catch {
            errorText = error.localizedDescription
            failedQuestion = pendingQuestion
            pendingQuestion = ""
        }

        isLoading = false
        updatePin()
    }

    // MARK: - 本地服务自启
    /// 探活本地服务。沙盒里无法 fork 进程，所以只在非沙盒时尝试拉起。
    private func ensureService() async {
        if await healthOK() { return }
        if isSandboxed { return }        // 沙盒内 Process 必被拒，别白等
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [
            "-lc",
            "cd '\(aiServiceDir)' && (node server.js >>/tmp/notch-ai.log 2>&1 &)"
        ]
        do {
            try proc.run()
        } catch {
            return
        }
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if await healthOK() { return }
        }
    }

    private var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    private func healthOK() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:47821/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}


// MARK: - AI 设置（独立窗口，不受刘海悬停影响）
final class AISettingsWindowController: NSWindowController {
    static let shared = AISettingsWindowController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = "AI 设置"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: AISettingsView())
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct AISettingsView: View {
    @State private var base = ""
    @State private var model = ""
    @State private var key = ""
    @State private var tavily = ""
    @State private var style = "openai"
    @State private var status = "读取中…"
    @State private var hasKey = false
    @State private var hasTavily = false
    @State private var effort = ""
    @State private var location = ""
    @State private var extraBody = "{}"

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("配置保存在本地服务的 .env，不写进 app。密钥留空表示保持不变。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow {
                            Text("接口").font(.system(size: 12)).foregroundStyle(.secondary)
                            Picker("", selection: $style) {
                                Text("OpenAI 兼容").tag("openai")
                                Text("Anthropic").tag("anthropic")
                            }
                            .labelsHidden()
                            .frame(width: 160)
                        }
                        GridRow {
                            Text("Base URL").font(.system(size: 12)).foregroundStyle(.secondary)
                            TextField("https://…", text: $base).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("模型").font(.system(size: 12)).foregroundStyle(.secondary)
                            TextField("模型名", text: $model).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("所在地").font(.system(size: 12)).foregroundStyle(.secondary)
                            TextField("例如 杭州（留空按系统时区推断）", text: $location)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("API Key").font(.system(size: 12)).foregroundStyle(.secondary)
                            SecureField(hasKey ? "已配置，留空不改" : "未配置", text: $key)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Tavily Key").font(.system(size: 12)).foregroundStyle(.secondary)
                            SecureField(hasTavily ? "已配置，留空不改" : "留空则用必应兜底", text: $tavily)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("思考强度").font(.system(size: 12)).foregroundStyle(.secondary)
                            Picker("", selection: $effort) {
                                Text("跟随模型默认").tag("")
                                Text("关闭").tag("none")
                                Text("低").tag("low")
                                Text("中").tag("medium")
                                Text("高").tag("high")
                            }
                            .labelsHidden()
                            .frame(width: 160)
                        }
                        GridRow {
                            Text("额外参数").font(.system(size: 12)).foregroundStyle(.secondary)
                            TextField("例如 {\"top_p\":0.9}", text: $extraBody)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }
                .padding(18)
            }

            Divider()

            // 固定在底部，不随内容滚动
            HStack(spacing: 12) {
                Button("清空历史") { AIChatStore.shared.clear() }
                    .help("删除本机保存的 AI 对话记录")
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("保存") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 460, idealWidth: 480, minHeight: 380)
        .task { await load() }
    }

    private func load() async {
        guard let url = URL(string: "http://127.0.0.1:47821/api/config") else { return }
        struct Cfg: Decodable {
            let style: String; let baseUrl: String; let model: String
            let hasKey: Bool; let hasTavily: Bool
            let reasoningEffort: String?; let extraBody: String?; let location: String?
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let c = try JSONDecoder().decode(Cfg.self, from: data)
            style = c.style; base = c.baseUrl; model = c.model
            hasKey = c.hasKey; hasTavily = c.hasTavily
            effort = c.reasoningEffort ?? ""
            location = c.location ?? ""
            extraBody = c.extraBody ?? "{}"
            status = c.hasKey ? "已连接服务" : "已连接，但还没配模型"
        } catch {
            status = "读不到服务（先启动 notch-ai）"
        }
    }

    private func save() async {
        guard let url = URL(string: "http://127.0.0.1:47821/api/config") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Payload: Encodable { let style, baseUrl, model, apiKey, tavilyKey, reasoningEffort, extraBody, location: String }
        req.httpBody = try? JSONEncoder().encode(Payload(
            style: style, baseUrl: base, model: model,
            apiKey: key, tavilyKey: tavily,
            reasoningEffort: effort, extraBody: extraBody, location: location))
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { status = "保存失败"; return }
            struct Saved: Decodable { let saved: Bool; let hasKey: Bool; let hasTavily: Bool; let search: String }
            let r = try JSONDecoder().decode(Saved.self, from: data)
            hasKey = r.hasKey; hasTavily = r.hasTavily
            key = ""; tavily = ""
            status = r.saved ? "已保存 · 搜索：\(r.search)" : "已生效但写文件失败"
        } catch {
            status = "保存出错：\(error.localizedDescription)"
        }
    }
}


// MARK: - 轻量 Markdown 渲染（标题/列表/代码块/行内样式）
struct MarkdownText: View {
    let text: String

    private enum Block: Identifiable {
        case heading(Int, String)
        case bullet(String)
        case numbered(String)
        case code(String)
        case paragraph(String)

        var id: String {
            switch self {
            case .heading(let l, let t): return "h\(l)\(t)"
            case .bullet(let t): return "b\(t)"
            case .numbered(let t): return "n\(t)"
            case .code(let t): return "c\(t)"
            case .paragraph(let t): return "p\(t)"
            }
        }
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var codeBuffer: [String] = []
        var inCode = false

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)

            if line.hasPrefix("```") {
                if inCode {
                    out.append(.code(codeBuffer.joined(separator: "\n")))
                    codeBuffer.removeAll(); inCode = false
                } else { inCode = true }
                continue
            }
            if inCode { codeBuffer.append(raw); continue }
            if line.isEmpty { continue }

            if line.hasPrefix("#") {
                let level = line.prefix(while: { $0 == "#" }).count
                let title = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                out.append(.heading(min(level, 3), title))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                out.append(.bullet(String(line.dropFirst(2))))
            } else if let m = line.range(of: "^\\d+\\.\\s+", options: .regularExpression) {
                out.append(.numbered(String(line[m.upperBound...])))
            } else {
                out.append(.paragraph(line))
            }
        }
        if inCode && !codeBuffer.isEmpty { out.append(.code(codeBuffer.joined(separator: "\n"))) }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let content):
                    inline(content)
                        .font(.system(size: level == 1 ? 13 : 12, weight: .semibold))
                        .padding(.top, 2)
                case .bullet(let content):
                    HStack(alignment: .top, spacing: 4) {
                        Text("•").font(.system(size: 11))
                        inline(content)
                    }
                case .numbered(let content):
                    HStack(alignment: .top, spacing: 4) {
                        Text("-").font(.system(size: 11)).foregroundStyle(.secondary)
                        inline(content)
                    }
                case .code(let content):
                    Text(content)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(6)
                        .background(Color.black.opacity(0.35))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                case .paragraph(let content):
                    inline(content)
                }
            }
        }
    }

    private func inline(_ s: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(s)
    }
}


// MARK: - 会话历史（跨窗口开关保留）
private struct StoredTurn: Codable {
    let q: String
    let a: String
    let p: String
    /// 旧数据没有这些字段 → 解码成 nil，保证历史不丢
    let l: [AILink]?
    let lh: [AILink]?
}

@MainActor
final class AIChatStore: ObservableObject {
    static let shared = AIChatStore()
    @Published var turns: [AITurn] = []

    private let key = "aiChatTurns"
    private let limit = 20

    private init() { load() }

    func append(question: String, answer: String, provider: String,
                links: [AILink] = [], localHits: [AILink] = []) {
        turns.append(AITurn(question: question, answer: answer, provider: provider,
                            links: links, localHits: localHits))
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
        save()
    }

    func clear() { turns.removeAll(); save() }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let arr = try? JSONDecoder().decode([StoredTurn].self, from: data) else { return }
        turns = arr.map { AITurn(question: $0.q, answer: $0.a, provider: $0.p,
                                 links: $0.l ?? [], localHits: $0.lh ?? []) }
    }

    private func save() {
        let arr = turns.map { StoredTurn(q: $0.question, a: $0.answer, p: $0.provider,
                                         l: $0.links, lh: $0.localHits) }
        if let data = try? JSONEncoder().encode(arr) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - B 方案辅助

/// 只为拿到 NSWindow 以便 makeKey（不做任何尺寸调整）
struct WindowProbe: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    final class Probe: NSView {
        var handler: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            handler?(window)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.handler = onWindow
        return view
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.handler = onWindow
    }
}
