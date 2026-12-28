import SwiftUI

struct PDFImageGlyphEditSheet: View {
    @EnvironmentObject private var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var pageNumber = "1"
    @State private var targetText = ""
    @State private var replacementText = ""
    @State private var targets: [PDFImageGlyphTarget] = []
    @State private var recognizedLines: [PDFOCRLine] = []
    @State private var selectedTargetID: UUID?
    @State private var selectedSourceIDs: [Int: UUID] = [:]
    @State private var proposal: PDFImageGlyphProposal?
    @State private var editingID: UUID?
    @State private var isWorking = false
    @State private var errorMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("スキャン文字を置換")
                        .font(.title2.weight(.semibold))
                    Text("同じページの元画像にある字形を再利用します。OCRの事前実行は不要です。")
                        .font(.callout)
                        .foregroundStyle(NihoPalette.muted)
                }
                Spacer()
                Button("閉じる") { dismiss() }
                    .disabled(isWorking)
            }

            if !model.activeImageGlyphEdits.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("適用済みの置換")
                        .font(.callout.weight(.semibold))
                    ForEach(model.activeImageGlyphEdits) { edit in
                        Button("\(edit.pageIndex + 1)ページ: \(edit.targetText) → \(edit.replacementText) を再編集") {
                            pageNumber = String(edit.pageIndex + 1)
                            targetText = edit.targetText
                            replacementText = edit.replacementText
                            editingID = edit.id
                            resetAnalysis()
                        }
                        .buttonStyle(.link)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ページ")
                    TextField("1", text: $pageNumber)
                        .frame(width: 70)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("対象の数字・日付")
                    TextField("2026/11/30", text: $targetText)
                        .frame(width: 190)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("置換後")
                    TextField("2027/01/31", text: $replacementText)
                        .frame(width: 190)
                }
                Button("OCR候補を検出") { Task { await analyze() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking || targetText.isEmpty || replacementText.isEmpty)
            }
            .textFieldStyle(.roundedBorder)

            if isWorking {
                ProgressView("元画像から文字位置と字形を確認しています…")
            }
            if !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            if targets.count > 1 {
                Text("同じ文字列が複数あります。画像を確認して対象を選んでください。")
                    .font(.callout.weight(.semibold))
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(targets) { target in
                            targetCard(target)
                        }
                    }
                }
                .frame(height: 92)
            } else if let only = targets.first, proposal == nil, !isWorking {
                targetCard(only)
            }

            if let proposal {
                Divider()
                Text("置換する字形")
                    .font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(proposal.candidates.keys.sorted(), id: \.self) { index in
                            glyphCandidateRow(index: index, sources: proposal.candidates[index] ?? [])
                        }
                    }
                }
                .frame(maxHeight: 230)

                Text("見た目だけを元画像の字形で覆います。元画像内の数字そのものは残り、検索・コピー用OCR層は新しい文字へ更新されます。")
                    .font(.footnote)
                    .foregroundStyle(NihoPalette.muted)

                HStack {
                    Spacer()
                    Button("プレビューへ適用") {
                        model.applyImageGlyphEdit(proposal.edit)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 720, height: 610)
        .onChange(of: pageNumber) { resetAnalysis() }
        .onChange(of: targetText) { resetAnalysis() }
        .onChange(of: replacementText) { resetAnalysis() }
    }

    @ViewBuilder
    private func targetCard(_ target: PDFImageGlyphTarget) -> some View {
        Button {
            selectedTargetID = target.id
            selectedSourceIDs = [:]
            Task { await prepare(targetID: target.id) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if let image = previewImage(bounds: target.bounds) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 150, height: 48)
                        .background(Color.white)
                }
                Text("信頼度 \(Int(target.confidence * 100))%")
                    .font(.caption)
                    .foregroundStyle(NihoPalette.muted)
            }
            .padding(6)
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(selectedTargetID == target.id ? NihoPalette.green : NihoPalette.line, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }

    private func glyphCandidateRow(index: Int, sources: [PDFImageGlyphSource]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(String(Array(replacementText)[index]))
                .font(.title2.monospaced().weight(.semibold))
                .frame(width: 24)
            ForEach(sources) { source in
                Button {
                    selectedSourceIDs[index] = source.id
                    Task { await prepare(targetID: selectedTargetID) }
                } label: {
                    VStack(spacing: 3) {
                        if let image = previewImage(bounds: source.cellBounds) {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .frame(width: 48, height: 40)
                                .background(Color.white)
                        }
                        Text(source.lineText)
                            .font(.caption2)
                            .lineLimit(1)
                            .frame(width: 82)
                    }
                    .padding(4)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(selectedSourceIDs[index] == source.id
                                    || (selectedSourceIDs[index] == nil && sources.first?.id == source.id)
                                    ? NihoPalette.green : NihoPalette.line,
                                    lineWidth: 2)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func previewImage(bounds: CGRect) -> NSImage? {
        guard let sourceURL = model.sourceURL, let page = Int(pageNumber) else { return nil }
        return PDFImageGlyphEditEngine.candidateImage(
            sourceURL: sourceURL, pageIndex: page - 1, bounds: bounds
        )
    }

    @MainActor
    private func analyze() async {
        guard let sourceURL = model.sourceURL, let page = Int(pageNumber) else {
            errorMessage = "ページ番号を入力してください。"
            return
        }
        isWorking = true
        errorMessage = ""
        proposal = nil
        do {
            let target = targetText
            let result = try await Task.detached(priority: .userInitiated) {
                try PDFImageGlyphEditEngine.targets(
                    sourceURL: sourceURL, pageIndex: page - 1, targetText: target
                )
            }.value
            guard target == targetText, page == Int(pageNumber) else {
                isWorking = false
                return
            }
            targets = result.targets
            recognizedLines = result.lines
            guard !targets.isEmpty else { throw PDFImageGlyphEditError.targetNotFound }
            if targets.count == 1 {
                selectedTargetID = targets[0].id
                await prepare(targetID: targets[0].id, managesProgress: false)
            }
        } catch {
            targets = []
            recognizedLines = []
            errorMessage = error.localizedDescription
        }
        isWorking = false
    }

    @MainActor
    private func prepare(targetID: UUID?, managesProgress: Bool = true) async {
        guard let sourceURL = model.sourceURL, let page = Int(pageNumber), let targetID else { return }
        if managesProgress { isWorking = true }
        errorMessage = ""
        do {
            let target = targetText
            let replacement = replacementText
            let lines = recognizedLines
            let sourceIDs = selectedSourceIDs
            let id = editingID ?? UUID()
            let value = try await Task.detached(priority: .userInitiated) {
                try PDFImageGlyphEditEngine.propose(
                    sourceURL: sourceURL,
                    pageIndex: page - 1,
                    targetText: target,
                    replacementText: replacement,
                    targetID: targetID,
                    editID: id,
                    recognizedLines: lines,
                    selectedSourceIDs: sourceIDs
                )
            }.value
            guard target == targetText, replacement == replacementText,
                  page == Int(pageNumber), targetID == selectedTargetID,
                  sourceIDs == selectedSourceIDs else {
                if managesProgress { isWorking = false }
                return
            }
            proposal = value
            selectedSourceIDs = Dictionary(uniqueKeysWithValues: value.candidates.compactMap { index, sources in
                sources.first.map { (index, sourceIDs[index] ?? $0.id) }
            })
        } catch {
            proposal = nil
            errorMessage = error.localizedDescription
        }
        if managesProgress { isWorking = false }
    }

    private func resetAnalysis() {
        targets = []
        recognizedLines = []
        selectedTargetID = nil
        selectedSourceIDs = [:]
        proposal = nil
        errorMessage = ""
    }
}
