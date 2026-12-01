import SwiftUI
import ZipPeekCore

/// 続けて読む窓。黒い地にページを大きく出し、下にページの帯を置く。
/// 操作は標準のツールバーに置く（macOS 26以降はシステムが Liquid Glass で描く）
struct ReaderView: View {
    @Bindable var model: ReaderModel

    var body: some View {
        VStack(spacing: 0) {
            ReaderPages(model: model, spreadIndex: model.spreadIndex, layout: model.layout,
                        rightToLeft: model.rightToLeft, generation: model.generation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ThumbnailStrip(model: model)
        }
        .background(Color.black)
        .frame(minWidth: 640, minHeight: 480)
        .navigationTitle(model.archive.url.lastPathComponent)
        .navigationSubtitle(model.folder.isEmpty ? String(localized: "All") : model.folder)
        .toolbar { ReaderToolbar(model: model) }
        .alert(String(localized: "Couldn’t Keep Reading"),
               isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }
}

private struct ReaderToolbar: ToolbarContent {
    @Bindable var model: ReaderModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            // 今の位置（例：12–13 / 186）
            Text(model.indicator)
                .monospacedDigit()
                .padding(.horizontal, 6)
                .accessibilityLabel(String(localized: "Position"))
                .accessibilityValue(model.indicator)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $model.rightToLeft) {
                Label(String(localized: "Right to Left"), systemImage: "arrow.left")
                    .labelStyle(.titleOnly)
            }
            .toggleStyle(.button)
            .help(String(localized: "Read from right to left, like Japanese comics. Turn off for left to right."))

            Menu {
                Picker(String(localized: "Pages"), selection: $model.layout) {
                    Text(String(localized: "One Page")).tag(ReaderModel.Layout.single)
                    Text(String(localized: "Two Pages")).tag(ReaderModel.Layout.spread)
                    Text(String(localized: "Two Pages, Cover Alone")).tag(ReaderModel.Layout.spreadCoverAlone)
                }
                .pickerStyle(.inline)
            } label: {
                Label(String(localized: "Pages"), systemImage: "book")
                    .labelStyle(.titleOnly)
            }
            .help(String(localized: "Show one page or two pages side by side"))

            Button {
                ReaderWindowManager.shared.toggleFullScreen(for: model)
            } label: {
                Label(String(localized: "Full Screen"), systemImage: "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.titleOnly)
            }
            .help(String(localized: "Fill the screen (press esc to leave)"))

            Button {
                WindowManager.shared.showRenumber(for: model.archive.url)
            } label: {
                Label(String(localized: "Number Pages Evenly…"), systemImage: "textformat.123")
                    .labelStyle(.titleOnly)
            }
            .help(String(localized: "Make page numbers the same length (1.jpg → 001.jpg) so other apps show them in order"))
        }
    }
}

/// 下のページの帯。押すとそのページへ飛ぶ。右から左に読むときは、帯も右から並べる
private struct ThumbnailStrip: View {
    let model: ReaderModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let order = model.rightToLeft ? Array(model.pages.indices.reversed()) : Array(model.pages.indices)
        let current = Set(model.currentSpread)
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(order, id: \.self) { page in
                        ThumbnailCell(model: model, page: page, isCurrent: current.contains(page))
                            .id(page)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(height: 96)
            .background(Color(white: 0.11))
            .onAppear { proxy.scrollTo(model.pageIndex, anchor: .center) }
            .onChange(of: model.pageIndex) { _, page in
                if reduceMotion {
                    proxy.scrollTo(page, anchor: .center)
                } else {
                    withAnimation(.snappy) { proxy.scrollTo(page, anchor: .center) }
                }
            }
            .onChange(of: model.rightToLeft) { _, _ in proxy.scrollTo(model.pageIndex, anchor: .center) }
        }
    }
}

private struct ThumbnailCell: View {
    let model: ReaderModel
    let page: Int
    let isCurrent: Bool
    @State private var image: CGImage?

    var body: some View {
        Button {
            model.go(toPage: page)
        } label: {
            ZStack(alignment: .bottomLeading) {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Color(white: 0.22)
                }
                Text(verbatim: "\(page + 1)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.75))
            }
            .frame(width: 56, height: 78)
            .overlay(Rectangle().strokeBorder(isCurrent ? Color.white : Color(white: 0.3), lineWidth: isCurrent ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Page \(page + 1)"))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .task(id: "\(page)-\(model.generation)") {
            image = try? await model.loader?.image(page: page, thumbnail: true)
        }
    }
}
