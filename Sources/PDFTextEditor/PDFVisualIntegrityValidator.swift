import AppKit
import CoreGraphics
import PDFKit

/// 構造検証では検出できない、対象外の罫線・背景・文字の変化を保存確定前に検出。
/// 同じCoreGraphicsレンダラーで比較し、表示倍率/ビューのキャッシュに依存させない。
enum PDFVisualIntegrityValidator {
    static func verifyImageGlyphs(
        sourceURL: URL, outputURL: URL, edits: [PDFImageGlyphEdit]
    ) throws {
        guard let source = CGPDFDocument(sourceURL as CFURL),
              let output = CGPDFDocument(outputURL as CFURL),
              source.numberOfPages == output.numberOfPages,
              let sourceDocument = PDFDocument(url: sourceURL),
              let outputDocument = PDFDocument(url: outputURL),
              sourceDocument.pageCount == outputDocument.pageCount else {
            throw PDFImageGlyphEditError.cannotSave
        }
        for index in 0..<sourceDocument.pageCount {
            guard let beforePage = sourceDocument.page(at: index),
                  let afterPage = outputDocument.page(at: index),
                  beforePage.bounds(for: .mediaBox) == afterPage.bounds(for: .mediaBox),
                  beforePage.bounds(for: .cropBox) == afterPage.bounds(for: .cropBox),
                  beforePage.rotation == afterPage.rotation,
                  beforePage.annotations.count == afterPage.annotations.count,
                  let before = source.page(at: index + 1),
                  let after = output.page(at: index + 1) else {
                throw PDFImageGlyphEditError.cannotSave
            }
            let allowed = edits.filter { $0.pageIndex == index }.flatMap(\.allowedBounds)
            try compare(before, after, allowing: allowed, requestedScale: 300.0 / 72.0,
                        strictOutsideDifference: true)
        }
        for edit in edits {
            guard let page = outputDocument.page(at: edit.pageIndex) else {
                throw PDFImageGlyphEditError.cannotSave
            }
            let text = page.string ?? ""
            // The same old date may legitimately remain at another explicitly unselected
            // rectangle. Verify the new searchable value here; target-local replacement is
            // guaranteed by the character-bound OCR rewrite in PDFImageGlyphWriter.
            guard text.contains(edit.replacementText) else {
                throw PDFImageGlyphEditError.cannotSave
            }
        }
    }

    static func verify(
        sourceURL: URL, outputURL: URL, edits: [ReplacementEdit], markups: [PDFMarkupEdit] = []
    ) throws {
        guard let source = CGPDFDocument(sourceURL as CFURL),
              let output = CGPDFDocument(outputURL as CFURL),
              source.numberOfPages == output.numberOfPages else {
            throw PDFExportError.unreadableSource
        }
        for number in 1...source.numberOfPages {
            guard let before = source.page(at: number), let after = output.page(at: number) else {
                throw PDFExportError.unreadableSource
            }
            let pageEdits = edits.filter { $0.pageIndex == number - 1 }
            let pageMarkups = markups.filter { $0.pageIndex == number - 1 }
            let allowed = pageEdits.map { edit in
                let sourceInk = edit.sourceGlyphBounds.reduce(edit.bounds) { $0.union($1) }
                let ink = PDFTextRenderer.renderedInkBounds(for: edit).reduce(sourceInk) { $0.union($1) }
                // reconstructedの行再配置は、元の後続文字があった領域と移動先の
                // 両方が意図した変更範囲。短縮して左へ詰める場合も元領域を許可する。
                let allowedInk = edit.storage.needsForeground
                    ? ink.union(PDFTextRenderer.affectedBounds(for: edit))
                    : (edit.storage.isInternal ? ink : ink.union(edit.annotationBounds))
                return allowedInk
                    .insetBy(dx: -1, dy: -1)
            } + pageMarkups.map { $0.bounds.insetBy(dx: -2, dy: -2) }
            try compare(before, after, allowing: allowed)
        }
    }

    private static func compare(
        _ before: CGPDFPage,
        _ after: CGPDFPage,
        allowing regions: [CGRect],
        requestedScale: CGFloat? = nil,
        strictOutsideDifference: Bool = false
    ) throws {
        let bounds = before.getBoxRect(.mediaBox)
        guard bounds == after.getBoxRect(.mediaBox), bounds.width > 0, bounds.height > 0 else {
            throw PDFInternalTextEditError.failed("保存後のページ寸法が変わりました。")
        }
        // 各ページ最大約16MB、長辺2048px。巨大図面でもメモリを有限に保つ。
        let scale = requestedScale ?? min(2, 2048 / max(bounds.width, bounds.height))
        let width = max(1, Int(ceil(bounds.width * scale)))
        let height = max(1, Int(ceil(bounds.height * scale)))
        let maximumPixels = 12_000_000
        guard width <= maximumPixels / max(1, height) else {
            // A strict 300-dpi comparison must not silently downsample, but very large
            // drawings must also not allocate an unbounded pair of RGBA bitmaps.
            throw PDFInternalTextEditError.failed("ページが大きすぎるため安全に画素検証できません。")
        }
        let stride = width * 4
        func raster(_ page: CGPDFPage) throws -> Data {
            var bytes = Data(count: stride * height)
            try bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { throw PDFExportError.cannotCreateContext }
                context.setFillColor(NSColor.white.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -bounds.minX, y: -bounds.minY)
                context.drawPDFPage(page)
            }
            return bytes
        }
        let source = try raster(before)
        let output = try raster(after)
        var changed = 0
        var compared = 0
        source.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) in
            output.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) in
                for y in 0..<height {
                    for x in 0..<width {
                        // bitmapの先頭行は上端、PDFの原点は下端。
                        let point = CGPoint(x: bounds.minX + (CGFloat(x) + 0.5) / scale,
                                            y: bounds.minY + (CGFloat(height - y) - 0.5) / scale)
                        // A fractional PDF edge can affect a pixel whose centre is
                        // just outside the rectangle. Allow only pixels intersecting
                        // the actual edit, including this half-pixel raster fringe.
                        let fringe = strictOutsideDifference ? 0.5 / scale : 0
                        if regions.contains(where: {
                            $0.insetBy(dx: -fringe, dy: -fringe).contains(point)
                        }) { continue }
                        compared += 1
                        let offset = y * stride + x * 4
                        let differs = (0..<3).contains { channel in
                            let delta = abs(Int(lhs[offset + channel]) - Int(rhs[offset + channel]))
                            return strictOutsideDifference ? delta != 0 : delta > 12
                        }
                        if differs {
                            changed += 1
                        }
                    }
                }
            }
        }
        // 画像字形writerは元streamを再エンコードしないので範囲外差分を許容しない。
        // 通常編集は従来どおり、再エンコードに伴うごく小さい差だけ許容する。
        let limit = strictOutsideDifference ? 0 : max(3, Int(Double(compared) * 0.0001))
        guard changed <= limit else {
            throw PDFInternalTextEditError.failed("変更箇所以外の見た目を保てなかったため保存を中止しました。")
        }
    }
}
