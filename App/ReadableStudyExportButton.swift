import SwiftUI
import UniformTypeIdentifiers

struct ReadableStudyExportButton: View {
    @EnvironmentObject private var store: StudyStore
    @State private var preparation: Task<Void, Never>?
    @State private var document: ReadableJSONDocument?
    @State private var exporting = false

    var body: some View {
        Button(action: prepare) {
            HStack {
                Text(store.t("Export readable study JSON", "导出可读的学习 JSON"))
                Spacer()
                Color.clear.frame(width: 20, height: 20)
                    .overlay {
                        if preparation != nil { ProgressView().controlSize(.small) }
                    }
                    .accessibilityHidden(true)
            }
        }
        .disabled(preparation != nil || document != nil || exporting)
        .accessibilityValue(Text(preparation == nil ? "" : store.t("Preparing file", "正在准备文件")))
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.json],
                      defaultFilename: "atelier-readable-study", onCompletion: { result in
            document = nil
            if case .failure(let error) = result {
                if error is CancellationError { reportProfileChange() }
                else {
                    store.error = store.t("The readable study file couldn’t be saved. Try exporting again to a different location.",
                                          "无法保存可读的学习文件。请重新导出并选择其他位置。")
                }
            }
        }, onCancellation: { document = nil })
        .onChange(of: store.generation) { _, _ in
            let interrupted = preparation != nil || document != nil || exporting
            cancelPreparation()
            exporting = false
            document = nil
            if interrupted { reportProfileChange() }
        }
        .onDisappear { cancelPreparation() }
    }

    private func prepare() {
        guard preparation == nil, document == nil, !exporting else { return }
        let generation = store.generation
        let export: ReadableStudyExport
        do {
            export = try store.readableStudyExport(expectedGeneration: generation)
        } catch {
            reportUnreadable()
            return
        }
        preparation = Task {
            let worker = Task.detached(priority: .userInitiated) { try export.prepare() }
            let result = await withTaskCancellationHandler(operation: { await worker.result },
                                                            onCancel: { worker.cancel() })
            guard !Task.isCancelled, store.generation == generation else { return }
            preparation = nil
            switch result {
            case .success(let prepared):
                document = ReadableJSONDocument(prepared)
                exporting = true
            case .failure:
                reportUnreadable()
            }
        }
    }

    private func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
    }

    private func reportUnreadable() {
        store.error = store.t("The readable export couldn’t be prepared safely. Your study data is unchanged.",
                              "无法安全地准备可读导出文件。你的学习数据未更改。")
    }

    private func reportProfileChange() {
        store.error = store.t("The open profile changed or its progress was reset. Start a new export for the current profile.",
                              "打开的学习档案已变更，或学习进度已重置。请为当前档案重新导出。")
    }

    private struct ReadableJSONDocument: FileDocument {
        static var readableContentTypes: [UTType] { [.json] }
        let prepared: ReadableStudyExport.Prepared

        init(_ prepared: ReadableStudyExport.Prepared) { self.prepared = prepared }
        init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }

        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: try prepared.contents())
        }
    }
}
