import Foundation
import AppKit
import CoreText

/// The copy certificate as a printable A4 PDF: verdict first, then
/// destinations, then every file with its checksums. Light paper, the suite's
/// display serif for the title only, monospaced figures for anything compared
/// digit by digit.
public enum CertificatePDF {
    static let page = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
    static let margin: CGFloat = 40
    static var width: CGFloat { page.width - 2 * margin }

    static let ink = NSColor(srgbRed: 0.106, green: 0.106, blue: 0.106, alpha: 1)
    static let ink2 = NSColor(srgbRed: 0.37, green: 0.37, blue: 0.37, alpha: 1)
    static let rule = NSColor(srgbRed: 0.85, green: 0.843, blue: 0.824, alpha: 1)
    static let okFill = NSColor(srgbRed: 0.906, green: 0.957, blue: 0.918, alpha: 1)
    static let okInk = NSColor(srgbRed: 0.075, green: 0.412, blue: 0.18, alpha: 1)
    static let badFill = NSColor(srgbRed: 0.992, green: 0.914, blue: 0.906, alpha: 1)
    static let badInk = NSColor(srgbRed: 0.69, green: 0.13, blue: 0.1, alpha: 1)

    static func ui(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size, weight: weight) }
    static func display(_ size: CGFloat) -> NSFont {
        for name in ["Didot", "Bodoni 72", "Georgia"] { if let f = NSFont(name: name, size: size) { return f } }
        return .systemFont(ofSize: size, weight: .semibold)
    }

    public static func render(_ c: Certificate, to url: URL) throws {
        // Pass 1 counts pages, pass 2 draws with "page n of N".
        let total = Layout(cert: c, ctx: nil, totalPages: 0).run()
        var box = page
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, [
            kCGPDFContextTitle as String: "Copy certificate — \(c.card)",
            kCGPDFContextCreator as String: c.tool,
            kCGPDFContextAuthor as String: c.operatorName,
        ] as CFDictionary) else { throw CocoaError(.fileWriteUnknown) }
        _ = Layout(cert: c, ctx: ctx, totalPages: total).run()
        ctx.closePDF()
    }

    /// Top-down layout with automatic page breaks. With `ctx == nil` it only measures.
    final class Layout {
        let c: Certificate
        let ctx: CGContext?
        let totalPages: Int
        var y: CGFloat = 0
        var pageNo = 0
        let bottom: CGFloat = page.height - margin - 22

        init(cert: Certificate, ctx: CGContext?, totalPages: Int) { self.c = cert; self.ctx = ctx; self.totalPages = totalPages }

        func run() -> Int {
            newPage()
            header()
            facts()
            verdict()
            destinations()
            notes()
            filesTable()
            if !c.clips.isEmpty { pictureReport() }
            endPage()
            return pageNo
        }

        // MARK: pages

        func newPage() {
            if pageNo > 0 { endPage() }
            pageNo += 1
            y = margin
            if let ctx {
                ctx.beginPDFPage(nil)
                let g = NSGraphicsContext(cgContext: ctx, flipped: true)
                NSGraphicsContext.current = g
                ctx.translateBy(x: 0, y: page.height)
                ctx.scaleBy(x: 1, y: -1)
            }
        }

        func endPage() {
            guard pageNo > 0, let ctx else { return }
            let foot = "\(c.tool) · job \(c.jobID) · \(c.host)"
            text(foot, at: CGPoint(x: margin, y: page.height - margin - 8), font: ui(7), color: ink2, width: width - 80)
            text("Page \(pageNo) of \(max(totalPages, pageNo))", at: CGPoint(x: page.width - margin - 80, y: page.height - margin - 8),
                 font: ui(7), color: ink2, width: 80, align: .right)
            NSGraphicsContext.current = nil
            ctx.endPDFPage()
        }

        func need(_ h: CGFloat) { if y + h > bottom { newPage() } }

        // MARK: primitives

        enum Wrap { case words, chars, truncateMiddle }

        func attributed(_ s: String, font: NSFont, color: NSColor, align: NSTextAlignment, kern: CGFloat, wrap: Wrap) -> NSAttributedString {
            let ps = NSMutableParagraphStyle()
            ps.alignment = align
            ps.lineBreakMode = wrap == .words ? .byWordWrapping : wrap == .chars ? .byCharWrapping : .byTruncatingMiddle
            return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: ps, .kern: kern])
        }

        /// Height the text will take, without drawing anything.
        func measure(_ s: String, font: NSFont, width w: CGFloat, wrap: Wrap = .words) -> CGFloat {
            if wrap == .truncateMiddle { return ceil(font.ascender - font.descender + font.leading) }
            // CoreText's framesetter honours character wrapping; NSString's boundingRect does not.
            let a = attributed(s, font: font, color: ink, align: .left, kern: 0, wrap: wrap)
            let fs = CTFramesetterCreateWithAttributedString(a as CFAttributedString)
            let size = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: 0, length: 0), nil,
                                                                    CGSize(width: w, height: .greatestFiniteMagnitude), nil)
            return ceil(size.height)
        }

        /// Draw (when rendering) and return the height used.
        @discardableResult
        func text(_ s: String, at p: CGPoint, font: NSFont, color: NSColor = ink, width w: CGFloat, align: NSTextAlignment = .left,
                  kern: CGFloat = 0, wrap: Wrap = .words) -> CGFloat {
            let h = measure(s, font: font, width: w, wrap: wrap)
            if ctx != nil {
                let a = attributed(s, font: font, color: color, align: align, kern: kern, wrap: wrap)
                let opts: NSString.DrawingOptions = wrap == .truncateMiddle
                    ? [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine] : [.usesLineFragmentOrigin, .usesFontLeading]
                a.draw(with: CGRect(x: p.x, y: p.y, width: w, height: wrap == .truncateMiddle ? h : h + 4), options: opts)
            }
            return h
        }

        func fill(_ r: CGRect, _ color: NSColor, radius: CGFloat = 0) {
            guard ctx != nil else { return }
            color.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        }

        func stroke(_ r: CGRect, _ color: NSColor, radius: CGFloat = 0) {
            guard ctx != nil else { return }
            color.setStroke()
            let p = NSBezierPath(roundedRect: r.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
            p.lineWidth = 0.5
            p.stroke()
        }

        func hline(_ yy: CGFloat, _ color: NSColor = rule, _ w: CGFloat = 0.5) {
            fill(CGRect(x: margin, y: yy, width: width, height: w), color)
        }

        func label(_ s: String, at p: CGPoint, width w: CGFloat) {
            text(s.uppercased(), at: p, font: ui(6.5, .semibold), color: ink2, width: w, kern: 0.8)
        }

        // MARK: sections

        func header() {
            label("Copy certificate · report \(c.reportNumber)", at: CGPoint(x: margin, y: y), width: width / 2)
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"; df.locale = Locale(identifier: "en_US_POSIX")
            text(df.string(from: c.finished), at: CGPoint(x: margin + width / 2, y: y - 1), font: mono(8), width: width / 2, align: .right)
            y += 14
            let title = [c.project, c.shootDay, c.card].filter { !$0.isEmpty }.joined(separator: " · ")
            y += text(title, at: CGPoint(x: margin, y: y), font: display(22), width: width) + 8
            hline(y, ink, 1.5)
            y += 12
        }

        func facts() {
            let size = ByteCount.format(c.byteCount)
            let rate = ByteCount.format(UInt64(c.throughput)) + "/s"
            let items: [(String, String)] = [
                ("Source", c.source), ("Media", c.format.isEmpty ? c.media : c.format),
                ("Files", "\(c.fileCount)"), ("Size", size),
                ("Checksums", c.algorithms.joined(separator: " + ")), ("Verification", (c.verification.hasPrefix("Size") ? "Size only"
                                    : c.verification.hasPrefix("Provider") ? "Provider checksum (\(c.upload?.checkedWith ?? "?"))"
                                    : "Read-back") + (c.rereadSource ? " + source re-read" : "")),
                ("Operator", c.operatorName.isEmpty ? "—" : c.operatorName), ("Duration", String(format: "%.0f s · %@", c.seconds, rate)),
            ] + (c.transcode.map { t in
                [("Encoded", "ARRIRAW → HDE · \(ByteCount.format(t.sourceBytes)) → \(ByteCount.format(c.byteCount))"), ("Transcoder", t.transcoder)]
            } ?? [])
            let cols = 4
            let cw = width / CGFloat(cols)
            let rowH: CGFloat = 30
            let rows = (items.count + cols - 1) / cols
            need(CGFloat(rows) * rowH + 10)
            stroke(CGRect(x: margin, y: y, width: width, height: CGFloat(rows) * rowH), rule, radius: 2)
            for (i, item) in items.enumerated() {
                let x = margin + CGFloat(i % cols) * cw
                let yy = y + CGFloat(i / cols) * rowH
                if i % cols > 0 { fill(CGRect(x: x, y: yy, width: 0.5, height: rowH), rule) }
                label(item.0, at: CGPoint(x: x + 7, y: yy + 5), width: cw - 14)
                text(item.1, at: CGPoint(x: x + 7, y: yy + 14), font: mono(7.5, .medium), width: cw - 14, wrap: .truncateMiddle)
            }
            if rows > 1 { for r in 1..<rows { fill(CGRect(x: margin, y: y + CGFloat(r) * rowH, width: width, height: 0.5), rule) } }
            y += CGFloat(rows) * rowH + 12
        }

        func verdict() {
            let sealedDests = c.destinations.filter { $0.state == "sealed" }
            let body: String
            let providerOK = c.providerVerified
            if c.sealed, let t = c.transcode {
                body = "The card's \(t.clips) ARRIRAW clip\(t.clips == 1 ? " was" : "s were") encoded once to HDE (lossless) by \(t.transcoder), which wrote \(c.destinations.count == 1 ? "the destination" : "all \(c.destinations.count) destinations") at the same time. All \(c.fileCount) files were read back and matched the checksums the transcoder computed as it wrote them (the card's other files: the checksums read from the card). Each destination carries an ASC MHL generation recording them. The ARRIRAW exists only on the card: keep it until the HDE has passed QC."
                    + (c.upload.map { $0.files > 0 ? " \($0.files) files (\(ByteCount.format($0.bytes))) were sent to the cloud and downloaded again to check them." : "" } ?? "")
            } else if c.sealed {
                body = "All \(c.fileCount) files were read back from \(c.destinations.count == 1 ? "the destination" : "all \(c.destinations.count) destinations") and matched the source checksums. Each destination carries an ASC MHL generation recording them."
                    + (c.upload.map { $0.files > 0 ? " \($0.files) files (\(ByteCount.format($0.bytes))) were sent to the cloud and downloaded again to check them." : "" } ?? "")
            } else if providerOK {
                body = "All \(c.fileCount) files matched the checksum the provider keeps (\(c.upload?.checkedWith ?? "?")), compared with the local copy. They were not downloaded again, so the cloud copy is verified by the provider, not sealed: no new ASC MHL generation was written there."
            } else if c.verification.hasPrefix("Size") {
                body = "Files were copied and checked by size only. No checksum was read back from the destinations, so this copy is not sealed."
            } else {
                body = "\(sealedDests.count) of \(c.destinations.count) destinations sealed. See the failures below before clearing the card."
            }
            let h = measure(body, font: ui(8.5), width: width - 110) + 16
            need(h + 10)
            let good = c.sealed || providerOK
            fill(CGRect(x: margin, y: y, width: width, height: h), good ? okFill : badFill, radius: 2)
            text(c.sealed ? "VERIFIED" : providerOK ? "CHECKSUM OK" : "NOT SEALED", at: CGPoint(x: margin + 10, y: y + 8), font: ui(10, .bold),
                 color: good ? okInk : badInk, width: 90, kern: 0.6)
            text(body, at: CGPoint(x: margin + 100, y: y + 8), font: ui(8.5), width: width - 110)
            y += h + 16
            cardHealth()
        }

        /// A failing card: said before anything else, so nobody formats it.
        func cardHealth() {
            guard let health = c.sourceHealth, health.verdict != .good else { return }
            let failing = health.verdict == .unreliable
            let body = (failing
                ? "Do not format or reuse this card. It returned different data for the same bytes, or could not be read: files that read differently twice were set aside, because no copy of them can be trusted. Keep the card until they are recovered."
                : "Reads needed retries or were very slow. Every file read the same when the card was read again in full, so the copies are good, but the card is wearing out: retire it.")
                + " " + health.findings.joined(separator: " ")
            let h = measure(body, font: ui(8.5), width: width - 130) + 16
            need(h + 10)
            fill(CGRect(x: margin, y: y, width: width, height: h), failing ? badFill : NSColor(calibratedRed: 1, green: 0.95, blue: 0.85, alpha: 1), radius: 2)
            text(failing ? "FAILING CARD" : "WORN CARD", at: CGPoint(x: margin + 10, y: y + 8), font: ui(10, .bold),
                 color: failing ? badInk : NSColor(calibratedRed: 0.6, green: 0.35, blue: 0, alpha: 1), width: 110, kern: 0.6)
            text(body, at: CGPoint(x: margin + 120, y: y + 8), font: ui(8.5), width: width - 130)
            y += h + 16
        }

        func destinations() {
            need(40)
            label("Destinations", at: CGPoint(x: margin, y: y), width: width)
            y += 12
            for d in c.destinations {
                var lines: [String] = []
                lines.append("\(d.filesVerified) of \(c.fileCount) verified" + (d.healed.isEmpty ? "" : " · \(d.healed.count) copied again after a read-back mismatch"))
                if let m = d.mhlFile { lines.append("MHL \(m)") }
                if let s = d.mhlSHA256 { lines.append("SHA-256 \(s)") }
                let pathH = measure(d.path, font: mono(8, .medium), width: width - 62, wrap: .chars)
                let h = pathH + CGFloat(4 + 10 * lines.count)
                need(h + 4)
                let state = d.state.uppercased()
                let color: NSColor = d.state == "sealed" || d.state == "verified" ? okInk : d.state == "copied" ? ink2 : badInk
                text(state, at: CGPoint(x: margin, y: y), font: ui(7.5, .bold), color: color, width: 60, kern: 0.5)
                text(d.path, at: CGPoint(x: margin + 62, y: y - 0.5), font: mono(8, .medium), width: width - 62, wrap: .chars)
                var yy = y + pathH + 2
                for l in lines { text(l, at: CGPoint(x: margin + 62, y: yy), font: mono(7), color: ink2, width: width - 62, wrap: .truncateMiddle); yy += 10 }
                y = yy + 4
                hline(y - 2)
                y += 4
            }
            y += 6
        }

        func notes() {
            let failures = c.destinations.enumerated().flatMap { (i, d) in d.failures.map { "Destination \(i + 1): \($0)" } }
            guard !failures.isEmpty || !c.warnings.isEmpty else { return }
            need(30)
            label("Failures and warnings", at: CGPoint(x: margin, y: y), width: width)
            y += 12
            for f in failures { need(12); y += text("✗ " + f, at: CGPoint(x: margin, y: y), font: mono(7), color: badInk, width: width, wrap: .chars) + 2 }
            for w in c.warnings { need(12); y += text("! " + w, at: CGPoint(x: margin, y: y), font: mono(7), color: ink2, width: width, wrap: .chars) + 2 }
            y += 10
        }

        /// One row per clip: three stills, then what a DIT and an editor check first.
        func pictureReport() {
            newPage()
            label("Picture report · \(c.clips.count) clip\(c.clips.count == 1 ? "" : "s")", at: CGPoint(x: margin, y: y), width: width)
            y += 10
            hline(y, ink, 0.75)
            y += 6
            let thumbW: CGFloat = 92, thumbH: CGFloat = 52, gap: CGFloat = 3
            let textX = margin + 3 * thumbW + 2 * gap + 10
            let textW = width - (textX - margin)
            for clip in c.clips {
                let rowH = thumbH + 8
                if y + rowH > bottom { newPage(); y += 2 }
                for i in 0..<3 {
                    let r = CGRect(x: margin + CGFloat(i) * (thumbW + gap), y: y, width: thumbW, height: thumbH)
                    if i < clip.thumbnails.count, let img = NSImage(data: clip.thumbnails[i]), ctx != nil {
                        fill(r, .black)
                        // Fit inside the 16:9 box, letterboxed.
                        let s = img.size
                        let k = min(r.width / max(s.width, 1), r.height / max(s.height, 1))
                        let fitted = CGRect(x: r.midX - s.width * k / 2, y: r.midY - s.height * k / 2, width: s.width * k, height: s.height * k)
                        img.draw(in: fitted, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
                    } else {
                        fill(r, NSColor(white: 0.93, alpha: 1))
                    }
                }
                text(clip.path, at: CGPoint(x: textX, y: y), font: mono(7.5, .semibold), width: textW, wrap: .truncateMiddle)
                let line1 = [clip.codec, clip.resolution, clip.fps.map { String(format: $0 == $0.rounded() ? "%.0f fps" : "%.3f fps", $0) }]
                    .compactMap { $0 }.joined(separator: " · ")
                let line2 = [clip.timecode.map { "TC \($0)" }, clip.durationTC.map { "dur \($0)" }, clip.frames.map { "\($0) fr" }]
                    .compactMap { $0 }.joined(separator: " · ")
                let file = c.files.first { $0.path == clip.path }
                let size = file?.sourceSize.map { "\(ByteCount.format($0)) source · \(ByteCount.format(clip.size)) HDE" } ?? ByteCount.format(clip.size)
                let line3 = [size, clip.audioChannels.map { "\($0) audio ch" }, file?.hashes[c.algorithms.first ?? "xxh128"]]
                    .compactMap { $0 }.joined(separator: " · ")
                if line1.isEmpty {
                    // Nothing could read it: say what to install, in full.
                    text(clip.note ?? "—", at: CGPoint(x: textX, y: y + 12), font: ui(7), color: ink2, width: textW, wrap: .words)
                } else {
                    text(line1, at: CGPoint(x: textX, y: y + 12), font: mono(7), color: ink, width: textW, wrap: .truncateMiddle)
                    text(line2, at: CGPoint(x: textX, y: y + 22), font: mono(7), color: ink2, width: textW, wrap: .truncateMiddle)
                }
                text(line3, at: CGPoint(x: textX, y: y + 32), font: mono(6.5), color: ink2, width: textW, wrap: .truncateMiddle)
                if let cam = clip.cameraLine {
                    text(cam, at: CGPoint(x: textX, y: y + 42), font: ui(7), color: ink, width: textW, wrap: .truncateMiddle)
                } else if !line1.isEmpty, let note = clip.note {
                    text(note, at: CGPoint(x: textX, y: y + 42), font: ui(7), color: ink2, width: textW, wrap: .truncateMiddle)
                }
                y += rowH
                hline(y - 4)
            }
        }

        func filesTable() {
            let algos = Array(c.algorithms.prefix(2))
            let sizeW: CGFloat = 62
            let hashW: CGFloat = algos.count > 1 ? 136 : 150
            let pathW = width - sizeW - hashW * CGFloat(algos.count) - 8
            func headerRow() {
                label("File", at: CGPoint(x: margin, y: y), width: pathW)
                // An HDE offload: the size on the card, before compression (Paul, 2026-12-17).
                label(c.transcode != nil ? "Source size" : "Size", at: CGPoint(x: margin + pathW, y: y), width: sizeW)
                for (i, a) in algos.enumerated() { label(a, at: CGPoint(x: margin + pathW + sizeW + 8 + CGFloat(i) * hashW, y: y), width: hashW) }
                y += 10
                hline(y, ink, 0.75)
                y += 3
            }
            need(40)
            headerRow()
            for f in c.files {
                let shown = f.encodedFrom.map { f.path + "  ← " + ($0 as NSString).lastPathComponent } ?? f.path
                let h = max(10, measure(shown, font: mono(6.5), width: pathW - 6, wrap: .chars) + 2)
                if y + h > bottom { newPage(); headerRow() }
                text(shown, at: CGPoint(x: margin, y: y), font: mono(6.5), width: pathW - 6, wrap: .chars)
                text(ByteCount.format(f.shownSize), at: CGPoint(x: margin + pathW, y: y), font: mono(6.5), width: sizeW - 6, align: .right)
                for (i, a) in algos.enumerated() {
                    text(f.hashes[a] ?? "—", at: CGPoint(x: margin + pathW + sizeW + 8 + CGFloat(i) * hashW, y: y), font: mono(6.5), color: ink2, width: hashW, wrap: .chars)
                }
                y += h
                hline(y - 1)
                y += 2
            }
        }
    }
}

import ReplicaEngine
import ReplicaMedia
