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

    private let endpoint = URL(string: "http://127.0.0.1:47821/api/ask")!

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                TextField("问点什么…", text: $question)
                    .textFieldStyle(.plain)
                    .onSubmit { Task { await send() } }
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
    }

    private func send() async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isLoading = true
        errorText = ""
        answer = ""
        defer { isLoading = false }

        do {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 120
            req.httpBody = try JSONEncoder().encode(AIRequest(question: q, web: false))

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
}
