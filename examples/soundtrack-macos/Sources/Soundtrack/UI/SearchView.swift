import SwiftUI

struct SearchView: View {
    @ObservedObject var search: SearchModel
    @EnvironmentObject var model: AppModel

    init(search: SearchModel) {
        self.search = search
    }

    var body: some View {
        VStack(spacing: 0) {
            sourceBar
            Divider()
            if !search.hasSearched {
                SuggestionsView()
            } else if search.results.isEmpty, search.active == 0 {
                ContentUnavailableView.search(text: search.lastQuery)
            } else {
                SongList(tracks: search.results, title: "搜索「\(search.lastQuery)」") {
                    statusFooter
                }
                .onChange(of: search.pageReady) { _, _ in search.maybeLoadMore() }
                .onChange(of: search.active) { _, _ in search.maybeLoadMore() }
            }
        }
        .navigationTitle("发现音乐")
        .navigationSubtitle("在线搜索")
        .searchable(text: $search.query, placement: .toolbar, prompt: "搜索歌曲、歌手、专辑")
        .onSubmit(of: .search) { search.run() }
    }

    private var sourceBar: some View {
        HStack(spacing: 8) {
            Chip(title: "全部", isOn: search.allOn) { search.setAll(!search.allOn) }
            ForEach(search.sources) { source in
                Chip(title: source.label, isOn: search.enabled.contains(source.id)) { search.toggle(source.id) }
            }
            Spacer()
            if search.active > 0 {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var statusFooter: some View {
        HStack(spacing: 8) {
            Text(search.status).font(.callout).foregroundStyle(.secondary)
            if search.active > 0 { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .onAppear {
            search.sentinelVisible = true
            search.maybeLoadMore()
        }
        .onDisappear { search.sentinelVisible = false }
    }
}

/// Before the first search: the recent searches and a few starting points.
struct SuggestionsView: View {
    @EnvironmentObject var model: AppModel

    init() {}
    private let hot = ["周杰伦", "张国荣", "陈奕迅", "邓紫棋", "林俊杰", "王菲", "Beyond", "Taylor Swift",
                      "刘德华", "孙燕姿", "朴树", "周深", "五月天", "李宗盛", "Coldplay", "周杰伦 晴天"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !model.search.history.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text("搜索历史").font(.title3.weight(.semibold))
                            Spacer()
                            Button { model.search.clearHistory() } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("清空搜索历史")
                        }
                        FlowLayout {
                            ForEach(model.search.history, id: \.self) { keyword in
                                Chip(title: keyword, isOn: false) { search(keyword) }
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("热门搜索").font(.title3.weight(.semibold))
                    FlowLayout {
                        ForEach(hot, id: \.self) { keyword in
                            Chip(title: keyword, isOn: false) { search(keyword) }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func search(_ keyword: String) {
        model.search.query = keyword
        model.search.run()
    }
}

/// Chips one after the other; a row wraps when the next chip would not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(in: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = arrange(in: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, plan.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), anchor: .topLeading,
                          proposal: ProposedViewSize(subview.sizeThatFits(.unspecified)))
        }
    }

    private func arrange(in width: CGFloat?, subviews: Subviews) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if let width, x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x)
        }
        return (origins, CGSize(width: width ?? usedWidth, height: y + rowHeight))
    }
}
