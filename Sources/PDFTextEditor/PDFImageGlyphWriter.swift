import Foundation
import PDFKit

enum PDFImageGlyphWriter {
    private static let marker = "/PDFTextEditorImageGlyphLayer 1"

    static func render(sourceURL: URL, edits: [PDFImageGlyphEdit]) throws -> Data {
        let sourceData: Data
        do { sourceData = try Data(contentsOf: sourceURL) }
        catch { throw PDFImageGlyphEditError.unreadableSource }
        return try render(sourceData: sourceData, edits: edits)
    }

    static func render(sourceData: Data, edits: [PDFImageGlyphEdit]) throws -> Data {
        guard !edits.isEmpty else { return sourceData }
        guard !String(decoding: sourceData, as: UTF8.self).contains(marker) else {
            // An edited page must never become the source image for another edit.
            throw PDFImageGlyphEditError.unsupportedPageStructure
        }
        let baseData: Data
        if PDFOCRLayerWriter.hasLayer(in: sourceData) {
            baseData = try PDFOCRLayerWriter.removingLayer(
                from: sourceData, pageIndexes: Set(edits.map(\.pageIndex))
            )
        } else {
            baseData = sourceData
        }
        let pdf: PDFObjectEditor
        do { pdf = try PDFObjectEditor(data: baseData) }
        catch { throw PDFImageGlyphEditError.unsupportedPageStructure }
        let pages = pdf.pageObjects()
        var objects: [Int: String] = [:]
        var next = pdf.nextObjectNumber
        for (pageIndex, pageEdits) in Dictionary(grouping: edits, by: \.pageIndex).sorted(by: { $0.key < $1.key }) {
            guard pages.indices.contains(pageIndex) else { throw PDFImageGlyphEditError.invalidPage }
            let page = pages[pageIndex]
            for left in pageEdits.indices {
                for right in pageEdits.indices where right > left {
                    guard !pageEdits[left].targetBounds.intersects(pageEdits[right].targetBounds) else {
                        throw PDFImageGlyphEditError.incompatibleEdits
                    }
                }
            }
            guard !page.dictionary.contains("PDFTextEditorImageGlyphLayer"),
                  let contents = pdf.value(named: "Contents", in: page.dictionary),
                  hasOnlyIndirectContentStreams(contents, pdf: pdf) else {
                throw PDFImageGlyphEditError.unsupportedPageStructure
            }
            for edit in pageEdits {
                guard try hasImageResource(named: edit.imageResourceName, page: page.dictionary, pdf: pdf) else {
                    throw PDFImageGlyphEditError.unsupportedPageStructure
                }
            }
            let streamNumber = next; next += 1
            let commands = pageEdits.flatMap { edit in edit.operations.map { (edit, $0) } }.map { edit, operation -> String in
                let clear = operation.clearBounds
                let source = operation.source.inkBounds
                let scale = operation.scale
                let destination = operation.destinationBounds
                let drawnDestination = destination.insetBy(dx: 0.25, dy: 0.25)
                let tx = drawnDestination.minX - source.minX * scale
                let ty = drawnDestination.minY - source.minY * scale
                let transform = edit.imageTransform
                return "q\n1 1 1 rg\n\(rect(clear)) re f\nQ\n"
                    + "q\n\(rect(destination)) re W n\n"
                    + "\(matrix(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty))) cm\n"
                    + "\(matrix(transform)) cm\n/\(edit.imageResourceName) Do\nQ"
            }.joined(separator: "\n")
            objects[streamNumber] = stream("q\n\(commands)\nQ\n")
            let existing: String
            if contents.hasPrefix("["), contents.hasSuffix("]") {
                existing = String(contents.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                existing = contents
            }
            var replacement = pdf.settingValue(
                named: "Contents", in: page.dictionary,
                with: "[\(existing) \(streamNumber) 0 R]"
            )
            guard let closing = replacement.range(of: ">>", options: .backwards) else {
                throw PDFImageGlyphEditError.cannotSave
            }
            replacement.insert(contentsOf: " \(marker) ", at: closing.lowerBound)
            objects[page.number] = replacement
        }
        let visualData: Data
        do { visualData = try pdf.appending(objects: objects) }
        catch { throw PDFImageGlyphEditError.cannotSave }
        let linesByPage = try updatedOCRLines(edits: edits)
        do { return try PDFOCRLayerWriter.add(linesByPage: linesByPage, to: visualData) }
        catch { throw PDFImageGlyphEditError.cannotSave }
    }

    static func write(
        sourceURL: URL,
        edits: [PDFImageGlyphEdit],
        to outputURL: URL,
        verifyVisualOCR: Bool = true
    ) throws {
        guard sourceURL.standardizedFileURL.resolvingSymlinksInPath()
            != outputURL.standardizedFileURL.resolvingSymlinksInPath() else {
            throw PDFImageGlyphEditError.sourceOverwriteDenied
        }
        let data = try render(sourceURL: sourceURL, edits: edits)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-image-glyph-verify-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do { try data.write(to: temporary, options: .atomic) }
        catch { throw PDFImageGlyphEditError.cannotSave }
        try PDFVisualIntegrityValidator.verifyImageGlyphs(
            sourceURL: sourceURL, outputURL: temporary, edits: edits
        )
        if verifyVisualOCR {
            try verifyRenderedText(at: temporary, edits: edits)
        }
        do { try data.write(to: outputURL, options: .atomic) }
        catch { throw PDFImageGlyphEditError.cannotSave }
    }

    private static func verifyRenderedText(at url: URL, edits: [PDFImageGlyphEdit]) throws {
        guard let document = PDFDocument(url: url) else {
            throw PDFImageGlyphEditError.visualVerificationFailed
        }
        var linesByPage: [Int: [PDFOCRLine]] = [:]
        for pageIndex in Set(edits.map(\.pageIndex)).sorted() {
            guard let page = document.page(at: pageIndex) else {
                throw PDFImageGlyphEditError.visualVerificationFailed
            }
            do {
                linesByPage[pageIndex] = try withExtendedLifetime(document) {
                    try PDFOCREngine.recognizePage(
                        page: page, pageIndex: pageIndex, languages: ["ja-JP", "en-US"]
                    )
                }
            } catch {
                throw PDFImageGlyphEditError.visualVerificationFailed
            }
        }
        for edit in edits {
            guard let page = document.page(at: edit.pageIndex),
                  let lines = linesByPage[edit.pageIndex],
                  renderedTextMatches(
                    edit: edit, lines: lines, mediaBox: page.bounds(for: .mediaBox)
                  ) else {
                throw PDFImageGlyphEditError.visualVerificationFailed
            }
        }
    }

    private static func renderedTextMatches(
        edit: PDFImageGlyphEdit, lines: [PDFOCRLine], mediaBox: CGRect
    ) -> Bool {
        let wanted = Array(edit.replacementText)
        for line in lines where line.confidence >= 0.75 {
            let characters = Array(line.text)
            guard wanted.count <= characters.count else { continue }
            for start in 0...(characters.count - wanted.count)
                where Array(characters[start..<(start + wanted.count)]) == wanted {
                let bounds: CGRect
                if let boxes = line.characterBoxes, boxes.count == characters.count {
                    bounds = boxes[start..<(start + wanted.count)].map { box in
                        CGRect(
                            x: mediaBox.minX + box.bounds.minX * mediaBox.width,
                            y: mediaBox.minY + box.bounds.minY * mediaBox.height,
                            width: box.bounds.width * mediaBox.width,
                            height: box.bounds.height * mediaBox.height
                        )
                    }.reduce(CGRect.null) { $0.union($1) }
                } else {
                    bounds = CGRect(
                        x: mediaBox.minX + line.bounds.minX * mediaBox.width,
                        y: mediaBox.minY + line.bounds.minY * mediaBox.height,
                        width: line.bounds.width * mediaBox.width,
                        height: line.bounds.height * mediaBox.height
                    )
                }
                let tolerance = edit.targetBounds.insetBy(dx: -2, dy: -2)
                if tolerance.contains(CGPoint(x: bounds.midX, y: bounds.midY))
                    || bounds.contains(CGPoint(x: edit.targetBounds.midX, y: edit.targetBounds.midY)) {
                    return true
                }
            }
        }
        return false
    }

    private static func hasImageResource(
        named name: String, page: String, pdf: PDFObjectEditor
    ) throws -> Bool {
        guard let resourcesValue = pdf.value(named: "Resources", in: page)
                ?? pdf.inheritedValue(named: "Resources", in: page),
              let resources = pdf.dictionaryValue(resourcesValue),
              let xObjectsValue = pdf.value(named: "XObject", in: resources),
              let xObjects = pdf.dictionaryValue(xObjectsValue),
              let imageValue = pdf.value(named: name, in: xObjects),
              let imageNumber = pdf.referenceNumber(in: imageValue),
              let imageDictionary = pdf.dictionary(for: imageNumber) else { return false }
        return pdf.value(named: "Subtype", in: imageDictionary) == "/Image"
    }

    private static func hasOnlyIndirectContentStreams(_ value: String, pdf: PDFObjectEditor) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if pdf.referenceNumber(in: trimmed) != nil { return true }
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return false }
        let body = trimmed.dropFirst().dropLast()
        let withoutReferences = body.replacingOccurrences(
            of: "\\d+\\s+0\\s+R", with: "", options: .regularExpression
        )
        return !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && withoutReferences.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func updatedOCRLines(edits: [PDFImageGlyphEdit]) throws -> [Int: [PDFOCRLine]] {
        var result: [Int: [PDFOCRLine]] = [:]
        for (pageIndex, pageEdits) in Dictionary(grouping: edits, by: \.pageIndex) {
            guard let seed = pageEdits.first else { continue }
            var lines = seed.originalOCRLines
            for edit in pageEdits {
                var matched = false
                for index in lines.indices {
                    guard var boxes = lines[index].characterBoxes,
                          boxes.count == lines[index].text.count else { continue }
                    let wanted = edit.targetCharacterBounds
                    guard wanted.count == edit.targetText.count else { continue }
                    guard boxes.count >= wanted.count else { continue }
                    for start in 0...(boxes.count - wanted.count) {
                        let candidate = Array(boxes[start..<(start + wanted.count)])
                        guard candidate.map(\.text).joined() == edit.targetText,
                              zip(candidate, wanted).allSatisfy({ nearlyEqual($0.bounds, $1) }) else { continue }
                        let replacements = Array(edit.replacementText)
                        for offset in replacements.indices {
                            boxes[start + offset] = PDFOCRCharacterBox(
                                text: String(replacements[offset]), bounds: boxes[start + offset].bounds
                            )
                        }
                        let line = lines[index]
                        lines[index] = PDFOCRLine(
                            pageIndex: line.pageIndex,
                            text: boxes.map(\.text).joined(),
                            confidence: line.confidence,
                            bounds: line.bounds,
                            fontPostScriptName: line.fontPostScriptName,
                            fontSize: line.fontSize,
                            characterBoxes: boxes
                        )
                        matched = true
                        break
                    }
                    if matched { break }
                }
                guard matched else { throw PDFImageGlyphEditError.impreciseOCR }
            }
            result[pageIndex] = lines
        }
        return result
    }

    private static func nearlyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 0.002 && abs(lhs.minY - rhs.minY) < 0.002
            && abs(lhs.width - rhs.width) < 0.002 && abs(lhs.height - rhs.height) < 0.002
    }

    private static func rect(_ value: CGRect) -> String {
        "\(number(value.minX)) \(number(value.minY)) \(number(value.width)) \(number(value.height))"
    }

    private static func matrix(_ value: CGAffineTransform) -> String {
        [value.a, value.b, value.c, value.d, value.tx, value.ty].map(number).joined(separator: " ")
    }

    private static func stream(_ value: String) -> String {
        "<< /Length \(value.utf8.count) /PDFTextEditorImageGlyphStream 1 >>\nstream\n\(value)endstream"
    }

    private static func number(_ value: CGFloat) -> String {
        String(format: "%.5f", Double(value))
    }
}
