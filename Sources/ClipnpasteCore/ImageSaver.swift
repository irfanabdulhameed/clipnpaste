import Foundation

/// Saves an image clip's stored file to the Downloads folder, named like a drag:
/// "Clip 22 Dec 2026 at 14.03.png", then "… 2.png", "… 3.png" when that name is taken.
public enum ImageSaver {
    public static var downloads: URL? { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }

    /// The new file, or nil when the clip's file is gone or can't be copied.
    public static func save(_ clip: Clip, to folder: URL? = downloads) -> URL? {
        let fm = FileManager.default
        guard clip.kind == .image, let src = clip.imageURL, fm.fileExists(atPath: src.path),
              let folder else { return nil }
        let ext = src.pathExtension.isEmpty ? "png" : src.pathExtension
        let dest = destination(in: folder, date: clip.createdAt, ext: ext) { fm.fileExists(atPath: $0.path) }
        guard (try? fm.copyItem(at: src, to: dest)) != nil else { return nil }
        // The Dock's Downloads stack bounces, as it does when a browser finishes a download.
        if folder == downloads { DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: dest.path) }
        return dest
    }

    /// The first free name in `folder` for a clip copied at `date`.
    public static func destination(in folder: URL, date: Date, ext: String, exists: (URL) -> Bool) -> URL {
        let base = "Clip \(stamp(date))"
        var n = 1
        while true {
            let name = n == 1 ? "\(base).\(ext)" : "\(base) \(n).\(ext)"
            let url = folder.appendingPathComponent(name)
            if !exists(url) { return url }
            n += 1
        }
    }

    public static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMM yyyy 'at' HH.mm"
        return f.string(from: date)
    }
}
