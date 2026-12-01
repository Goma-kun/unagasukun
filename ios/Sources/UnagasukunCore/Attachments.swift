import CryptoKit
import Foundation

/// 予定に付ける画像の決まりごと（名前の付け方・数の上限・どれが使われているか）。
/// ファイルの読み書きと通信は App 側。ここは判断だけ
public enum Attachments {

    /// 1 つの予定に付けられる数。今日のカードに並べて窮屈にならない数にしてある
    public static let maxPerItem = 4

    /// 中身から名前を決める。同じ画像は 1 枚にまとまり、2 台で別々に付けても同じ名前になる
    public static func fileName(for data: Data) -> String {
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(32)) + ".jpg"
    }

    /// `fileName` が作る形だけを通す。同期で届いた名前をそのままパスに使うので、
    /// 「../」などでフォルダの外を指されないようにする
    public static func isValidName(_ name: String) -> Bool {
        guard name.count == 36, name.hasSuffix(".jpg") else { return false }
        return name.dropLast(4).allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// いまの予定のどれかが使っている画像の名前
    public static func referenced(_ schedule: [Item]) -> Set<String> {
        Set(schedule.flatMap { $0.images ?? [] })
    }

    /// 画像の置き場をそろえるときに何をするか
    public struct Plan: Equatable, Sendable {
        /// 予定にあるのに手元に無い（ほかの端末で付けた）→ 取ってくる
        public var download: [String]
        /// 手元にあってまだ上げていない → 上げる
        public var upload: [String]
        /// どの予定も使っていない → 手元と iCloud から消す
        public var remove: [String]
    }

    /// - Parameters:
    ///   - local: 手元のフォルダにある名前
    ///   - uploaded: この端末が iCloud に上げ終えた名前
    ///   - fresh: 付けたばかりの名前。登録フォームで選んでから保存するまでのあいだは、
    ///     どの予定からも使われていないので、消す対象から外す
    public static func plan(schedule: [Item], local: Set<String>, uploaded: Set<String>,
                            fresh: Set<String>) -> Plan {
        let used = referenced(schedule)
        return Plan(
            download: used.subtracting(local).sorted(),
            upload: used.intersection(local).subtracting(uploaded).sorted(),
            remove: local.subtracting(used).subtracting(fresh).sorted()
        )
    }
}
