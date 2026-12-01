import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 予定に付けた画像の置き場。Application Support の `Unagasukun/images/` に JPEG で置く。
///
/// 記録の JSON（snapshot.json）には名前だけを書く。画像を JSON に混ぜると、
/// 2 分ごとの同期のたびに画像ごと送り直すことになるため
enum ImageStore {

    /// 長い辺の上限。iPhone のスクリーンショット（縦 2,600 px 台）はそのまま入り、字が読める
    static let maxPixel = 2800

    /// この起動中に付けた名前。登録フォームで選んでから保存するまでは、どの予定からも
    /// 使われていないので、片づけの対象から外す目印にする（メインスレッドだけで触る）
    @MainActor static var fresh: Set<String> = []

    private static let dir: URL? = {
        guard let base = try? SnapshotStore.defaultURL().deletingLastPathComponent() else { return nil }
        let d = base.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static let cache = NSCache<NSString, CGImage>()

    /// 名前の形を確かめてからパスにする（同期で届いた名前にフォルダの外を指させない）
    static func url(_ name: String) -> URL? {
        guard Attachments.isValidName(name) else { return nil }
        return dir?.appendingPathComponent(name)
    }

    static func exists(_ name: String) -> Bool {
        url(name).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// 手元にある画像の名前
    static func names() -> Set<String> {
        guard let dir, let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return Set(files.filter(Attachments.isValidName))
    }

    /// 選んだ画像を、向きを直して縮め、JPEG にして置く。戻り値は付けた名前。画像として読めなければ nil
    static func add(_ raw: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(raw as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let data = out as Data
        let name = Attachments.fileName(for: data)
        guard let file = url(name) else { return nil }
        if !FileManager.default.fileExists(atPath: file.path) {
            do { try data.write(to: file, options: .atomic) } catch { return nil }
        }
        return name
    }

    /// iCloud から届いたファイルを、決まった名前で置く
    static func adopt(_ name: String, from tmp: URL) -> Bool {
        guard let file = url(name) else { return false }
        if FileManager.default.fileExists(atPath: file.path) { return true }
        return (try? FileManager.default.copyItem(at: tmp, to: file)) != nil
    }

    static func remove(_ name: String) {
        guard let file = url(name) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// 表示用に縮めた絵。同じ大きさは覚えておく。まだ手元に無ければ nil
    static func image(_ name: String, maxPixel: Int) -> CGImage? {
        let key = "\(name)-\(maxPixel)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let file = url(name), let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
