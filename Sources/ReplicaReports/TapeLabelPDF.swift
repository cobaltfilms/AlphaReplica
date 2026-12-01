import Foundation
import AppKit
import CoreImage
import ReplicaEngine

/// A case insert for one tape: the label in big type, a Code 128 barcode of it,
/// what is on it, sizes, dates. A6, so it prints on any printer and folds into a case.
public enum TapeLabelPDF {
    public struct Content: Sendable {
        public var tape: String
        public var generation: Int?
        public var written: Date
        public var units: [(name: String, bytes: UInt64)]
        public var fileCount: Int
        public var location: String
        public init(tape: String, generation: Int?, written: Date, units: [(name: String, bytes: UInt64)], fileCount: Int, location: String = "") {
            self.tape = tape; self.generation = generation; self.written = written; self.units = units
            self.fileCount = fileCount; self.location = location
        }
    }

    static let page = CGRect(x: 0, y: 0, width: 297.64, height: 419.53)   // A6 portrait

    public static func render(_ c: Content, to url: URL) throws {
        var box = page
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextTitle as String: c.tape] as CFDictionary) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.beginPDFPage(nil)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        ctx.translateBy(x: 0, y: page.height); ctx.scaleBy(x: 1, y: -1)
        let m: CGFloat = 22
        let w = page.width - 2 * m
        func draw(_ s: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor = .black, x: CGFloat = m, width: CGFloat? = nil, align: NSTextAlignment = .left) -> CGFloat {
            let ps = NSMutableParagraphStyle(); ps.alignment = align; ps.lineBreakMode = .byTruncatingMiddle
            let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: ps])
            let h = ceil(font.ascender - font.descender + font.leading)
            a.draw(with: CGRect(x: x, y: y, width: width ?? w, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return h
        }
        var y = m
        y += draw("LTO\(c.generation.map { "-\($0)" } ?? "") · LTFS", y, .systemFont(ofSize: 7, weight: .semibold), .darkGray)
        y += draw(c.tape, y + 2, .monospacedSystemFont(ofSize: 22, weight: .bold)) + 6
        if let bar = barcode(c.tape) {
            let r = CGRect(x: m, y: y, width: w, height: 44)
            ctx.saveGState(); ctx.interpolationQuality = .none
            NSImage(cgImage: bar, size: r.size).draw(in: r)
            ctx.restoreGState()
            y += 52
        }
        NSColor.black.setFill(); NSBezierPath(rect: CGRect(x: m, y: y, width: w, height: 1)).fill()
        y += 8
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let total = c.units.reduce(UInt64(0)) { $0 + $1.bytes }
        y += draw("Written \(df.string(from: c.written)) · \(c.fileCount) files · \(ByteCount.format(total))", y, .systemFont(ofSize: 8), .darkGray) + 6
        for u in c.units.prefix(22) {
            _ = draw(u.name, y, .systemFont(ofSize: 9, weight: .medium), width: w - 70)
            y += draw(ByteCount.format(u.bytes), y, .monospacedSystemFont(ofSize: 8, weight: .regular), .darkGray, x: m + w - 70, width: 70, align: .right) + 2
        }
        if c.units.count > 22 { y += draw("… and \(c.units.count - 22) more", y, .systemFont(ofSize: 8), .darkGray) }
        if !c.location.isEmpty { _ = draw("Location: \(c.location)", page.height - m - 24, .systemFont(ofSize: 8), .darkGray) }
        _ = draw("AlphaReplica · catalogue AlphaReplica/\(c.tape).jsonl on the tape", page.height - m - 12, .systemFont(ofSize: 6.5), .gray)
        NSGraphicsContext.current = nil
        ctx.endPDFPage()
        ctx.closePDF()
    }

    static func barcode(_ text: String) -> CGImage? {
        guard let f = CIFilter(name: "CICode128BarcodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue(0, forKey: "inputQuietSpace")
        guard let img = f.outputImage else { return nil }
        return CIContext().createCGImage(img, from: img.extent)
    }
}
