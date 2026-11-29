//
//  AIPanelView.swift
//  boringNotch
//
//  AI 面板：调用本机 notch-ai 服务（.work/notch-ai/server.js）。
//  服务负责持有模型凭据，这里只访问 127.0.0.1。
//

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
}

@MainActor
struct AIPanelView: View {
    @State private var question: String = ""
    @State private var answer: String = ""
    @State private var errorText: String = ""
    @State private var isLoading: Bool = false
    @FocusState private var inputFocused: Bool
    @State private var useWeb: Bool = false

    // 设置面板
    @State private var showSettings = false
    @State private var cfgBase = ""
    @State private var cfgModel = ""
    @State private var cfgKey = ""
    @State private var cfgTavily = ""
    @State private var cfgStyle = "openai"
    @State private var cfgStatus = ""
    @State private var cfgHasKey = false
    @State private var cfgHasTavily = false

    /// 本地服务目录（内含 server.js）。可在 defaults 里改。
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
                    cfgStatus = ""
                    showSettings = true
                    Task { await loadConfig() }
                }) {
                    Image(systemName: "gearshape")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("AI 设置")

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
                Group {
                    if !errorText.isEmpty {
                        Text(errorText)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    } else if answer.isEmpty {
                        Text("输入问题后回车。需要先启动本地服务：cd .work/notch-ai && ./start.sh")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(answer)
                            .font(.system(size: 11))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // 切到 AI 页就直接可以输入：先让本 app 拿到键盘，再把焦点放进输入框
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                inputFocused = true
            }
        }
        .sheet(isPresented: $showSettings) { settingsSheet }
    }

    private func send() async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isLoading = true
        errorText = ""
        answer = ""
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

    // MARK: - 设置
    private var settingsSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AI 设置").font(.headline)
            Text("配置保存在本地服务的 .env 里，不写进 app。密钥留空表示保持不变。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("接口").font(.system(size: 11)).foregroundStyle(.secondary)
                    Picker("", selection: $cfgStyle) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic").tag("anthropic")
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                GridRow {
                    Text("Base URL").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("https://…", text: $cfgBase).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("模型").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("模型名", text: $cfgModel).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("API Key").font(.system(size: 11)).foregroundStyle(.secondary)
                    SecureField(cfgHasKey ? "已配置，留空不改" : "未配置", text: $cfgKey)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Tavily Key").font(.system(size: 11)).foregroundStyle(.secondary)
                    SecureField(cfgHasTavily ? "已配置，留空不改" : "留空则用必应兜底", text: $cfgTavily)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Text(cfgStatus).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { showSettings = false }
                Button("保存") { Task { await saveConfig() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private func loadConfig() async {
        guard let url = URL(string: "http://127.0.0.1:47821/api/config") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            struct Cfg: Decodable { let style: String; let baseUrl: String; let model: String; let hasKey: Bool; let hasTavily: Bool }
            let c = try JSONDecoder().decode(Cfg.self, from: data)
            cfgStyle = c.style
            cfgBase = c.baseUrl
            cfgModel = c.model
            cfgHasKey = c.hasKey
            cfgHasTavily = c.hasTavily
            cfgKey = ""
            cfgTavily = ""
            cfgStatus = c.hasKey ? "已配置模型" : "还没有配置模型"
        } catch {
            cfgStatus = "读不到服务：先启动 notch-ai"
        }
    }

    private func saveConfig() async {
        guard let url = URL(string: "http://127.0.0.1:47821/api/config") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Payload: Encodable { let style, baseUrl, model, apiKey, tavilyKey: String }
        req.httpBody = try? JSONEncoder().encode(Payload(
            style: cfgStyle, baseUrl: cfgBase, model: cfgModel,
            apiKey: cfgKey, tavilyKey: cfgTavily))
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                cfgStatus = "保存失败"
                return
            }
            struct Saved: Decodable { let saved: Bool; let hasKey: Bool; let hasTavily: Bool; let search: String }
            let s = try JSONDecoder().decode(Saved.self, from: data)
            cfgHasKey = s.hasKey
            cfgHasTavily = s.hasTavily
            cfgKey = ""; cfgTavily = ""
            cfgStatus = s.saved ? "已保存 · 搜索：\(s.search)" : "已生效但写文件失败"
        } catch {
            cfgStatus = "保存出错：\(error.localizedDescription)"
        }
    }
}
