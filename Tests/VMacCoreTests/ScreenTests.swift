import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import VMacCore

@Suite struct KeyMapTests {
    @Test func parsesChords() throws {
        let c = try KeyChord.parse("cmd+shift+4")
        #expect(c.modifiers == [.shift, .command])
        #expect(c.keyCode == 21)                                  // kVK_ANSI_4
        #expect(try KeyChord.parse("ctrl+opt+delete").modifiers == [.control, .option])
        #expect(try KeyChord.parse("Return").keyCode == 36)
        #expect(try KeyChord.parse("cmd+space").keyCode == 49)
        #expect(try KeyChord.parse("F5").keyCode == 96)
        #expect(try KeyChord.parse("shift").keyCode == nil)
    }

    @Test func shiftedCharactersBringShift() throws {
        let c = try KeyChord.parse("cmd+?")
        #expect(c.modifiers == [.shift, .command])
        #expect(c.keyCode == 44)                                  // kVK_ANSI_Slash
        #expect(try KeyChord.parse("cmd+A").modifiers == [.shift, .command])
        let plus = try KeyChord.parse("cmd++")
        #expect(plus.keyCode == 24 && plus.modifiers == [.shift, .command])   // "+" is shift+=
    }

    @Test func rejectsBadChords() {
        #expect(throws: VMacError.self) { try KeyChord.parse("") }
        #expect(throws: VMacError.self) { try KeyChord.parse("hyper+a") }
        #expect(throws: VMacError.self) { try KeyChord.parse("cmd+nosuchkey") }
        #expect(throws: VMacError.self) { try KeyChord.parse("cmd++a") }
    }

    @Test func typingPlanUsesPasteForUntypeable() {
        let plan = KeyLayout.usDefault.plan("Hi!\nCafé 🚀")
        let strokes = plan.compactMap { if case .stroke(let s) = $0 { return s } else { return nil } }
        let pastes = plan.compactMap { if case .paste(let t) = $0 { return t } else { return nil } }
        #expect(pastes == ["é", "🚀"])
        #expect(strokes.first == KeyStroke(4, [.shift]))          // H
        #expect(strokes.contains(KeyStroke(36)))                  // newline → return
        #expect(strokes.count == 3 + 1 + 3 + 1)                   // "Hi!" "\n" "Caf" " "
    }

    @Test func hostLayoutMatchesBuiltInUS() {
        // On a Mac the US layout is always installed; letters and digits must agree with the built-in table.
        guard let host = KeyLayout.fromHost("U.S.") else { return }
        for ch in "abcxyz0123456789-=[];',./`" {
            #expect(host.stroke(for: ch) == KeyLayout.usDefault.stroke(for: ch), "\(ch)")
        }
    }
}

@Suite struct CoordMapperTests {
    let m = CoordMapper(frame: CGSize(width: 2048, height: 1280))

    @Test func defaultShotScaleIs1280Wide() {
        #expect(m.shotScale == 0.625)
        #expect(m.size(in: .shot) == CGSize(width: 1280, height: 800))
        #expect(CoordMapper(frame: CGSize(width: 1024, height: 640)).shotScale == 1)
    }

    @Test func convertsBetweenSpaces() throws {
        #expect(try m.toNorm(CGPoint(x: 640, y: 400), from: .shot) == CGPoint(x: 0.5, y: 0.5))
        #expect(try m.toNorm(CGPoint(x: 1024, y: 320), from: .px) == CGPoint(x: 0.5, y: 0.25))
        #expect(try m.toPx(CGPoint(x: 0.25, y: 1), from: .norm) == CGPoint(x: 512, y: 1280))
        let custom = CoordMapper(frame: CGSize(width: 2048, height: 1280), shotScale: 0.5)
        #expect(try custom.toPx(CGPoint(x: 100, y: 50), from: .shot) == CGPoint(x: 200, y: 100))
    }

    @Test func rejectsOffScreenPoints() {
        #expect(throws: VMacError.self) { try m.toNorm(CGPoint(x: 1300, y: 10), from: .shot) }
        #expect(throws: VMacError.self) { try m.toNorm(CGPoint(x: -5, y: 10), from: .px) }
        #expect(throws: VMacError.self) { try m.toNorm(CGPoint(x: 0.5, y: 1.2), from: .norm) }
    }

    @Test func mapsRects() {
        let r = m.rect(CGRect(x: 1024, y: 640, width: 204.8, height: 128), to: .shot)
        #expect(abs(r.minX - 640) < 0.001 && abs(r.minY - 400) < 0.001)
        #expect(abs(r.width - 128) < 0.001 && abs(r.height - 80) < 0.001)
    }

    @Test func parsesRegions() throws {
        #expect(try parseRegion("10, 20,300,40") == CGRect(x: 10, y: 20, width: 300, height: 40))
        #expect(throws: VMacError.self) { try parseRegion("1,2,3") }
        #expect(throws: VMacError.self) { try parseRegion("0,0,0,10") }
    }
}

/// Renders black text on white for image/OCR tests.
func renderText(_ lines: [(String, CGPoint)], size: CGSize = CGSize(width: 1200, height: 400), fontSize: CGFloat = 36,
                monospaced: Bool = false) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(.white); ctx.fill(CGRect(origin: .zero, size: size))
    let prev = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let font = monospaced ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) : NSFont.systemFont(ofSize: fontSize)
    for (text, p) in lines {
        // p is top-left in image pixels; AppKit draws from the bottom-left.
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
            .draw(at: CGPoint(x: p.x, y: size.height - p.y - fontSize * 1.2))
    }
    NSGraphicsContext.current = prev
    return ctx.makeImage()!
}

@Suite struct ImageCodecTests {
    @Test func scalesAndEncodes() throws {
        let img = renderText([("hello", CGPoint(x: 10, y: 10))], size: CGSize(width: 2048, height: 1280))
        let s = ImageCodec.scaled(img, maxWidth: 1280)
        #expect(s.width == 1280 && s.height == 800)
        #expect(ImageCodec.scaled(img, maxWidth: 4096).width == 2048)        // never upscales
        #expect(ImageCodec.scaled(img, maxWidth: nil).width == 2048)
        let png = try ImageCodec.encode(s, format: .png)
        let jpg = try ImageCodec.encode(s, format: .jpeg, quality: 0.8)
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(jpg.starts(with: [0xFF, 0xD8]))
        #expect(ImageCodec.decode(jpg)?.width == 1280)
        #expect(ImageCodec.cropped(img, to: CGRect(x: 2000, y: 1200, width: 500, height: 500))?.width == 48)
        #expect(ImageCodec.cropped(img, to: CGRect(x: 3000, y: 0, width: 10, height: 10)) == nil)
    }

    @Test func frameSignatureDetectsChange() {
        let a = renderText([("Loading…", CGPoint(x: 100, y: 100))], fontSize: 80)
        let b = renderText([("Loading…", CGPoint(x: 100, y: 100))], fontSize: 80)
        let c = renderText([("Done! All saved", CGPoint(x: 100, y: 100)), ("second line", CGPoint(x: 100, y: 250))], fontSize: 80)
        let sa = FrameSignature(a)!, sb = FrameSignature(b)!, sc = FrameSignature(c)!
        #expect(sa.difference(sb) == 0)
        #expect(sa.difference(sc) > 0.01)
    }

    @Test func recognizesBootScreen() {
        let size = CGSize(width: 640, height: 400)
        let ctx = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(.black); ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 300, y: 180, width: 40, height: 50)); ctx.fill(CGRect(x: 240, y: 60, width: 160, height: 4))
        #expect(FrameSignature(ctx.makeImage()!)!.looksLikeBootScreen)
        #expect(!FrameSignature(renderText([("Finder", CGPoint(x: 10, y: 10))]))!.looksLikeBootScreen)
    }

    @Test func shotInfoRoundTripsThroughHeaders() {
        let i = ShotInfo(width: 1280, height: 800, frameWidth: 2048, frameHeight: 1280, scale: 0.625, frameId: 7, format: "png")
        var h = Dictionary(uniqueKeysWithValues: i.headers.map { ($0.key.lowercased(), $0.value) })
        h["content-type"] = "image/png"
        #expect(ShotInfo(headers: h) == i)
    }
}

@Suite struct OCRTests {
    @Test func findsTextAndNarrowsTheBox() throws {
        let img = renderText([("Cancel", CGPoint(x: 60, y: 60)), ("Save the document", CGPoint(x: 600, y: 60))])
        let lines = try OCR.recognize(img)
        #expect(lines.contains { $0.text == "Cancel" })
        let hit = try #require(OCR.find("document", in: lines).first)
        #expect(hit.text.lowercased() == "document")
        // "document" is the right part of "Save the document" (which starts at x=600).
        #expect(hit.box.minX > 700 && hit.box.midY > 50 && hit.box.midY < 130)
        #expect(OCR.find("CANCEL", in: lines).first?.box.minX ?? 0 < 200)   // case-insensitive
        #expect(OCR.find("missing words", in: lines).isEmpty)
    }

    @Test func respectsRegion() throws {
        let img = renderText([("Left", CGPoint(x: 40, y: 60)), ("Right", CGPoint(x: 900, y: 60))])
        let lines = try OCR.recognize(img, region: CGRect(x: 700, y: 0, width: 500, height: 400))
        #expect(lines.map(\.text) == ["Right"])
        #expect(lines[0].box.minX > 850)                       // reported in full-image pixels
    }

    @Test func fuzzyFallbackForOCRMisreads() {
        let l = OCR.Line(text: "boldéTyped by ymac: a+b=(c)", confidence: 1, box: CGRect(x: 0, y: 0, width: 300, height: 20))
        let hit = OCR.find("Typed by vmac", in: [l]).first
        #expect(hit?.text == "Typed by ymac")
        #expect(hit?.confidence == 0.6)
        #expect(OCR.find("Totally different", in: [l]).isEmpty)
        #expect(OCR.find("vmax", in: [OCR.Line(text: "vmac", confidence: 1, box: .zero)]).count == 1)
        #expect(OCR.find("abc", in: [OCR.Line(text: "abd", confidence: 1, box: .zero)]).isEmpty)   // too short to guess
        // An exact match elsewhere wins: no fuzzy results mixed in.
        let exact = OCR.Line(text: "Typed by vmac", confidence: 1, box: CGRect(x: 0, y: 50, width: 100, height: 20))
        #expect(OCR.find("Typed by vmac", in: [l, exact]).map(\.text) == ["Typed by vmac"])
    }

    @Test func joinsSplitMonospacedRows() {
        // Vision often returns "line" and "41" separately for monospaced text; they belong together.
        let a = OCR.Line(text: "line", confidence: 1, box: CGRect(x: 100, y: 200, width: 60, height: 20))
        let b = OCR.Line(text: "41", confidence: 0.9, box: CGRect(x: 172, y: 201, width: 30, height: 20))
        let far = OCR.Line(text: "Help", confidence: 1, box: CGRect(x: 600, y: 200, width: 60, height: 20))
        let below = OCR.Line(text: "line", confidence: 1, box: CGRect(x: 100, y: 230, width: 60, height: 20))
        let rows = OCR.joinRows([b, far, a, below])
        #expect(rows.map(\.text) == ["line 41", "Help", "line"])
        #expect(rows[0].confidence == 0.9)
        let hit = OCR.find("41", in: rows).first
        #expect(hit?.box == b.box)                             // a part's own box, not the whole row
        #expect(OCR.find("line 41", in: rows).first?.box == a.box.union(b.box))
    }
}

@Suite struct ScreenAPITests {
    @Test func batchStepKinds() throws {
        let json = #"{"steps":[{"pointer":{"action":"click","x":1,"y":2}},{"type":{"text":"hi"}},{"key":{"keys":["return"]}},{"wait":{"text":"ok"}},{"sleepMs":5}]}"#
        let b = try JSONDecoder().decode(BatchRequest.self, from: Data(json.utf8))
        #expect(b.steps.map(\.kind) == ["pointer", "type", "key", "wait", "sleep"])
        #expect(b.steps[0].pointer?.space == nil)
    }

    @Test func connectionFailureDetection() {
        #expect(GuestSSH.isConnectionFailure("mux_client_request_session: read from master failed: Broken pipe"))
        #expect(GuestSSH.isConnectionFailure("ssh: connect to host 192.168.64.2 port 22: Connection refused"))
        #expect(!GuestSSH.isConnectionFailure("grep: nothing: No such file or directory"))
    }
}
