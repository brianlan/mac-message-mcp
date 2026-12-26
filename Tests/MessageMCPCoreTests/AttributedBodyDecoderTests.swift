import Foundation
import Testing
@testable import MessageMCPCore

@Suite("AttributedBodyDecoder")
struct AttributedBodyDecoderTests {
    @available(macOS, deprecated: 10.13)
    private func archiveAttributedString(_ string: String, mutable: Bool = false) -> Data {
        if mutable {
            let attr = NSMutableAttributedString(string: string, attributes: [
                NSAttributedString.Key("__kIMMessagePartAttributeName"): 0
            ])
            return NSArchiver.archivedData(withRootObject: attr)
        } else {
            let attr = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key("__kIMMessagePartAttributeName"): 0
            ])
            return NSArchiver.archivedData(withRootObject: attr)
        }
    }

    @Test("Decodes short and multibyte UTF-8 strings")
    func decodeShortAndMultibyteStrings() {
        let samples = [
            "Hello world",
            "你好，晚上一起吃饭吗？🍜",
            "Line 1\nLine 2\tTab 🚀✨",
            "a"
        ]
        for sample in samples {
            let blob = archiveAttributedString(sample)
            #expect(AttributedBodyDecoder.decode(blob) == sample)
        }
    }

    @Test("Decodes 1-byte, 2-byte, and 4-byte typedstream length boundaries")
    func decodeLengthBoundaries() {
        for count in [127, 128, 129, 255, 256, 1500, 70_000] {
            let sample = String(repeating: "x", count: count)
            let blob = archiveAttributedString(sample)
            #expect(AttributedBodyDecoder.decode(blob) == sample)
        }
    }

    @Test("Decodes NSMutableAttributedString blobs")
    func decodeMutableAttributedString() {
        let sample = "Mutable body with 中文 and emoji 🎉"
        let blob = archiveAttributedString(sample, mutable: true)
        #expect(AttributedBodyDecoder.decode(blob) == sample)
    }

    @Test("Strips inline attachment placeholders (U+FFFC)")
    func stripsAttachmentPlaceholders() {
        let attachmentOnly = archiveAttributedString("\u{FFFC}")
        #expect(AttributedBodyDecoder.decode(attachmentOnly) == nil)

        let mixed = archiveAttributedString("\u{FFFC}看看这张图")
        #expect(AttributedBodyDecoder.decode(mixed) == "看看这张图")
    }

    @Test("Returns nil for malformed or empty data")
    func malformedOrEmptyDataReturnsNil() {
        #expect(AttributedBodyDecoder.decode(Data()) == nil)
        #expect(AttributedBodyDecoder.decode(Data("not a typedstream".utf8)) == nil)
        #expect(AttributedBodyDecoder.decode(Data([0x04, 0x0b, 0x73, 0x74])) == nil)
    }
}
