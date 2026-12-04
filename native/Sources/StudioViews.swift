import SwiftUI
import AVKit

// MARK: - 视频 (engine/studio.py)

/// The video studio on the Mac: one prompt, a pasted batch, or a story broken into shots. Jobs queue on the Mac and keep
/// going with the app closed. Below the form: what is being made now, then everything made so far.
struct StudioView: View {
    @EnvironmentObject var store: AppStore
    @State private var state: StudioState?
    @State private var failure: String?
    @State private var filter = "全部"
    @State private var opened: StudioGroup?
    @State private var confirmingStop = false
    @FocusState private var typing: Bool

    @AppStorage("studio.mode") private var mode = "单条"
    @AppStorage("studio.text.single") private var single = ""
    @AppStorage("studio.text.batch") private var batch = ""
    @AppStorage("studio.text.story") private var story = ""
    @AppStorage("studio.style") private var style = StudioStyle.all[1].text
    @AppStorage("studio.shape") private var shape = "横屏"
    @AppStorage("studio.seconds") private var seconds = "5 秒"
    @AppStorage("studio.quality") private var quality = "草稿"
    @AppStorage("studio.count") private var count = "自动"
    @AppStorage("studio.adult") private var adult = false
    @AppStorage("studio.join") private var join = true

    static let modes = ["单条": "single", "批量": "batch", "故事": "story"]
    static let shapes = ["横屏": "wide", "竖屏": "tall", "方形": "square"]
    static let lengths = ["5 秒": 5, "8 秒": 8, "10 秒": 10, "15 秒": 15]
    static let qualities = ["草稿": "low", "标准": "mid", "高清": "high"]
    static let counts = ["自动": 0, "3 个": 3, "5 个": 5, "8 个": 8]
    static let kinds = ["single": "单条", "batch": "批量", "story": "故事"]

    var text: Binding<String> {
        switch mode {
        case "批量": return $batch
        case "故事": return $story
        default: return $single
        }
    }
    var working: Bool { state?.job.map { StudioJob.busy.contains($0.state) } ?? false }
    /// High quality at 15 seconds runs out of memory on this Mac.
    var tooBig: Bool { quality == "高清" && seconds == "15 秒" }

    var body: some View {
        Page(title: "视频", subtitle: subtitle) {
            form
            if let failure { Hint(text: failure, icon: "exclamationmark.triangle") }
            if let job = state?.job, working || !(state?.queue.isEmpty ?? true) { now(job) }
            library
        }
        .task {
            // Quick while something is being made, slow otherwise; stops when the page closes.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(working ? 3 : 15))
            }
        }
        .scrollDismissesKeyboard(.interactively)
        #if os(iOS)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { typing = false } } }
        #endif
        .sheet(item: $opened) { group in StudioDetail(group: group).environmentObject(store) }
        .confirmationDialog(stopQuestion, isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("停止", role: .destructive) { Task { await stop() } }
            Button("取消", role: .cancel) {}
        }
    }

    var subtitle: String {
        guard let state else { return "在 Mac 上排队生成，关掉 App 也会继续" }
        if !state.running { return "视频工坊没有运行，提交时会自动启动" }
        if working { return state.queue.isEmpty ? "正在生成" : "正在生成 · 后面还有 \(state.queue.count) 个任务" }
        return "空闲，可以开始新的视频"
    }

    // MARK: form

    var form: some View {
        Card {
            SegmentedControl(options: ["单条", "批量", "故事"], selection: $mode, fill: true)
            ZStack(alignment: .topLeading) {
                TextEditor(text: text)
                    .focused($typing)
                    .font(.jBody).scrollContentBackground(.hidden)
                    .frame(minHeight: mode == "单条" ? 110 : 170)
                    .padding(6)
                if text.wrappedValue.isEmpty {
                    Text(placeholder).font(.jBody).foregroundStyle(Color.inkFaint).padding(.horizontal, 11).padding(.vertical, 14).allowsHitTesting(false)
                }
            }
            .background(Color.canvas, in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous).strokeBorder(Color.stroke))
            if let note { Text(note).font(.jSmall).foregroundStyle(Color.inkSoft) }
            if mode == "故事" { option("镜头数") { SegmentedControl(options: ["自动", "3 个", "5 个", "8 个"], selection: $count) } }
            option("风格") {
                FilterChips(options: StudioStyle.all.map(\.name), selection: Binding(
                    get: { StudioStyle.all.first { $0.text == style }?.name ?? "" },
                    set: { name in style = StudioStyle.all.first { $0.name == name }?.text ?? style }))
                TextField("不加风格。也可以自己写，会加在每条提示词最前面", text: $style, axis: .vertical)
                    .focused($typing)
                    .font(.jSmall).lineLimit(2...4).textFieldStyle(.plain).padding(10)
                    .background(Color.canvas, in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous).strokeBorder(Color.stroke))
            }
            option("画面") { SegmentedControl(options: ["横屏", "竖屏", "方形"], selection: $shape) }
            option(mode == "故事" ? "每个镜头的时长" : mode == "批量" ? "每条的时长" : "时长") {
                SegmentedControl(options: ["5 秒", "8 秒", "10 秒", "15 秒"], selection: Binding(get: { seconds }, set: { seconds = $0; if tooBig { quality = "标准" } }))
            }
            option("画质") {
                SegmentedControl(options: ["草稿", "标准", "高清"], selection: Binding(get: { quality }, set: { quality = $0; if tooBig { seconds = "10 秒" } }))
            }
            if quality == "高清" || seconds == "15 秒" { Hint(text: "高清最长 10 秒：高清 15 秒超出这台 Mac 的内存。") }
            VStack(spacing: 0) {
                if mode == "批量" {
                    Toggle(isOn: $join) { label("按顺序拼成一个视频", "每一条也会单独保留") }.tint(Color.ink).padding(.vertical, 6)
                }
                Toggle(isOn: $adult) { label("成人内容", "加载写实成人 LoRA") }.tint(Color.ink).padding(.vertical, 6)
            }
            HStack {
                Spacer()
                ActionButton(title: mode == "故事" ? "开始制作" : mode == "批量" ? "全部加入排队" : "开始生成", busyTitle: "正在提交", kind: .primary) { try await submit() }
                    .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    var placeholder: String {
        switch mode {
        case "批量": return "把很多条提示词一次贴进来，会一条接一条排队生成"
        case "故事": return "写下你的故事：人物、发生了什么、说了什么话"
        default: return "想要什么画面？例如：雨夜的东京街头，一个女孩撑着红伞走过霓虹灯下"
        }
    }
    var note: String? {
        switch mode {
        case "批量":
            let n = StudioView.split(batch).count
            return n > 0 ? "识别到 \(n) 条。条数不对的话，在每条之间单独放一行 ---" : "每条之间空一行，或者单独放一行 ---"
        case "故事": return "本机 Qwen 会把故事分成几个镜头，逐个生成，最后拼成一个视频。"
        default: return nil
        }
    }

    func option<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) { Eyebrow(text: title); content() }
    }
    func label(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.jBody)
            Text(detail).font(.jSmall).foregroundStyle(Color.inkFaint)
        }
    }

    // MARK: now

    func now(_ job: StudioJob) -> some View {
        let done = job.shots.filter { $0.state == "done" || $0.state == "error" }.count
        let queue = state?.queue ?? []
        return Card {
            HStack(spacing: 8) {
                Badge(text: Self.kinds[job.kind] ?? "任务", tone: .active)
                Text(job.label).font(.jHeading).lineLimit(1)
                Spacer(minLength: 8)
                Button("停止") { confirmingStop = true }.buttonStyle(.jurvis(.secondary, .small)).foregroundStyle(Color.danger)
            }
            if !job.phase.isEmpty { Text(job.phase).font(.jCallout).foregroundStyle(Color.inkSoft) }
            if !job.shots.isEmpty { ProgressBar(value: Double(max(done, 0)) / Double(job.shots.count) + 0.02) }
            if job.shots.count > 1 || job.kind == "story" {
                Eyebrow(text: (job.kind == "story" ? "分镜" : "这一批") + "（\(done) / \(job.shots.count)）")
                VStack(spacing: 0) {
                    ForEach(Array(job.shots.enumerated()), id: \.offset) { index, shot in
                        HStack(alignment: .top, spacing: 10) {
                            StatusMark(state: shot.step)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shot.title.isEmpty ? "第 \(index + 1) 条" : shot.title).font(.jBody).lineLimit(1)
                                if let summary = shot.summary, !summary.isEmpty, summary != shot.title {
                                    Text(summary).font(.jSmall).foregroundStyle(Color.inkFaint).lineLimit(1)
                                }
                                if shot.state == "error", let error = shot.error { Text(error).font(.jSmall).foregroundStyle(Color.danger) }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 7)
                    }
                }
            }
            if !queue.isEmpty {
                Eyebrow(text: "排队中（\(queue.count)）")
                ForEach(queue) { item in
                    HStack(spacing: 8) {
                        Badge(text: Self.kinds[item.kind] ?? "")
                        Text(item.label).font(.jSmall).lineLimit(1)
                        Spacer(minLength: 0)
                        if item.count > 0 { Eyebrow(text: item.kind == "story" ? "\(item.count) 个镜头" : "\(item.count) 条") }
                    }
                }
            }
        }
    }

    var stopQuestion: String {
        let queued = state?.queue.count ?? 0
        return "停止正在生成的视频" + (queued > 0 ? "，排队中的 \(queued) 个任务也会一起取消" : "") + "？已经做好的会保留。"
    }

    // MARK: library

    var library: some View {
        let groups = (state?.videos ?? []).filter { filter == "全部" || Self.kinds[$0.kind] == filter }
        return VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title: "作品", detail: state.map { "\($0.videos.count) 个" })
            FilterChips(options: ["全部", "单条", "批量", "故事"], selection: $filter)
            if state == nil {
                LoadingState(text: "正在读取")
            } else if groups.isEmpty {
                EmptyState(icon: "film", title: "还没有视频", detail: "在上面写一段画面描述，做好的视频会出现在这里。")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12, alignment: .top)], alignment: .leading, spacing: 16) {
                    ForEach(groups.prefix(120)) { group in
                        Button { opened = group } label: { tile(group) }.buttonStyle(PressStyle())
                    }
                }
            }
        }
    }

    func tile(_ group: StudioGroup) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            StudioThumb(path: group.cover.path).aspectRatio(16 / 9, contentMode: .fit)
            HStack(spacing: 6) {
                Badge(text: Self.kinds[group.kind] ?? "")
                if group.kind != "single" { Eyebrow(text: group.film != nil ? "\(group.clips.count) 段 · 已拼接" : "\(group.clips.count) 段") }
                Spacer(minLength: 0)
            }
            .padding(.top, 3)
            Text(group.caption).font(.jSmall).foregroundStyle(Color.ink).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
            Eyebrow(text: group.time.relativeDate)
        }
    }

    // MARK: actions

    func load() async {
        guard let api = store.api else { return }
        do {
            let next: StudioState = try await api.request("/api/studio")
            if next != state { state = next }
            failure = nil
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
        }
    }

    func submit() async throws {
        let body: [String: Any] = [
            "mode": Self.modes[mode] ?? "single", "text": text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines),
            "style": style.trimmingCharacters(in: .whitespacesAndNewlines), "shape": Self.shapes[shape] ?? "wide",
            "seconds": Self.lengths[seconds] ?? 5, "quality": Self.qualities[quality] ?? "low", "adult": adult, "join": join,
            "count": Self.counts[count] ?? 0,
        ]
        let _: StudioAccepted = try await store.requireAPI().request("/api/studio/jobs", method: "POST", body: body)
        await load()
    }

    func stop() async {
        do {
            let _: StudioStopped = try await store.requireAPI().request("/api/studio/stop", method: "POST", body: [String: Any]())
            await load()
        } catch { store.report(error) }
    }

    /// The same rule as the engine (engine/studio.py split_prompts), so the count shown is the count queued.
    static func split(_ text: String) -> [String] {
        let text = text.replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        func parts(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            guard regex.firstMatch(in: text, range: range) != nil else { return nil }
            var result: [String] = [], start = text.startIndex
            for match in regex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                result.append(String(text[start..<r.lowerBound])); start = r.upperBound
            }
            result.append(String(text[start...]))
            return result
        }
        let pieces: [String]
        if let dashed = parts(#"^[ \t]*(-{3,}|={3,})[ \t]*$"#) {
            pieces = dashed
        } else if text.range(of: #"(?m)^\s*integrated_multimodal_description:"#, options: .regularExpression) != nil {
            pieces = text.components(separatedBy: "integrated_multimodal_description:").enumerated()
                .compactMap { $0.offset == 0 && $0.element.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ($0.offset == 0 ? $0.element : "integrated_multimodal_description:" + $0.element) }
        } else if let blank = parts(#"\n\s*\n"#) {
            pieces = blank
        } else {
            pieces = text.components(separatedBy: "\n")
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

struct StudioStyle {
    var name: String; var text: String
    /// Put in front of every prompt; in English, which the video model follows best.
    static let all = [
        StudioStyle(name: "不加", text: ""),
        StudioStyle(name: "真人电影", text: "Live-action, cinematic, photorealistic, real people with natural skin texture, shallow depth of field, film lighting."),
        StudioStyle(name: "日系动画", text: "2D Japanese anime style, clean line art, cel shading, vivid colors, hand-drawn animation."),
        StudioStyle(name: "3D 动画", text: "Stylized 3D animated feature film look, smooth rounded characters, soft global illumination, rich saturated colors."),
        StudioStyle(name: "国风水墨", text: "Traditional Chinese ink wash painting style animation, flowing brush strokes, rice paper texture, muted colors."),
        StudioStyle(name: "复古胶片", text: "Vintage 35mm film footage, visible film grain, warm faded colors, 1980s cinema look."),
        StudioStyle(name: "赛博朋克", text: "Cyberpunk style, neon-lit night city, rain-soaked streets, teal and magenta lighting, cinematic."),
        StudioStyle(name: "黏土定格", text: "Claymation stop-motion animation, handmade clay characters and sets, visible fingerprints, slightly choppy stop-motion movement."),
        StudioStyle(name: "纪录片", text: "Documentary footage, handheld camera, natural available light, realistic and unpolished."),
    ]
    /// The words the user wrote, without the style sentence in front of every prompt.
    static func plain(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for style in all where !style.text.isEmpty && t.hasPrefix(style.text) { t = String(t.dropFirst(style.text.count)) }
        t = t.replacingOccurrences(of: #"^\s*integrated_multimodal_description:\s*(\[Shot 1\]\s*)?"#, with: "", options: .regularExpression)
        return t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - A finished video, with its clips

struct StudioDetail: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var group: StudioGroup
    @State private var playing: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StudioPlayer(path: group.cover.path)
                    if !group.text.isEmpty {
                        Text(StudioStyle.plain(group.text)).font(.jSmall).foregroundStyle(Color.inkSoft).textSelection(.enabled)
                    }
                    let rest = group.film == nil ? Array(group.clips.dropFirst()) : group.clips
                    if !rest.isEmpty {
                        SectionTitle(title: group.film == nil ? "其余分段" : "分段", detail: "\(rest.count) 段")
                        ForEach(rest) { clip in
                            Card(padding: 12) {
                                HStack {
                                    Text(clip.title).font(.jHeading).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if playing != clip.path {
                                        Button { playing = clip.path } label: { ButtonFace(title: "播放", icon: "play.fill") }.buttonStyle(.jurvis(.secondary, .small))
                                    }
                                }
                                if !clip.text.isEmpty { Text(StudioStyle.plain(clip.text)).font(.jSmall).foregroundStyle(Color.inkFaint).lineLimit(4) }
                                if playing == clip.path { StudioPlayer(path: clip.path) }
                            }
                        }
                    }
                }
                .padding(Metrics.pagePadding)
            }
            .background(Color.canvas)
            .navigationTitle((StudioView.kinds[group.kind] ?? "视频") + " · " + group.time.relativeDate)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}

/// Plays the video while it arrives, read from the Mac in ranges, so it starts at once. Away from home a lighter copy
/// plays first and 原画 switches to the original. Saving fetches the original file whole, only when asked.
struct StudioPlayer: View {
    @EnvironmentObject var store: AppStore
    var path: String
    @State private var player: AVPlayer?
    @State private var loader: StudioStream?
    @State private var small = false
    @State private var file: URL?
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Group {
                if let player {
                    PlayerView(player: player)
                } else if let failure {
                    Text("视频读取失败：" + failure).font(.jSmall).foregroundStyle(Color.danger).padding(16)
                } else {
                    HStack(spacing: 8) { BusyRing(); Text(small ? "正在准备适合在外面看的版本…" : "正在载入视频…").font(.jSmall).foregroundStyle(Color.inkSoft) }
                }
            }
            .frame(maxWidth: .infinity).aspectRatio(16 / 9, contentMode: .fit)
            .background(Color.stage, in: RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Metrics.smallRadius, style: .continuous))
            HStack(spacing: 8) {
                if small && player != nil {
                    Text("在外面先看压缩版").font(.jSmall).foregroundStyle(Color.inkFaint)
                    Spacer(minLength: 0)
                    Button("看原画") { Task { await start(small: false) } }.buttonStyle(.jurvis(.secondary, .small))
                }
                if let file {
                    ShareLink(item: file) { ButtonFace(title: "保存或分享", icon: "square.and.arrow.up") }.buttonStyle(.jurvis(.secondary, .small))
                } else {
                    Button { Task { await save() } } label: { ButtonFace(title: saving ? "正在下载原片" : "下载原片", icon: "arrow.down.circle", busy: saving) }
                        .buttonStyle(.jurvis(.secondary, .small)).disabled(saving)
                }
            }
        }
        .task(id: path) { await start(small: store.api?.awayFromHome ?? false) }
        .onDisappear { player?.pause() }
    }

    func start(small: Bool) async {
        player?.pause(); player = nil; failure = nil; self.small = small
        do {
            let api = try store.requireAPI()
            let link: StudioLink = try await api.request("/api/studio/link?small=\(small)&path=" + StudioFiles.query(path))
            let stream = StudioStream(api: api, path: link.url)
            let asset = AVURLAsset(url: URL(string: "jurvis-stream://video.mp4")!)
            asset.resourceLoader.setDelegate(stream, queue: .global(qos: .userInitiated))
            loader = stream   // the asset holds its delegate weakly
            let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player = next
            next.play()
        } catch { failure = error.localizedDescription }
    }

    func save() async {
        saving = true; defer { saving = false }
        do { file = try await StudioFiles.shared.video(path, api: store.requireAPI()) } catch { store.report(error) }
    }
}

/// Answers AVPlayer's range requests through the app's own connection to the Mac, which pins the Mac's certificate;
/// AVPlayer on its own would refuse the Mac's self-signed one on the home network.
final class StudioStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let chunk: Int64 = 2 << 20
    let api: API
    let path: String
    init(api: API, path: String) { self.api = api; self.path = path }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        Task { await self.answer(request) }
        return true
    }

    func answer(_ request: AVAssetResourceLoadingRequest) async {
        let start = request.dataRequest.map { $0.currentOffset != 0 ? $0.currentOffset : $0.requestedOffset } ?? 0
        // Answer at most a couple of megabytes at a time; the player asks again for the rest.
        var length = Self.chunk
        if let data = request.dataRequest, !data.requestsAllDataToEndOfResource { length = min(Int64(data.requestedLength), Self.chunk) }
        if request.contentInformationRequest != nil && request.dataRequest == nil { length = 2 }
        do {
            let (data, response) = try await api.range(path, from: start, length: length)
            if let info = request.contentInformationRequest {
                info.contentType = "public.mpeg-4"
                info.isByteRangeAccessSupported = true
                if let range = response.value(forHTTPHeaderField: "Content-Range"), let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                    info.contentLength = total
                }
            }
            request.dataRequest?.respond(with: data)
            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
    }
}

struct StudioLink: Decodable { var url: String }

extension API {
    /// True when the Mac is reached any way but the home network: Tailscale, or a public address (a Funnel).
    var awayFromHome: Bool {
        guard let host = URL(string: base)?.host else { return false }
        if host == "localhost" || host.hasSuffix(".local") { return false }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return true }
        return !(parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1])))
    }

    /// Part of a file the Mac serves in ranges (a signed studio link).
    func range(_ path: String, from start: Int64, length: Int64) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: base + path) else { throw APIError.message("连接地址无效") }
        var req = URLRequest(url: url)
        req.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else { try check(response, data); throw APIError.message("视频读取失败") }
        return (data, http)
    }
}

/// A video's first frame, made small on the Mac.
struct StudioThumb: View {
    @EnvironmentObject var store: AppStore
    var path: String
    @State private var image: Image?
    var body: some View {
        Color.subtleFill
            .overlay {
                if let image { image.resizable().aspectRatio(contentMode: .fill) } else { Image(systemName: "film").font(.system(size: 20, weight: .light)).foregroundStyle(Color.inkFaint) }
            }
            .overlay(alignment: .bottomLeading) {
                Image(systemName: "play.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.45)).padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.hairline))
            .task(id: path) { if let api = store.api { image = await StudioFiles.shared.thumbnail(path, api: api) } }
    }
}

/// Pictures and videos fetched from the studio, kept for as long as the app runs.
@MainActor final class StudioFiles {
    static let shared = StudioFiles()
    private var thumbs: [String: Image] = [:]
    private var videos: [String: URL] = [:]

    static func query(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? path
    }

    func thumbnail(_ path: String, api: API) async -> Image? {
        if let image = thumbs[path] { return image }
        guard let data = try? await api.data("/api/studio/thumbnail?size=320&path=" + Self.query(path)),
              let source = CGImageSourceCreateWithData(data as CFData, nil), let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let image = Image(decorative: cg, scale: 1)
        thumbs[path] = image
        return image
    }

    func video(_ path: String, api: API) async throws -> URL {
        if let url = videos[path], FileManager.default.fileExists(atPath: url.path) { return url }
        let data = try await api.data("/api/studio/file?path=" + Self.query(path), timeout: 600)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("JurvisStudio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
        try data.write(to: url, options: .atomic)
        videos[path] = url
        return url
    }
}

// MARK: - What the engine sends

struct StudioState: Decodable, Equatable {
    var running: Bool
    var job: StudioJob?
    var queue: [StudioQueued]
    var videos: [StudioGroup]
}
struct StudioJob: Decodable, Equatable {
    static let busy: Set<String> = ["queued", "planning", "rendering", "joining"]
    var id: String; var kind: String; var state: String; var phase: String
    var story: String?
    var shots: [StudioShot]
    var finished: Double?
    var label: String {
        let text = (story?.isEmpty == false ? story : shots.first?.summary) ?? ""
        return String(text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).prefix(60))
    }
}
struct StudioShot: Decodable, Equatable {
    var title: String; var summary: String?; var state: String; var error: String?
    var step: StepState {
        switch state {
        case "done": return .done
        case "run": return .running
        case "error": return .failed
        case "writing": return .waiting
        default: return .pending
        }
    }
}
struct StudioQueued: Decodable, Equatable, Identifiable { var id: String; var kind: String; var count: Int; var label: String }
struct StudioFile: Decodable, Equatable { var path: String; var size: Int; var time: Double; var text: String }
struct StudioClip: Decodable, Equatable, Identifiable {
    var path: String; var size: Int; var time: Double; var n: Int; var title: String; var text: String
    var id: String { path }
}
struct StudioGroup: Decodable, Equatable, Identifiable {
    var id: String; var kind: String; var film: StudioFile?; var clips: [StudioClip]; var time: Double; var text: String
    var cover: (path: String, text: String) { film.map { ($0.path, $0.text) } ?? (clips.first?.path ?? "", clips.first?.text ?? "") }
    var caption: String {
        let words = StudioStyle.plain(text.isEmpty ? (clips.first.map { $0.title + " " + $0.text } ?? "") : text)
        return words.isEmpty ? "没有记录提示词" : words
    }
}
struct StudioAccepted: Decodable { var id: String }
struct StudioStopped: Decodable { var ok: Bool; var cancelled: Int }
