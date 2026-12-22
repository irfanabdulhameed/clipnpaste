import Testing
import Foundation
@testable import ClipnpasteCore

@Suite struct ImageSaverTests {
    static let date: Date = {
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour, c.minute) = (2026, 12, 22, 14, 3)
        return Calendar.current.date(from: c)!
    }()

    @Test func namesLikeADrag() {
        let dir = URL(fileURLWithPath: "/tmp/x")
        let url = ImageSaver.destination(in: dir, date: Self.date, ext: "png") { _ in false }
        #expect(url.lastPathComponent == "Clip 22 Dec 2026 at 14.03.png")
    }

    @Test func takenNamesGetANumber() {
        let dir = URL(fileURLWithPath: "/tmp/x")
        let taken: Set = ["Clip 22 Dec 2026 at 14.03.png", "Clip 22 Dec 2026 at 14.03 2.png"]
        let url = ImageSaver.destination(in: dir, date: Self.date, ext: "png") { taken.contains($0.lastPathComponent) }
        #expect(url.lastPathComponent == "Clip 22 Dec 2026 at 14.03 3.png")
    }

    @Test func savesACopyAndNeverOverwrites() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ImageSaverTests-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let src = dir.appendingPathComponent("stored.png")
        let png = TestImages.png(width: 8, height: 8)
        try png.write(to: src)
        let out = dir.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let clip = Clip(kind: .image, imageURL: src, pixelWidth: 8, pixelHeight: 8, createdAt: Self.date, contentHash: "a")
        let first = try #require(ImageSaver.save(clip, to: out))
        let second = try #require(ImageSaver.save(clip, to: out))
        #expect(first != second)
        #expect(try Data(contentsOf: first) == png && Data(contentsOf: second) == png)
        #expect(fm.fileExists(atPath: src.path))
    }

    @Test func aMissingFileIsNotSaved() {
        let clip = Clip(kind: .image, imageURL: URL(fileURLWithPath: "/nonexistent/\(UUID()).png"), pixelWidth: 1, pixelHeight: 1, contentHash: "b")
        #expect(ImageSaver.save(clip, to: FileManager.default.temporaryDirectory) == nil)
    }
}
