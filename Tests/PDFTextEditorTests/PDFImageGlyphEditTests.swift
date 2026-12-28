import AppKit
import CoreText
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import PDFTextEditor

@Suite(.serialized)
struct PDFImageGlyphEditTests {
    @Test("同一ページの7を再利用して日付を置換し、元画像streamと範囲外画素を保つ")
    func replacesDateWithOriginalImageGlyph() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 62)),
            ("請求番号7", CGPoint(x: 145, y: 62)),
            ("2026/10/23", CGPoint(x: 20, y: 28))
        ])
        defer { fixture.remove() }
        let proposal = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/01/31",
            recognizedLines: fixture.ocrLines
        )
        #expect(proposal.edit.operations.contains { $0.replacementText == "7" })
        #expect(proposal.edit.operations.first(where: { $0.replacementText == "7" })?.source.lineText == "請求番号7")

        let preview = try PDFImageGlyphWriter.render(sourceURL: fixture.url, edits: [proposal.edit])
        let output = fixture.temporaryURL("edited.pdf")
        try PDFImageGlyphWriter.write(
            sourceURL: fixture.url, edits: [proposal.edit], to: output, verifyVisualOCR: false
        )
        let saved = try Data(contentsOf: output)
        #expect(preview == saved)
        #expect(saved.range(of: fixture.imageBytes) != nil)
        #expect(saved.scanOccurrences(of: Data("/Subtype /Image".utf8)) == 1)
        let document = try #require(PDFDocument(url: output))
        let text = document.string ?? ""
        #expect(text.contains("2027/01/31"))
        #expect(!text.contains("2026/11/30"))
    }

    @Test("2件の日付を元ソース基準で累積し、OCR文字列を重複なく更新する")
    func accumulatesTwoDates() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 62)),
            ("2026/10/23", CGPoint(x: 20, y: 28)),
            ("701", CGPoint(x: 160, y: 62))
        ])
        defer { fixture.remove() }
        let first = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/01/31",
            recognizedLines: fixture.ocrLines
        ).edit
        let second = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/10/23", replacementText: "2026/12/10",
            recognizedLines: fixture.ocrLines
        ).edit
        let output = fixture.temporaryURL("two.pdf")
        try PDFImageGlyphWriter.write(
            sourceURL: fixture.url, edits: [first, second], to: output, verifyVisualOCR: false
        )
        let text = try #require(PDFDocument(url: output)?.string)
        #expect(text.components(separatedBy: "2027/01/31").count - 1 == 1)
        #expect(text.components(separatedBy: "2026/12/10").count - 1 == 1)
        #expect(!text.contains("2026/11/30"))
        #expect(!text.contains("2026/10/23"))
    }

    @Test("桁数変更・記号位置変更・字形不足を理由付きで拒否する")
    func rejectsUnsupportedInputs() throws {
        let fixture = ScanImageFixture.make(lines: [("2026/11/30", CGPoint(x: 20, y: 50))])
        defer { fixture.remove() }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/1/31",
                recognizedLines: fixture.ocrLines
            )
        }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2026-11-30",
                recognizedLines: fixture.ocrLines
            )
        }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2029/11/30",
                recognizedLines: fixture.ocrLines
            )
        }
    }

    @Test("同じ日付が複数なら矩形候補の明示選択を要求する")
    func requiresExplicitTargetForDuplicateText() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 62)),
            ("2026/11/30", CGPoint(x: 20, y: 28)),
            ("7", CGPoint(x: 170, y: 62))
        ])
        defer { fixture.remove() }
        let found = try PDFImageGlyphEditEngine.targets(
            sourceURL: fixture.url, pageIndex: 0, targetText: "2026/11/30",
            recognizedLines: fixture.ocrLines
        )
        #expect(found.targets.count == 2)
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/11/30",
                recognizedLines: fixture.ocrLines
            )
        }
        let selected = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            targetID: found.targets[1].id, recognizedLines: fixture.ocrLines
        )
        #expect(selected.target.bounds.minY < found.targets[0].bounds.minY)
        let output = fixture.temporaryURL("duplicate-selected.pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        try PDFImageGlyphWriter.write(
            sourceURL: fixture.url, edits: [selected.edit], to: output, verifyVisualOCR: false
        )
        let text = try #require(PDFDocument(url: output)?.string)
        #expect(text.components(separatedBy: "2027/11/30").count - 1 == 1)
        #expect(text.components(separatedBy: "2026/11/30").count - 1 == 1)
    }

    @Test("大きさが一致しない字形候補を拒否する")
    func rejectsMismatchedGlyphSize() throws {
        let fixture = ScanImageFixture.make(
            lines: [("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 170, y: 50))],
            glyphScaleOverrides: ["7": 3]
        )
        defer { fixture.remove() }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/11/30",
                recognizedLines: fixture.ocrLines
            )
        }
    }

    @Test("既存のアプリOCR層を除去して新日付だけを再追加する")
    func replacesExistingOCRLayerWithoutDuplicates() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 170, y: 50))
        ])
        defer { fixture.remove() }
        let layeredData = try PDFOCRLayerWriter.add(
            linesByPage: [0: fixture.ocrLines], to: Data(contentsOf: fixture.url)
        )
        let layeredURL = fixture.temporaryURL("ocr-source.pdf")
        try layeredData.write(to: layeredURL)
        defer { try? FileManager.default.removeItem(at: layeredURL) }
        let edit = try PDFImageGlyphEditEngine.propose(
            sourceURL: layeredURL, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            recognizedLines: fixture.ocrLines
        ).edit
        let output = fixture.temporaryURL("ocr-edited.pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        try PDFImageGlyphWriter.write(
            sourceURL: layeredURL, edits: [edit], to: output, verifyVisualOCR: false
        )
        let text = try #require(PDFDocument(url: output)?.string)
        #expect(text.components(separatedBy: "2027/11/30").count - 1 == 1)
        #expect(!text.contains("2026/11/30"))
    }

    @Test("非白背景と罫線がある字形候補を拒否する")
    func rejectsBackgroundAndRule() throws {
        let gray = ScanImageFixture.make(
            lines: [("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 160, y: 50))],
            grayBackgroundRects: [CGRect(x: 158, y: 48, width: 12, height: 18)]
        )
        defer { gray.remove() }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: gray.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/11/30",
                recognizedLines: gray.ocrLines
            )
        }

        let ruled = ScanImageFixture.make(
            lines: [("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 160, y: 50))],
            ruleRects: [CGRect(x: 158, y: 55, width: 12, height: 1)]
        )
        defer { ruled.remove() }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: ruled.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/11/30",
                recognizedLines: ruled.ocrLines
            )
        }
    }

    @Test("共通Undo履歴で画像字形編集をundo/redoし同じIDを再編集する")
    @MainActor
    func modelUndoRedoAndReedit() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 50)), ("701", CGPoint(x: 160, y: 50))
        ])
        defer { fixture.remove() }
        let first = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/01/31",
            recognizedLines: fixture.ocrLines
        ).edit
        let model = EditorModel(initialURL: fixture.url)
        model.applyImageGlyphEdit(first, verifyVisualOCR: false)
        #expect(model.activeImageGlyphEdits.count == 1)
        #expect(model.previewDocument?.string?.contains("2027/01/31") == true)
        model.undoLastEdit()
        #expect(model.activeImageGlyphEdits.isEmpty)
        model.redoLastEdit()
        #expect(model.activeImageGlyphEdits.count == 1)

        let revised = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/31",
            editID: first.id, recognizedLines: fixture.ocrLines
        ).edit
        model.applyImageGlyphEdit(revised, verifyVisualOCR: false)
        #expect(model.activeImageGlyphEdits.count == 1)
        #expect(model.activeImageGlyphEdits[0].replacementText == "2027/11/31")
    }

    @Test("印刷準備でも画像字形編集を落とさない")
    func printPreparationKeepsEdit() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 170, y: 50))
        ])
        defer { fixture.remove() }
        let edit = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            recognizedLines: fixture.ocrLines
        ).edit
        let prepared = try PDFPrintPreparationEngine.prepare(
            sourceURL: fixture.url, edits: [], imageGlyphEdits: [edit],
            verifyImageGlyphVisualOCR: false
        )
        defer { prepared.cleanup() }
        #expect(prepared.document.string?.contains("2027/11/30") == true)
        #expect(!prepared.document.dataRepresentation()!.isEmpty)
    }

    @Test("nonzero box・rotation・既存注釈を保持し、元PDF上書きを拒否する")
    func preservesGeometryAndAnnotation() throws {
        let fixture = ScanImageFixture.make(
            lines: [("2026/11/30", CGPoint(x: 30, y: 60)), ("7", CGPoint(x: 170, y: 60))],
            mediaBox: CGRect(x: 10, y: 20, width: 240, height: 100),
            cropBox: CGRect(x: 15, y: 25, width: 230, height: 90),
            rotation: 90,
            addAnnotation: true
        )
        defer { fixture.remove() }
        let edit = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            recognizedLines: fixture.ocrLines
        ).edit
        let output = fixture.temporaryURL("geometry.pdf")
        try PDFImageGlyphWriter.write(
            sourceURL: fixture.url, edits: [edit], to: output, verifyVisualOCR: false
        )
        let sourcePage = try #require(PDFDocument(url: fixture.url)?.page(at: 0))
        let outputPage = try #require(PDFDocument(url: output)?.page(at: 0))
        #expect(outputPage.bounds(for: .mediaBox) == sourcePage.bounds(for: .mediaBox))
        #expect(outputPage.bounds(for: .cropBox) == sourcePage.bounds(for: .cropBox))
        #expect(outputPage.rotation == 90)
        #expect(outputPage.annotations.count == sourcePage.annotations.count)
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphWriter.write(
                sourceURL: fixture.url, edits: [edit], to: fixture.url, verifyVisualOCR: false
            )
        }
    }

    @Test("文字単位OCR座標をwriterが保持する")
    func ocrWriterUsesCharacterBoxes() throws {
        let fixture = ScanImageFixture.make(lines: [("2026/11/30", CGPoint(x: 20, y: 50))])
        defer { fixture.remove() }
        let data = try Data(contentsOf: fixture.url)
        let layered = try PDFOCRLayerWriter.add(linesByPage: [0: fixture.ocrLines], to: data)
        let text = String(decoding: layered, as: UTF8.self)
        // Each of the ten characters gets its own text matrix rather than one equal-width Tm.
        #expect(text.scanOccurrences(of: " Tm <") >= 10)
        let document = try #require(PDFDocument(data: layered))
        let page = try #require(document.page(at: 0))
        let glyph = try #require(PDFGlyphIndex.makeIndex(for: page).runs
            .flatMap(\.glyphs).first { $0.text == "2" })
        let expected = fixture.ocrLines[0].characterBoxes![0].bounds
        let media = page.bounds(for: .mediaBox)
        let expectedRect = CGRect(
            x: expected.minX * media.width, y: expected.minY * media.height,
            width: expected.width * media.width, height: expected.height * media.height
        )
        #expect(abs(glyph.advanceBox.minY - expectedRect.minY) < 0.05)
        #expect(abs(glyph.advanceBox.maxY - expectedRect.maxY) < 0.05)
    }

    @Test("先頭に短い見出しがあってもOCR行更新がcrashしない")
    func shortHeadingBeforeTargetDoesNotCrash() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("7", CGPoint(x: 170, y: 78)),
            ("2026/11/30", CGPoint(x: 20, y: 50))
        ])
        defer { fixture.remove() }
        let edit = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            recognizedLines: fixture.ocrLines
        ).edit
        let output = fixture.temporaryURL("short-heading.pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        try PDFImageGlyphWriter.write(
            sourceURL: fixture.url, edits: [edit], to: output, verifyVisualOCR: false
        )
        #expect(PDFDocument(url: output)?.string?.contains("2027/11/30") == true)
    }

    @Test("存在しない手動候補IDを先頭候補へfallbackしない")
    func invalidManualCandidateIsRejected() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 170, y: 50))
        ])
        defer { fixture.remove() }
        #expect(throws: PDFImageGlyphEditError.self) {
            try PDFImageGlyphEditEngine.propose(
                sourceURL: fixture.url, pageIndex: 0,
                targetText: "2026/11/30", replacementText: "2027/11/30",
                recognizedLines: fixture.ocrLines,
                selectedSourceIDs: [3: UUID()]
            )
        }
    }

    @Test("未編集ページの既存OCR層だけを保持する")
    func partialOCRRemovalKeepsUneditedPage() throws {
        let source = RawPDFBuilder.multiPagePDF(pages: [
            (CGRect(x: 0, y: 0, width: 240, height: 100), "q Q"),
            (CGRect(x: 0, y: 0, width: 240, height: 100), "q Q")
        ])
        defer { try? FileManager.default.removeItem(at: source) }
        let layered = try PDFOCRLayerWriter.add(linesByPage: [
            0: [PDFOCRLine(pageIndex: 0, text: "EDITED PAGE", confidence: 1,
                           bounds: CGRect(x: 0.1, y: 0.3, width: 0.5, height: 0.2))],
            1: [PDFOCRLine(pageIndex: 1, text: "KEEP PAGE", confidence: 1,
                           bounds: CGRect(x: 0.1, y: 0.3, width: 0.5, height: 0.2))]
        ], to: Data(contentsOf: source))
        let partiallyRemoved = try PDFOCRLayerWriter.removingLayer(
            from: layered, pageIndexes: [0]
        )
        let document = try #require(PDFDocument(data: partiallyRemoved))
        #expect((document.page(at: 0)?.string ?? "").contains("EDITED PAGE") == false)
        #expect(document.page(at: 1)?.string?.contains("KEEP PAGE") == true)
    }

    @Test("writer検証失敗時は画像編集履歴を追加しない")
    @MainActor
    func failedWriterDoesNotChangeHistory() throws {
        let fixture = ScanImageFixture.make(lines: [
            ("2026/11/30", CGPoint(x: 20, y: 50)), ("7", CGPoint(x: 170, y: 50))
        ])
        let edit = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/11/30",
            recognizedLines: fixture.ocrLines
        ).edit
        let model = EditorModel(initialURL: fixture.url)
        fixture.remove()
        model.applyImageGlyphEdit(edit, verifyVisualOCR: false)
        #expect(model.activeImageGlyphEdits.isEmpty)
        #expect(model.previewDocument == nil)
    }

    @Test(
        "Helvetica JPEG帳票を実Visionで認識し0/1/別列7を欠けずに置換する",
        .enabled(if: ProcessInfo.processInfo.environment["PDF_EDITOR_RUN_VISION_OCR_TESTS"] == "1",
                 "Set PDF_EDITOR_RUN_VISION_OCR_TESTS=1 to exercise rendered-image OCR verification.")
    )
    func visionRecognizesFontRasterAndRenderedReplacement() throws {
        let fixture = try FontRasterScanFixture.make()
        defer { fixture.remove() }
        let proposal = try PDFImageGlyphEditEngine.propose(
            sourceURL: fixture.url, pageIndex: 0,
            targetText: "2026/11/30", replacementText: "2027/01/31"
        )
        #expect(proposal.edit.operations.first { $0.replacementText == "0" }?.source.lineText
            .contains("2026/11/30") == true)
        #expect(proposal.edit.operations.first { $0.replacementText == "1" }?.source.lineText
            .contains("2026/11/30") == true)
        #expect(proposal.edit.operations.first { $0.replacementText == "7" }?.source.lineText
            .contains("7") == true)
        let output = fixture.temporaryURL("vision-edited.pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        try PDFImageGlyphWriter.write(sourceURL: fixture.url, edits: [proposal.edit], to: output)
        #expect(PDFDocument(url: output)?.string?.contains("2027/01/31") == true)
    }
}

private struct FontRasterScanFixture {
    let url: URL

    static func make() throws -> FontRasterScanFixture {
        let pageWidth: CGFloat = 640
        let pageHeight: CGFloat = 220
        let imageScale: CGFloat = 2
        let width = Int(pageWidth * imageScale)
        let height = Int(pageHeight * imageScale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw PDFImageGlyphEditError.cannotSave }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(NSColor.black.cgColor)
        context.textMatrix = .identity

        func draw(_ text: String, fontName: String, size: CGFloat, at point: CGPoint) {
            let font = CTFontCreateWithName(fontName as CFString, size * imageScale, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: text,
                // Financial forms keep digit advances fixed. Disable pair kerning
                // (Helvetica's "11" otherwise leaves too little room for a full 0).
                attributes: [.font: font, .foregroundColor: NSColor.black, .kern: 0]
            ))
            context.textPosition = CGPoint(x: point.x * imageScale, y: point.y * imageScale)
            CTLineDraw(line, context)
        }
        draw("請求書", fontName: "HiraginoSans-W3", size: 24, at: CGPoint(x: 24, y: 174))
        draw("お支払期限：", fontName: "HiraginoSans-W3", size: 20, at: CGPoint(x: 40, y: 108))
        draw("2026/11/30", fontName: "Helvetica", size: 22, at: CGPoint(x: 230, y: 108))
        draw("請求番号：", fontName: "HiraginoSans-W3", size: 20, at: CGPoint(x: 40, y: 48))
        draw("7", fontName: "Helvetica", size: 22, at: CGPoint(x: 230, y: 48))

        guard let image = context.makeImage() else { throw PDFImageGlyphEditError.cannotSave }
        let representation = NSBitmapImageRep(cgImage: image)
        guard let jpeg = representation.representation(
            using: .jpeg, properties: [.compressionFactor: 0.72]
        ) else { throw PDFImageGlyphEditError.cannotSave }
        let content = "q \(pageWidth) 0 0 \(pageHeight) 0 0 cm /Im0 Do Q"
        let url = RawPDFBuilder.build(objects: [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data(("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(pageWidth) \(pageHeight)] "
                  + "/Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>").utf8),
            RawPDFBuilder.streamObject(dict: "", streamData: Data(content.utf8)),
            RawPDFBuilder.streamObject(
                dict: "/Type /XObject /Subtype /Image /Width \(width) /Height \(height) "
                    + "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode",
                streamData: jpeg
            )
        ])
        return FontRasterScanFixture(url: url)
    }

    func temporaryURL(_ name: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private struct ScanImageFixture {
    let url: URL
    let imageBytes: Data
    let ocrLines: [PDFOCRLine]
    private let files: [URL]

    static func make(
        lines: [(String, CGPoint)],
        grayBackgroundRects: [CGRect] = [],
        ruleRects: [CGRect] = [],
        mediaBox: CGRect = CGRect(x: 0, y: 0, width: 240, height: 100),
        cropBox: CGRect? = nil,
        rotation: Int = 0,
        addAnnotation: Bool = false,
        glyphScaleOverrides: [Character: Int] = [:]
    ) -> ScanImageFixture {
        let width = Int(mediaBox.width)
        let height = Int(mediaBox.height)
        var pixels = [UInt8](repeating: 255, count: width * height * 3)
        func fill(_ rect: CGRect, value: UInt8) {
            for pageY in max(Int(mediaBox.minY), Int(rect.minY))..<min(Int(mediaBox.maxY), Int(rect.maxY)) {
                for pageX in max(Int(mediaBox.minX), Int(rect.minX))..<min(Int(mediaBox.maxX), Int(rect.maxX)) {
                    let x = pageX - Int(mediaBox.minX)
                    let y = height - 1 - (pageY - Int(mediaBox.minY))
                    let offset = (y * width + x) * 3
                    pixels[offset] = value; pixels[offset + 1] = value; pixels[offset + 2] = value
                }
            }
        }
        for rect in grayBackgroundRects { fill(rect, value: 205) }
        for rect in ruleRects { fill(rect, value: 0) }

        var ocrLines: [PDFOCRLine] = []
        for (lineIndex, item) in lines.enumerated() {
            let (text, origin) = item
            var boxes: [PDFOCRCharacterBox] = []
            for (index, character) in text.enumerated() {
                let glyphScale = glyphScaleOverrides[character] ?? 2
                let cell = CGRect(
                    x: origin.x + CGFloat(index * 9), y: origin.y,
                    width: CGFloat(max(8, glyphScale * 3 + 2)),
                    height: CGFloat(max(14, glyphScale * 5 + 4))
                )
                draw(character: character, in: cell, glyphScale: glyphScale, fill: fill)
                boxes.append(PDFOCRCharacterBox(text: String(character), bounds: normalized(cell, mediaBox)))
            }
            let union = boxes.map(\.bounds).reduce(CGRect.null) { $0.union($1) }
            ocrLines.append(PDFOCRLine(
                pageIndex: 0, text: text, confidence: 0.99, bounds: union, characterBoxes: boxes
            ))
            _ = lineIndex
        }
        let imageBytes = Data(pixels)
        let crop = cropBox.map { "/CropBox [\($0.minX) \($0.minY) \($0.maxX) \($0.maxY)]" } ?? ""
        let annotation = addAnnotation ? "/Annots [6 0 R]" : ""
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [\(mediaBox.minX) \(mediaBox.minY) \(mediaBox.maxX) \(mediaBox.maxY)] \(crop) /Rotate \(rotation) /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R \(annotation) >>"
        let content = "q \(mediaBox.width) 0 0 \(mediaBox.height) \(mediaBox.minX) \(mediaBox.minY) cm /Im0 Do Q"
        var objects: [Data] = [
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data(page.utf8),
            RawPDFBuilder.streamObject(dict: "", streamData: Data(content.utf8)),
            RawPDFBuilder.streamObject(
                dict: "/Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceRGB /BitsPerComponent 8",
                streamData: imageBytes
            )
        ]
        if addAnnotation {
            objects.append(Data("<< /Type /Annot /Subtype /Text /Rect [20 30 30 40] /Contents (memo) >>".utf8))
        }
        let url = RawPDFBuilder.build(objects: objects)
        return ScanImageFixture(url: url, imageBytes: imageBytes, ocrLines: ocrLines, files: [url])
    }

    func temporaryURL(_ name: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    func remove() {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private static func normalized(_ rect: CGRect, _ media: CGRect) -> CGRect {
        CGRect(x: (rect.minX - media.minX) / media.width,
               y: (rect.minY - media.minY) / media.height,
               width: rect.width / media.width,
               height: rect.height / media.height)
    }

    private static func draw(
        character: Character, in cell: CGRect, glyphScale: Int, fill: (CGRect, UInt8) -> Void
    ) {
        let patterns: [Character: [String]] = [
            "0": ["111", "101", "101", "101", "111"],
            "1": ["010", "110", "010", "010", "111"],
            "2": ["111", "001", "111", "100", "111"],
            "3": ["111", "001", "111", "001", "111"],
            "4": ["101", "101", "111", "001", "001"],
            "5": ["111", "100", "111", "001", "111"],
            "6": ["111", "100", "111", "101", "111"],
            "7": ["111", "001", "010", "010", "010"],
            "8": ["111", "101", "111", "101", "111"],
            "9": ["111", "101", "111", "001", "111"],
            "/": ["001", "001", "010", "100", "100"],
            "-": ["000", "000", "111", "000", "000"],
            ".": ["000", "000", "000", "000", "010"]
        ]
        guard let pattern = patterns[character] else { return }
        for (row, values) in pattern.enumerated() {
            for (column, value) in values.enumerated() where value == "1" {
                fill(CGRect(x: cell.minX + 1 + CGFloat(column * glyphScale),
                            y: cell.minY + 2 + CGFloat((4 - row) * glyphScale),
                            width: CGFloat(glyphScale), height: CGFloat(glyphScale)), 0)
            }
        }
    }
}

private extension Data {
    func scanOccurrences(of needle: Data) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = startIndex
        while start < endIndex, let range = self[start...].range(of: needle) {
            count += 1
            start = range.upperBound
        }
        return count
    }
}

private extension String {
    func scanOccurrences(of needle: String) -> Int {
        components(separatedBy: needle).count - 1
    }
}
