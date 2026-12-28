import AppKit
import CoreGraphics
import Foundation
import PDFKit

struct PDFImageGlyphSource: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let lineText: String
    let cellBounds: CGRect
    let inkBounds: CGRect
    let confidence: Float
}

struct PDFImageGlyphOperation: Equatable, Sendable {
    let targetText: String
    let replacementText: String
    let targetCellBounds: CGRect
    let targetInkBounds: CGRect
    let source: PDFImageGlyphSource
    /// Preserve the original image scale. OCR cell height is not a font-size
    /// measurement: an isolated digit and a whole date have different boxes.
    let scale: CGFloat
    let clearBounds: CGRect
    let destinationBounds: CGRect

    var allowedBounds: CGRect {
        clearBounds.union(destinationBounds)
    }
}

struct PDFImageGlyphEdit: Identifiable, Sendable {
    let id: UUID
    let pageIndex: Int
    let targetText: String
    let replacementText: String
    let targetBounds: CGRect
    let imageResourceName: String
    let imageTransform: CGAffineTransform
    let operations: [PDFImageGlyphOperation]
    let originalOCRLines: [PDFOCRLine]
    let targetCharacterBounds: [CGRect]

    var allowedBounds: [CGRect] { operations.map(\.allowedBounds) }
}

struct PDFImageGlyphTarget: Identifiable, Sendable {
    let id: UUID
    let pageIndex: Int
    let lineIndex: Int
    let characterRange: Range<Int>
    let text: String
    let bounds: CGRect
    let confidence: Float
}

struct PDFImageGlyphProposal: Sendable {
    let target: PDFImageGlyphTarget
    let edit: PDFImageGlyphEdit
    /// Changed target character index -> compatible sources on the same original page.
    let candidates: [Int: [PDFImageGlyphSource]]
}

enum PDFImageGlyphEditError: LocalizedError {
    case unreadableSource
    case lockedSource
    case invalidPage
    case invalidText
    case unequalLength
    case unsupportedSeparators
    case targetNotFound
    case ambiguousTarget
    case impreciseOCR
    case lowConfidence
    case unsupportedPageStructure
    case externalOCR
    case nonWhiteBackground
    case ruledCell
    case missingGlyph(String)
    case incompatibleGlyph(String)
    case invalidSourceSelection
    case visualVerificationFailed
    case sourceOverwriteDenied
    case incompatibleEdits
    case cannotSave

    var errorDescription: String? {
        switch self {
        case .unreadableSource: "PDFを読み込めませんでした。"
        case .lockedSource: "パスワードで保護されたPDFは編集できません。"
        case .invalidPage: "指定したページがありません。"
        case .invalidText: "数字と日付記号（/、-、.）だけを指定してください。日本語文章や空白は対象外です。"
        case .unequalLength: "元と置換後は同じ文字数にしてください。桁数が変わる置換には対応していません。"
        case .unsupportedSeparators: "日付記号の位置は変更できません。数字だけを置換してください。"
        case .targetNotFound: "指定した文字列を文字単位で認識できませんでした。"
        case .ambiguousTarget: "同じ文字列が複数あります。候補画像を確認して対象を選んでください。"
        case .impreciseOCR: "文字ごとの位置を取得できなかったため確定できません。"
        case .lowConfidence: "OCRの信頼度が低いため確定できません。"
        case .unsupportedPageStructure: "この機能は、ページ上で直接参照される単一の画像から成るPDFだけに対応しています。"
        case .externalOCR: "外部ツールのOCR層は安全に更新できません。OCR層を除いた元画像PDFで実行してください。"
        case .nonWhiteBackground: "対象または字形候補が白背景ではないため確定できません。"
        case .ruledCell: "対象または字形候補に罫線・隣の字が入るため確定できません。"
        case .missingGlyph(let glyph): "同じページに「\(glyph)」の安全な字形候補がありません。"
        case .incompatibleGlyph(let glyph): "「\(glyph)」の候補は大きさ・太さが一致しないため確定できません。"
        case .invalidSourceSelection: "選択した字形候補を使用できません。候補を選び直してください。"
        case .visualVerificationFailed: "置換後の画像から新しい文字を確認できないため保存を中止しました。"
        case .sourceOverwriteDenied: "元のPDFとは別のファイル名を指定してください。"
        case .incompatibleEdits: "スキャン文字置換は通常文字編集・注釈編集と同時保存できません。別々に保存してください。"
        case .cannotSave: "元画像を保ったまま編集結果を保存できませんでした。"
        }
    }
}

enum PDFImageGlyphEditEngine {
    static func targets(
        sourceURL: URL,
        pageIndex: Int,
        targetText: String,
        recognizedLines: [PDFOCRLine]? = nil
    ) throws -> (targets: [PDFImageGlyphTarget], lines: [PDFOCRLine]) {
        let input = try inputPage(sourceURL: sourceURL, pageIndex: pageIndex)
        try validateText(targetText, replacement: targetText)
        let lines = try recognizedLines ?? withExtendedLifetime(input.document) {
            try PDFOCREngine.recognizePage(
                page: input.page, pageIndex: pageIndex, languages: ["ja-JP", "en-US"]
            )
        }
        var matches: [PDFImageGlyphTarget] = []
        for (lineIndex, line) in lines.enumerated() {
            guard let boxes = line.characterBoxes, boxes.count == line.text.count else { continue }
            let characters = Array(line.text)
            let needle = Array(targetText)
            guard needle.count <= characters.count else { continue }
            for start in 0...(characters.count - needle.count) where Array(characters[start..<(start + needle.count)]) == needle {
                let selected = Array(boxes[start..<(start + needle.count)])
                let bounds = selected.map { pdfRect($0.bounds, in: input.mediaBox) }
                    .reduce(CGRect.null) { $0.union($1) }
                matches.append(PDFImageGlyphTarget(
                    id: stableID(pageIndex: pageIndex, lineIndex: lineIndex, start: start, bounds: bounds),
                    pageIndex: pageIndex,
                    lineIndex: lineIndex,
                    characterRange: start..<(start + needle.count),
                    text: targetText,
                    bounds: bounds,
                    confidence: line.confidence
                ))
            }
        }
        return (matches, lines)
    }

    static func propose(
        sourceURL: URL,
        pageIndex: Int,
        targetText: String,
        replacementText: String,
        targetID: UUID? = nil,
        editID: UUID = UUID(),
        recognizedLines: [PDFOCRLine]? = nil,
        selectedSourceIDs: [Int: UUID] = [:]
    ) throws -> PDFImageGlyphProposal {
        try validateText(targetText, replacement: replacementText)
        let input = try inputPage(sourceURL: sourceURL, pageIndex: pageIndex)
        let found = try targets(
            sourceURL: sourceURL, pageIndex: pageIndex, targetText: targetText,
            recognizedLines: recognizedLines
        )
        guard !found.targets.isEmpty else { throw PDFImageGlyphEditError.targetNotFound }
        let target: PDFImageGlyphTarget
        if let targetID {
            guard let selected = found.targets.first(where: { $0.id == targetID }) else {
                throw PDFImageGlyphEditError.targetNotFound
            }
            target = selected
        } else {
            guard found.targets.count == 1 else { throw PDFImageGlyphEditError.ambiguousTarget }
            target = found.targets[0]
        }
        guard target.confidence >= 0.75 else { throw PDFImageGlyphEditError.lowConfidence }
        guard let imageInvocation = PDFImageInvocationScanner.singleImage(in: input.cgPage) else {
            throw PDFImageGlyphEditError.unsupportedPageStructure
        }
        let raster = try withExtendedLifetime(input.cgDocument) {
            try PageRaster(page: input.cgPage, bounds: input.mediaBox, scale: 4)
        }
        guard let targetLineBoxes = found.lines[target.lineIndex].characterBoxes else {
            throw PDFImageGlyphEditError.impreciseOCR
        }
        let pageCharacters = try measuredCharacters(
            lines: found.lines, mediaBox: input.mediaBox, raster: raster
        )
        let oldCharacters = Array(targetText)
        let newCharacters = Array(replacementText)
        var operations: [PDFImageGlyphOperation] = []
        var candidatesByIndex: [Int: [PDFImageGlyphSource]] = [:]
        let changedOffsets = Set(oldCharacters.indices.filter { oldCharacters[$0] != newCharacters[$0] })
        guard Set(selectedSourceIDs.keys).isSubset(of: changedOffsets) else {
            throw PDFImageGlyphEditError.invalidSourceSelection
        }
        for offset in oldCharacters.indices where oldCharacters[offset] != newCharacters[offset] {
            let boxIndex = target.characterRange.lowerBound + offset
            let targetCell = segmentedCell(
                boxes: targetLineBoxes, index: boxIndex, mediaBox: input.mediaBox, raster: raster
            )
            guard let targetMeasurement = try raster.measureInkMetrics(in: targetCell) else {
                throw PDFImageGlyphEditError.nonWhiteBackground
            }
            let targetInk = targetMeasurement.bounds
            let placementBounds = try safePlacementBounds(
                boxes: targetLineBoxes, index: boxIndex, mediaBox: input.mediaBox,
                raster: raster, cell: targetCell, ink: targetInk
            )
            let targetAssessment = try raster.assess(cell: targetCell, ink: targetInk)
            guard targetAssessment.whiteBackground else { throw PDFImageGlyphEditError.nonWhiteBackground }
            guard !targetAssessment.hasRuleOrNeighbor else { throw PDFImageGlyphEditError.ruledCell }

            let desired = String(newCharacters[offset])
            let targetLineText = found.lines[target.lineIndex].text
            let allSources = pageCharacters.filter { measured in
                measured.source.text == desired
                    && measured.source.confidence >= 0.75
                    && !measured.source.cellBounds.intersects(targetCell)
                    && measured.whiteBackground
                    && !measured.hasRuleOrNeighbor
            }.sorted { lhs, rhs in
                candidateRank(
                    lhs, targetLineText: targetLineText, targetCell: targetCell,
                    targetInk: targetInk, targetDarkPixels: targetMeasurement.darkPixels
                ) < candidateRank(
                    rhs, targetLineText: targetLineText, targetCell: targetCell,
                    targetInk: targetInk, targetDarkPixels: targetMeasurement.darkPixels
                )
            }
            guard !allSources.isEmpty else { throw PDFImageGlyphEditError.missingGlyph(desired) }
            let compatible = allSources.filter {
                let cellHeightRatio = $0.source.cellBounds.height / max(0.01, targetCell.height)
                let inkHeightRatio = $0.source.inkBounds.height / max(0.01, targetInk.height)
                let strokeRatio = CGFloat($0.darkPixels) / max(1, CGFloat(targetMeasurement.darkPixels))
                let sourceBaselineOffset = ($0.source.inkBounds.minY - $0.source.cellBounds.minY)
                    / max(0.01, $0.source.cellBounds.height)
                let targetBaselineOffset = (targetInk.minY - targetCell.minY)
                    / max(0.01, targetCell.height)
                return (0.90...1.10).contains(cellHeightRatio)
                    && (0.85...1.15).contains(inkHeightRatio)
                    && (0.40...2.50).contains(strokeRatio)
                    && abs(sourceBaselineOffset - targetBaselineOffset) <= 0.15
                    && placementBounds.contains(destinationBounds(source: $0.source, cell: targetCell))
            }
            guard !compatible.isEmpty else { throw PDFImageGlyphEditError.incompatibleGlyph(desired) }
            let candidates = compatible.map(\.source)
            candidatesByIndex[offset] = candidates
            let source: PDFImageGlyphSource
            if let selectedID = selectedSourceIDs[offset] {
                guard let selected = candidates.first(where: { $0.id == selectedID }) else {
                    throw PDFImageGlyphEditError.invalidSourceSelection
                }
                source = selected
            } else {
                source = candidates[0]
            }
            let scale: CGFloat = 1
            let destination = destinationBounds(source: source, cell: targetCell)
            let clear = targetInk.insetBy(dx: -0.65, dy: -0.65).intersection(
                targetCell.insetBy(dx: -0.2, dy: -0.2)
            )
            guard !clear.isNull, !destination.isNull,
                  placementBounds.contains(destination) else {
                throw PDFImageGlyphEditError.incompatibleGlyph(desired)
            }
            operations.append(PDFImageGlyphOperation(
                targetText: String(oldCharacters[offset]),
                replacementText: desired,
                targetCellBounds: targetCell,
                targetInkBounds: targetInk,
                source: source,
                scale: scale,
                clearBounds: clear,
                destinationBounds: destination
            ))
        }
        guard !operations.isEmpty else { throw PDFImageGlyphEditError.invalidText }
        let targetBounds = targetLineBoxes[target.characterRange]
            .map { pdfRect($0.bounds, in: input.mediaBox) }
            .reduce(CGRect.null) { $0.union($1) }
        let edit = PDFImageGlyphEdit(
            id: editID,
            pageIndex: pageIndex,
            targetText: targetText,
            replacementText: replacementText,
            targetBounds: targetBounds,
            imageResourceName: imageInvocation.name,
            imageTransform: imageInvocation.transform,
            operations: operations,
            originalOCRLines: found.lines,
            targetCharacterBounds: targetLineBoxes[target.characterRange].map(\.bounds)
        )
        return PDFImageGlyphProposal(target: target, edit: edit, candidates: candidatesByIndex)
    }

    static func candidateImage(
        sourceURL: URL, pageIndex: Int, bounds: CGRect, scale: CGFloat = 3
    ) -> NSImage? {
        guard let document = CGPDFDocument(sourceURL as CFURL),
              let page = document.page(at: pageIndex + 1) else { return nil }
        let mediaBox = page.getBoxRect(.mediaBox)
        guard let raster = try? PageRaster(page: page, bounds: mediaBox, scale: scale) else { return nil }
        return raster.image(cropping: bounds.insetBy(dx: -1.5, dy: -1.5))
    }

    private struct InputPage {
        let document: PDFDocument
        let cgDocument: CGPDFDocument
        let page: PDFPage
        let cgPage: CGPDFPage
        let mediaBox: CGRect
    }

    private static func inputPage(sourceURL: URL, pageIndex: Int) throws -> InputPage {
        guard let document = PDFDocument(url: sourceURL),
              let cgDocument = CGPDFDocument(sourceURL as CFURL) else {
            throw PDFImageGlyphEditError.unreadableSource
        }
        guard !document.isLocked else { throw PDFImageGlyphEditError.lockedSource }
        guard let page = document.page(at: pageIndex), let cgPage = cgDocument.page(at: pageIndex + 1) else {
            throw PDFImageGlyphEditError.invalidPage
        }
        if !(page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let data = try? Data(contentsOf: sourceURL), !PDFOCRLayerWriter.hasLayer(in: data) {
            throw PDFImageGlyphEditError.externalOCR
        }
        return InputPage(
            document: document, cgDocument: cgDocument, page: page, cgPage: cgPage,
            mediaBox: cgPage.getBoxRect(.mediaBox)
        )
    }

    private static func validateText(_ target: String, replacement: String) throws {
        let allowed = CharacterSet(charactersIn: "0123456789/.-")
        guard !target.isEmpty, !replacement.isEmpty,
              target.unicodeScalars.allSatisfy(allowed.contains),
              replacement.unicodeScalars.allSatisfy(allowed.contains) else {
            throw PDFImageGlyphEditError.invalidText
        }
        guard target.count == replacement.count else { throw PDFImageGlyphEditError.unequalLength }
        for (old, new) in zip(target, replacement) where !old.isNumber || !new.isNumber {
            guard old == new else { throw PDFImageGlyphEditError.unsupportedSeparators }
        }
    }

    private struct MeasuredCharacter {
        let source: PDFImageGlyphSource
        let whiteBackground: Bool
        let hasRuleOrNeighbor: Bool
        let darkPixels: Int
    }

    private static func measuredCharacters(
        lines: [PDFOCRLine], mediaBox: CGRect, raster: PageRaster
    ) throws -> [MeasuredCharacter] {
        var result: [MeasuredCharacter] = []
        for (lineIndex, line) in lines.enumerated() {
            guard let boxes = line.characterBoxes, boxes.count == line.text.count else { continue }
            for (characterIndex, box) in boxes.enumerated() where box.text.count == 1 {
                let cell = segmentedCell(
                    boxes: boxes, index: characterIndex, mediaBox: mediaBox, raster: raster
                )
                guard let measurement = try raster.measureInkMetrics(in: cell) else { continue }
                let ink = measurement.bounds
                let assessment = try raster.assess(cell: cell, ink: ink)
                result.append(MeasuredCharacter(
                    source: PDFImageGlyphSource(
                        id: stableID(pageIndex: line.pageIndex, lineIndex: lineIndex,
                                     start: characterIndex, bounds: cell),
                        text: box.text,
                        lineText: line.text,
                        cellBounds: cell,
                        inkBounds: ink,
                        confidence: line.confidence
                    ),
                    whiteBackground: assessment.whiteBackground,
                    hasRuleOrNeighbor: assessment.hasRuleOrNeighbor,
                    darkPixels: measurement.darkPixels
                ))
            }
        }
        return result
    }

    private static func pdfRect(_ normalized: CGRect, in mediaBox: CGRect) -> CGRect {
        CGRect(
            x: mediaBox.minX + normalized.minX * mediaBox.width,
            y: mediaBox.minY + normalized.minY * mediaBox.height,
            width: normalized.width * mediaBox.width,
            height: normalized.height * mediaBox.height
        )
    }

    private static func segmentedCell(
        boxes: [PDFOCRCharacterBox], index: Int, mediaBox: CGRect, raster: PageRaster
    ) -> CGRect {
        let rects = boxes.map { pdfRect($0.bounds, in: mediaBox) }
        let original = rects[index]
        guard original.width > 0, original.height > 0 else { return original }
        let band = original.insetBy(dx: 0, dy: -1)
        var minX = original.minX - 1
        var maxX = original.maxX + 1
        if index > 0 {
            let previous = rects[index - 1]
            if previous.width > 0 {
                minX = raster.verticalProjectionValley(
                    from: previous.midX, to: original.midX, in: band
                )
            }
        }
        if index + 1 < boxes.count {
            let next = rects[index + 1]
            if next.width > 0 {
                maxX = raster.verticalProjectionValley(
                    from: original.midX, to: next.midX, in: band
                )
            }
        }
        guard maxX > minX else { return original }
        return CGRect(x: minX, y: band.minY, width: maxX - minX, height: band.height)
    }

    /// A narrow digit's cell is not the available ink width. Permit the replacement
    /// to use adjacent white space, stopping before the neighbouring actual glyph.
    private static func safePlacementBounds(
        boxes: [PDFOCRCharacterBox], index: Int, mediaBox: CGRect,
        raster: PageRaster, cell: CGRect, ink: CGRect
    ) throws -> CGRect {
        var left = cell.minX - 1
        var right = cell.maxX + 1
        for otherIndex in boxes.indices where otherIndex != index {
            let otherCell = segmentedCell(
                boxes: boxes, index: otherIndex, mediaBox: mediaBox, raster: raster
            )
            guard let otherInk = try raster.measureInk(in: otherCell) else { continue }
            if otherInk.maxX <= ink.minX { left = max(left, otherInk.maxX + 0.2) }
            if otherInk.minX >= ink.maxX { right = min(right, otherInk.minX - 0.2) }
        }
        return CGRect(x: left, y: cell.minY - 0.35,
                      width: max(0, right - left), height: cell.height + 0.7)
    }

    private static func destinationBounds(source: PDFImageGlyphSource, cell: CGRect) -> CGRect {
        let scale: CGFloat = 1
        return CGRect(
            x: cell.midX + (source.inkBounds.midX - source.cellBounds.midX) * scale
                - source.inkBounds.width * scale / 2,
            y: cell.minY + (source.inkBounds.minY - source.cellBounds.minY) * scale,
            width: source.inkBounds.width * scale,
            height: source.inkBounds.height * scale
        ).insetBy(dx: -0.25, dy: -0.25)
    }

    private static func candidateRank(
        _ measured: MeasuredCharacter,
        targetLineText: String,
        targetCell: CGRect,
        targetInk: CGRect,
        targetDarkPixels: Int
    ) -> (Int, CGFloat) {
        let source = measured.source
        let linePriority: Int
        if source.lineText == targetLineText {
            linePriority = 0
        } else if containsDate(source.lineText) && containsDate(targetLineText) {
            linePriority = 1
        } else {
            linePriority = 2
        }
        let scale: CGFloat = 1
        let renderedInkHeight = source.inkBounds.height * scale
        let renderedBaselineOffset = (source.inkBounds.minY - source.cellBounds.minY) * scale
        let targetBaselineOffset = targetInk.minY - targetCell.minY
        let renderedDarkPixels = CGFloat(measured.darkPixels) * scale * scale
        let distance = abs(log(max(0.01, renderedInkHeight) / max(0.01, targetInk.height)))
            + abs(renderedBaselineOffset - targetBaselineOffset) / max(1, targetCell.height)
            + 0.08 * abs(log(max(1, renderedDarkPixels) / max(1, CGFloat(targetDarkPixels))))
        return (linePriority, distance)
    }

    private static func containsDate(_ text: String) -> Bool {
        text.range(
            of: #"[0-9]{4}[/.-][0-9]{1,2}[/.-][0-9]{1,2}"#,
            options: .regularExpression
        ) != nil
    }

    private static func stableID(pageIndex: Int, lineIndex: Int, start: Int, bounds: CGRect) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        let values = [pageIndex, lineIndex, start, Int((bounds.minX * 100).rounded()),
                      Int((bounds.minY * 100).rounded()), Int((bounds.width * 100).rounded())]
        for (index, value) in values.enumerated() {
            let unsigned = UInt32(truncatingIfNeeded: value)
            for byte in 0..<4 { bytes[(index * 3 + byte) % 16] ^= UInt8(truncatingIfNeeded: unsigned >> (byte * 8)) }
        }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

private struct PDFImageInvocation {
    let name: String
    let transform: CGAffineTransform
}

private final class PDFImageInvocationScanState {
    var transforms: [CGAffineTransform] = [.identity]
    var images: [PDFImageInvocation] = []
}

private func imageState(_ info: UnsafeMutableRawPointer?) -> PDFImageInvocationScanState? {
    guard let info else { return nil }
    return Unmanaged<PDFImageInvocationScanState>.fromOpaque(info).takeUnretainedValue()
}

private func imagePush(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info), let current = state.transforms.last else { return }
    state.transforms.append(current)
}

private func imagePop(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info), state.transforms.count > 1 else { return }
    state.transforms.removeLast()
}

private func imageConcat(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info), let current = state.transforms.last else { return }
    var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0
    var c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
    guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
          CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
          CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else { return }
    let matrix = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
    state.transforms[state.transforms.count - 1] = matrix.concatenating(current)
}

private func imageDo(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info), let transform = state.transforms.last else { return }
    var namePointer: UnsafePointer<Int8>?
    guard CGPDFScannerPopName(scanner, &namePointer), let namePointer else { return }
    let name = String(cString: namePointer)
    let content = CGPDFScannerGetContentStream(scanner)
    let object = name.withCString { CGPDFContentStreamGetResource(content, "XObject", $0) }
    guard let object, CGPDFObjectGetType(object) == .stream else { return }
    var stream: CGPDFStreamRef?
    guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
          let dictionary = CGPDFStreamGetDictionary(stream) else { return }
    var subtype: UnsafePointer<Int8>?
    guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype),
          subtype.map({ String(cString: $0) }) == "Image" else { return }
    state.images.append(PDFImageInvocation(name: name, transform: transform))
}

private enum PDFImageInvocationScanner {
    static func singleImage(in page: CGPDFPage) -> PDFImageInvocation? {
        let state = PDFImageInvocationScanState()
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q", imagePush)
        CGPDFOperatorTableSetCallback(table, "Q", imagePop)
        CGPDFOperatorTableSetCallback(table, "cm", imageConcat)
        CGPDFOperatorTableSetCallback(table, "Do", imageDo)
        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        guard let scanner = CGPDFScannerCreate(
            content, table, Unmanaged.passUnretained(state).toOpaque()
        ) as CGPDFScannerRef? else { return nil }
        defer { CGPDFScannerRelease(scanner) }
        guard CGPDFScannerScan(scanner), state.images.count == 1 else { return nil }
        return state.images[0]
    }
}

private struct PageRaster {
    struct Assessment { let whiteBackground: Bool; let hasRuleOrNeighbor: Bool }
    struct InkMeasurement { let bounds: CGRect; let darkPixels: Int }

    let bounds: CGRect
    let scale: CGFloat
    let width: Int
    let height: Int
    let bytesPerRow: Int
    var data: Data

    init(page: CGPDFPage, bounds: CGRect, scale: CGFloat) throws {
        let pageBounds = bounds
        let rasterScale = scale
        let rasterWidth = max(1, Int(ceil(pageBounds.width * rasterScale)))
        let rasterHeight = max(1, Int(ceil(pageBounds.height * rasterScale)))
        let rasterBytesPerRow = rasterWidth * 4
        self.bounds = pageBounds
        self.scale = rasterScale
        width = rasterWidth
        height = rasterHeight
        bytesPerRow = rasterBytesPerRow
        data = Data(count: rasterBytesPerRow * rasterHeight)
        try data.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: rasterWidth, height: rasterHeight, bitsPerComponent: 8,
                bytesPerRow: rasterBytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { throw PDFImageGlyphEditError.unreadableSource }
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: rasterScale, y: rasterScale)
            context.translateBy(x: -pageBounds.minX, y: -pageBounds.minY)
            context.drawPDFPage(page)
        }
    }

    func measureInk(in rect: CGRect) throws -> CGRect? {
        try measureInkMetrics(in: rect)?.bounds
    }

    func verticalProjectionValley(from startX: CGFloat, to endX: CGFloat, in band: CGRect) -> CGFloat {
        let lower = min(startX, endX)
        let upper = max(startX, endX)
        let pixels = clampedPixelRect(CGRect(
            x: lower, y: band.minY, width: max(0.01, upper - lower), height: band.height
        ))
        guard pixels.width > 0, pixels.height > 0 else { return (startX + endX) / 2 }
        let middle = (startX + endX) / 2
        var bestColumn = pixels.minX
        var bestDarkCount = Int.max
        var bestDistance = CGFloat.greatestFiniteMagnitude
        data.withUnsafeBytes { raw in
            for column in pixels.minX..<pixels.maxX {
                var darkCount = 0
                for row in pixels.minY..<pixels.maxY where isDark(raw, column, row) {
                    darkCount += 1
                }
                let x = bounds.minX + (CGFloat(column) + 0.5) / scale
                let distance = abs(x - middle)
                if darkCount < bestDarkCount || (darkCount == bestDarkCount && distance < bestDistance) {
                    bestColumn = column
                    bestDarkCount = darkCount
                    bestDistance = distance
                }
            }
        }
        return bounds.minX + (CGFloat(bestColumn) + 0.5) / scale
    }

    func measureInkMetrics(in rect: CGRect) throws -> InkMeasurement? {
        let pixelRect = clampedPixelRect(rect)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return nil }
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var darkPixels = 0
        data.withUnsafeBytes { raw in
            for row in pixelRect.minY..<pixelRect.maxY {
                for column in pixelRect.minX..<pixelRect.maxX where isDark(raw, column, row) {
                    darkPixels += 1
                    minX = min(minX, column); maxX = max(maxX, column)
                    minY = min(minY, row); maxY = max(maxY, row)
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        let inkBounds = CGRect(
            x: bounds.minX + CGFloat(minX) / scale,
            y: bounds.minY + CGFloat(height - maxY - 1) / scale,
            width: CGFloat(maxX - minX + 1) / scale,
            height: CGFloat(maxY - minY + 1) / scale
        )
        return InkMeasurement(bounds: inkBounds, darkPixels: darkPixels)
    }

    func assess(cell: CGRect, ink: CGRect) throws -> Assessment {
        // Real OCR cells are commonly adjacent with no gap. Expanding a cell samples
        // the neighbouring digit and turns a white page into a false background error.
        // The caller already clips at adjacent-character centre boundaries.
        let expanded = clampedPixelRect(cell)
        let inner = clampedPixelRect(ink.insetBy(dx: -0.5, dy: -0.5))
        var background = 0, backgroundNonWhite = 0
        var rowsSpanCell = false
        var columns = [Int](repeating: 0, count: max(0, expanded.width))
        data.withUnsafeBytes { raw in
            for row in expanded.minY..<expanded.maxY {
                var rowMin = Int.max, rowMax = Int.min
                for column in expanded.minX..<expanded.maxX {
                    let dark = isDark(raw, column, row)
                    if dark {
                        rowMin = min(rowMin, column); rowMax = max(rowMax, column)
                        columns[column - expanded.minX] += 1
                    }
                    if !inner.contains(x: column, y: row) {
                        background += 1
                        if !isWhite(raw, column, row) { backgroundNonWhite += 1 }
                    }
                }
                if rowMin <= expanded.minX + 1, rowMax >= expanded.maxX - 2 {
                    rowsSpanCell = true
                }
            }
        }
        let columnsSpanCell = columns.contains { count in
            count >= max(3, expanded.height - 2)
        }
        let white = background == 0 || Double(backgroundNonWhite) / Double(background) < 0.025
        let hasRule = rowsSpanCell || columnsSpanCell
        return Assessment(whiteBackground: white, hasRuleOrNeighbor: hasRule)
    }

    func image(cropping rect: CGRect) -> NSImage? {
        let pixel = clampedPixelRect(rect)
        guard pixel.width > 0, pixel.height > 0 else { return nil }
        guard let provider = CGDataProvider(data: data as CFData),
              let full = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ), let crop = full.cropping(to: CGRect(x: pixel.minX, y: pixel.minY,
                                                     width: pixel.width, height: pixel.height)) else { return nil }
        return NSImage(cgImage: crop, size: NSSize(width: pixel.width, height: pixel.height))
    }

    private struct PixelRect {
        let minX: Int, minY: Int, maxX: Int, maxY: Int
        var width: Int { maxX - minX }
        var height: Int { maxY - minY }
        func contains(x: Int, y: Int) -> Bool { x >= minX && x < maxX && y >= minY && y < maxY }
    }

    private func clampedPixelRect(_ rect: CGRect) -> PixelRect {
        let minX = max(0, min(width, Int(floor((rect.minX - bounds.minX) * scale))))
        let maxX = max(0, min(width, Int(ceil((rect.maxX - bounds.minX) * scale))))
        let minY = max(0, min(height, height - Int(ceil((rect.maxY - bounds.minY) * scale))))
        let maxY = max(0, min(height, height - Int(floor((rect.minY - bounds.minY) * scale))))
        return PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    private func isDark(_ bytes: UnsafeRawBufferPointer, _ x: Int, _ y: Int) -> Bool {
        let offset = y * bytesPerRow + x * 4
        return bytes[offset] < 235 || bytes[offset + 1] < 235 || bytes[offset + 2] < 235
    }

    private func isWhite(_ bytes: UnsafeRawBufferPointer, _ x: Int, _ y: Int) -> Bool {
        let offset = y * bytesPerRow + x * 4
        return bytes[offset] >= 248 && bytes[offset + 1] >= 248 && bytes[offset + 2] >= 248
    }
}
