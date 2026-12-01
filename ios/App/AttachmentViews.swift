import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// 予定に付けた画像の見せ方。カードには小さい絵を並べ、押すと大きく開く。
// 想定は「あとで読みたい記事のスクリーンショット」なので、大きい表示は画面の幅に合わせて
// 縦に送って読む形にしてある（全体を画面に収めると字が読めない）

/// 小さい絵 1 枚。上の端をそろえて切る（スクリーンショットは上に題名があることが多い）
struct AttachmentThumb: View {
    @EnvironmentObject private var model: AppModel
    let name: String
    let size: CGSize
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height, alignment: .top)
            } else {
                // ほかの端末で付けた画像が、まだ届いていないとき
                Theme.bg
                Image(systemName: "photo")
                    .font(.system(size: min(size.width, size.height) * 0.36))
                    .foregroundStyle(Theme.skip)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.skip.opacity(0.5), lineWidth: 1))
        // 同期で画像が届いたら読み直す
        .task(id: "\(name)-\(model.imageTick)") {
            let px = Int(max(size.width, size.height) * 3)
            image = await Task.detached { ImageStore.image(name, maxPixel: px) }.value
        }
    }
}

/// 小さい絵の並び。押すと大きく開く。`onRemove` を渡すと右上に外すボタンが出る（登録フォーム用）
struct AttachmentStrip: View {
    let names: [String]
    var size = CGSize(width: 56, height: 56)
    var onRemove: ((String) -> Void)? = nil
    @State private var viewing: Viewing?

    private struct Viewing: Identifiable { let index: Int; var id: Int { index } }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(names.enumerated()), id: \.element) { i, name in
                Button { viewing = Viewing(index: i) } label: {
                    AttachmentThumb(name: name, size: size)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添付した画像 \(i + 1) を大きく見る")
                .overlay(alignment: .topTrailing) {
                    if let onRemove {
                        Button { onRemove(name) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 20))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Theme.navy)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 9, y: -9)
                        .accessibilityLabel("この画像を外す")
                    }
                }
            }
        }
        .onAppear {
            // 撮影用（DEBUG のみ）。編集画面と一緒のときは開かない（欄そのものを撮るため）
            if Shot.viewer, Shot.editLabel == nil, !Shot.viewerOpened, !names.isEmpty {
                Shot.viewerOpened = true
                viewing = Viewing(index: 0)
            }
        }
        #if os(macOS)
        .sheet(item: $viewing) { ImageViewer(names: names, index: $0.index) }
        #else
        .fullScreenCover(item: $viewing) { ImageViewer(names: names, index: $0.index) }
        #endif
    }
}

/// 大きい表示。幅に合わせて出し、縦に送って読む。2 回押すか、指で広げると拡大
struct ImageViewer: View {
    let names: [String]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                if names.count > 1 {
                    #if os(macOS)
                    Button { index = max(0, index - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(index == 0)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .accessibilityLabel("前の画像")
                    Button { index = min(names.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(index == names.count - 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .accessibilityLabel("次の画像")
                    #endif
                    Text("\(index + 1) / \(names.count)")
                        .font(.uk(15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .font(.uk(16, weight: .semibold))
                    #if os(iOS)
                    .foregroundStyle(.white)
                    .frame(minWidth: 64, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .padding(.horizontal, 16).padding(.vertical, 6)

            #if os(macOS)
            ZoomablePage(name: names[min(index, names.count - 1)])
                .id(index)
            #else
            TabView(selection: $index) {
                ForEach(Array(names.enumerated()), id: \.element) { i, name in
                    ZoomablePage(name: name).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 540, minHeight: 360, idealHeight: 660)
        #endif
    }
}

private struct ZoomablePage: View {
    @EnvironmentObject private var model: AppModel
    let name: String
    @State private var image: CGImage?
    @State private var loaded = false
    @State private var zoom: CGFloat = 1
    @State private var base: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            if let image {
                // 拡大していないあいだは縦だけ送れるようにする（横に送れると、次の画像へのスワイプと取り合う）
                ScrollView(zoom > 1.01 ? [.vertical, .horizontal] : [.vertical]) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width * zoom)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.2)) { zoom = zoom > 1.01 ? 1 : 2 }
                            base = zoom
                        }
                        .gesture(
                            MagnifyGesture()
                                .onChanged { zoom = min(4, max(1, base * $0.magnification)) }
                                .onEnded { _ in base = zoom }
                        )
                }
            } else if loaded {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.system(size: 40))
                    Text("この画像はまだ届いていません。少し待つと、ほかの端末から届きます。")
                        .font(.uk(15))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.75))
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(name)-\(model.imageTick)") {
            image = await Task.detached { ImageStore.image(name, maxPixel: ImageStore.maxPixel) }.value
            loaded = true
        }
    }
}

/// 登録フォームの「画像」の欄。写真から選ぶ・貼り付ける（Mac はファイルから選ぶ・引っぱって置く、も）
struct AttachmentField: View {
    @Binding var names: [String]
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var dropTargeted = false
    @State private var failed = false

    private var room: Int { max(0, Attachments.maxPerItem - names.count) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !names.isEmpty {
                AttachmentStrip(names: names, size: CGSize(width: 66, height: 88)) { name in
                    names.removeAll { $0 == name }
                }
                .padding(.top, 6)
            }
            if room > 0 {
                HStack(spacing: 10) {
                    PhotosPicker(selection: $picked, maxSelectionCount: room, matching: .images) {
                        Label("写真から選ぶ", systemImage: "photo.on.rectangle")
                    }
                    #if os(macOS)
                    Button { importing = true } label: { Label("ファイルから選ぶ", systemImage: "folder") }
                    #endif
                    // システムの貼り付けボタン。これを使うと「ペーストを許可しますか」の確認が出ない
                    PasteButton(supportedContentTypes: [.image]) { take($0) }
                        .labelStyle(.titleAndIcon)
                        #if os(iOS)
                        .buttonBorderShape(.capsule)
                        #endif
                    Spacer(minLength: 0)
                }
                .buttonStyle(.bordered)
                .font(.system(size: 14))
            }
            if failed {
                Text("画像として読めませんでした。")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.danger)
            }
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task {
                for item in items {
                    add(try? await item.loadTransferable(type: Data.self))
                }
            }
        }
        #if os(macOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            for url in (try? result.get()) ?? [] {
                let scoped = url.startAccessingSecurityScopedResource()
                add(try? Data(contentsOf: url))
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
        }
        .onDrop(of: [.image], isTargeted: $dropTargeted) { take($0); return true }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).stroke(Theme.accent, lineWidth: 2).padding(-6)
            }
        }
        #endif
    }

    /// 貼り付け・引っぱって置いたものを受け取る
    private func take(_ providers: [NSItemProvider]) {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            _ = p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                Task { @MainActor in add(data) }
            }
        }
    }

    @MainActor
    private func add(_ data: Data?) {
        guard room > 0 else { return }
        guard let data, let name = ImageStore.add(data) else { failed = true; return }
        failed = false
        ImageStore.fresh.insert(name)
        if !names.contains(name) { names.append(name) }
    }
}
