import SwiftUI

struct ContentView: View {

    @StateObject private var engine = InjectorEngine()
    @ObservedObject private var logger = Log.shared

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                header
                controls
                Divider()
                logView
            }
            .navigationTitle("ETS 注入器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        log("点按：打开试卷页")
                        engine.showPapers = true
                    } label: {
                        Label("试卷", systemImage: "list.bullet.rectangle")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        if engine.busy {
                            Button("解除卡死") { engine.forceIdle() }
                                .font(.caption2)
                        }
                        Button("清空") { logger.clear() }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $engine.showPapers) {
            PapersView(engine: engine)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("容器").font(.caption).foregroundColor(.secondary)
                Text(engine.containerPath)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 16) {
                Label("\(engine.answerCount) 条答案计划", systemImage: "key")
                Label("\(engine.spokenCount) 道口语题", systemImage: "waveform")
                Label(engine.packageHint, systemImage: "doc.on.doc")
            }
            .font(.caption2)
            .foregroundColor(.secondary)

            Toggle("演练模式（dry-run，不落盘）", isOn: $engine.dryRun)
                .font(.caption)

            HStack(spacing: 6) {
                TextField("手动容器路径（/private/var/…/Application/<UUID>）", text: $engine.manualPath)
                    .font(.system(size: 10, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Button("应用") { engine.applyManualPath() }
                    .font(.caption2)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                action("1 定位容器", systemImage: "scope") { engine.locate() }
                action("2 扫描试卷", systemImage: "doc.text.magnifyingglass") { engine.scan() }
            }
            HStack(spacing: 8) {
                action("3 注入答案", systemImage: "pencil.and.outline") { engine.patchAnswers() }
                action("4 库改分", systemImage: "sum") { engine.patchDatabase() }
            }
            HStack(spacing: 8) {
                action("释放扩展", systemImage: "xmark.shield") { engine.resetSandboxEscapes() }
                VStack(alignment: .leading) {
                    Text("inode 上限").font(.caption2).foregroundColor(.secondary)
                    Slider(value: $engine.maxInode, in: 200_000...12_000_000, step: 200_000)
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .disabled(engine.busy)
    }

    private func action(_ title: String, systemImage: String, _ body: @escaping () -> Void) -> some View {
        Button(action: body) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(logger.lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .id(index)
                    }
                }
                .padding(8)
            }
            .onChange(of: logger.lines.count) { _ in
                if let last = logger.lines.indices.last {
                    withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
        .background(Color(.secondarySystemBackground))
    }
}
