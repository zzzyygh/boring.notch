//
//  AIPanelView.swift
//  boringNotch
//
//  AI 面板：调用本机 notch-ai 服务（.work/notch-ai/server.js）。
//  服务负责持有模型凭据，这里只访问 127.0.0.1。
//

import AppKit
import SwiftUI

// MARK: - AI 面板
// 调用本机 notch-ai 服务（.work/notch-ai/server.js）。
// 放在 ContentView.swift 内是为了不手改 .xcodeproj 的 target 文件列表。
struct AIRequest: Encodable {
    let question: String
    let web: Bool
}

struct AIResponse: Decodable {
    let answer: String?
    let error: String?
    let searchProvider: String?
}

struct AITurn: Identifiable {
    let id = UUID()
    let question: String
    let answer: String
    let provider: String
}

@MainActor
struct AIPanelView: View {
    @State private var question: String = ""
    @State private var answer: String = ""
    @State private var errorText: String = ""
    @State private var isLoading: Bool = false
    @FocusState private var inputFocused: Bool
    @ObservedObject private var store = AIChatStore.shared
    @EnvironmentObject private var vm: BoringViewModel
    @State private var hostWindow: NSWindow?
    @State private var lastQuestion: String = ""
    @State private var lastProvider: String = ""
    @State private var useWeb: Bool = true

    /// 本地服务目录（内含 server.js），自启时用
    @AppStorage("aiServiceDir") private var aiServiceDir: String =
        "/Users/zzzyy/Developer/MINIMAX/.work/notch-ai"

    private let endpoint = URL(string: "http://127.0.0.1:47821/api/ask")!

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                TextField("问点什么…", text: $question)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .onSubmit { Task { await send() } }
                Button(action: { useWeb.toggle() }) {
                    Image(systemName: useWeb ? "globe.badge.chevron.backward" : "globe")
                        .foregroundStyle(useWeb ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(useWeb ? "联网已开启" : "联网已关闭")

                Button(action: {
                    AISettingsWindowController.shared.show()
                }) {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("AI 设置")

                Button(action: {
                    SharingStateManager.shared.preventNotchClose = false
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
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if store.turns.isEmpty && answer.isEmpty && errorText.isEmpty {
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
                            if !turn.provider.isEmpty && turn.provider != "none" {
                                Text("来源：" + turn.provider)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Divider()
                    }

                    if !answer.isEmpty {
                        Text("问：" + (lastQuestion.isEmpty ? "…" : lastQuestion))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        MarkdownText(text: answer)
                            .font(.system(size: 11))
                    }

                    if !errorText.isEmpty {
                        Text(errorText)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { g in
                        Color.clear.preference(key: AIContentHeightKey.self, value: g.size.height)
                    }
                )
            }
            .onPreferenceChange(AIContentHeightKey.self) { h in
                adaptHeight(contentHeight: h)
            }
        }
        .background(WindowAccessor { hostWindow = $0 })
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // 刚进 AI 页不算“正在使用”，仍然允许鼠标移开后自动收起
            updatePin()
            // 切到 AI 页就直接可以输入：先让本 app 拿到键盘，再把焦点放进输入框
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                inputFocused = true
            }
        }
        .onDisappear {
            SharingStateManager.shared.preventNotchClose = false
            restoreHeight()
        }
        .onChange(of: question) { _, _ in updatePin() }
        .onChange(of: isLoading) { _, _ in updatePin() }
    }

    /// 按内容高度调整面板（B 方案）：顶边锚定，向上长高，最高 400pt。
    private func adaptHeight(contentHeight: CGFloat) {
        guard vm.notchState == .open else { return }
        // 拿不到宿主窗口时保持 190：宁可滚动，也不要内容被窗口裁掉
        guard hostWindow != nil else {
            NSLog("[notchai] adapt skipped (no window) content=%.0f", contentHeight)
            return
        }
        let chrome: CGFloat = 96                      // 输入行 + 分割线 + 内边距
        let target = min(400, max(openNotchSize.height, contentHeight + chrome))
        guard abs(target - vm.notchSize.height) > 6 else { return }

        NSLog("[notchai] adapt content=%.0f target=%.0f from=%.0f", contentHeight, target, vm.notchSize.height)
        // 先放大窗口，再放大内容，避免中间态被裁
        resizeWindow(to: target)
        vm.notchSize.height = target
    }

    private func resizeWindow(to contentHeight: CGFloat) {
        guard let window = hostWindow else { return }
        let screenMaxY = window.screen?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        var frame = window.frame
        frame.size.height = contentHeight + shadowPadding
        frame.origin.y = screenMaxY - frame.height
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            window.animator().setFrame(frame, display: true)
        }
    }

    private func restoreHeight() {
        vm.notchSize.height = openNotchSize.height
        guard hostWindow != nil else { return }
        resizeWindow(to: openNotchSize.height)
    }

    /// 只有“输入框里有内容”或“正在等回答”时才阻止自动收起。
    private func updatePin() {
        let typing = !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        SharingStateManager.shared.preventNotchClose = typing || isLoading || !answer.isEmpty
    }

    private func send() async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        // 上一轮的答案归档进历史（持久化）
        if !answer.isEmpty {
            store.append(question: lastQuestion, answer: answer, provider: lastProvider)
            answer = ""
        }
        lastQuestion = q
        lastProvider = ""
        question = ""
        isLoading = true
        errorText = ""
        defer { isLoading = false }

        await ensureService()

        do {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 120
            req.httpBody = try JSONEncoder().encode(AIRequest(question: q, web: useWeb))

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                errorText = "服务返回 HTTP \(code)"
                return
            }
            let parsed = try JSONDecoder().decode(AIResponse.self, from: data)
            if let err = parsed.error {
                errorText = err
            } else {
                answer = parsed.answer ?? "（空回复）"
                lastProvider = parsed.searchProvider ?? ""
            }
        } catch is URLError {
            errorText = "连不上本地服务，先启动：cd .work/notch-ai && ./start.sh"
        } catch {
            errorText = error.localizedDescription
        }
    }

    // MARK: - 本地服务自启
    /// 探活 http://127.0.0.1:47821/health；没起来就用 Process 拉起 server.js。
    private func ensureService() async {
        if await healthOK() { return }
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
        // 给 node 一点启动时间，最多等 3 秒
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await healthOK() { return }
        }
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
                    TextField("例如 杭州 / 上海浦东（留空按系统时区推断）", text: $location)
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

            Spacer(minLength: 0)

            HStack {
                Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("保存") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 460, minHeight: 340)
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
private struct StoredTurn: Codable { let q: String; let a: String; let p: String }

final class AIChatStore: ObservableObject {
    static let shared = AIChatStore()
    @Published var turns: [AITurn] = []

    private let key = "aiChatTurns"
    private let limit = 20

    private init() { load() }

    func append(question: String, answer: String, provider: String) {
        turns.append(AITurn(question: question, answer: answer, provider: provider))
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
        save()
    }

    func clear() { turns.removeAll(); save() }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let arr = try? JSONDecoder().decode([StoredTurn].self, from: data) else { return }
        turns = arr.map { AITurn(question: $0.q, answer: $0.a, provider: $0.p) }
    }

    private func save() {
        let arr = turns.map { StoredTurn(q: $0.question, a: $0.answer, p: $0.provider) }
        if let data = try? JSONEncoder().encode(arr) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - B 方案辅助
struct AIContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct WindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    final class Probe: NSView {
        var handler: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            handler?(window)          // 挂上/摘下窗口时都会回调，比 makeNSView 可靠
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
