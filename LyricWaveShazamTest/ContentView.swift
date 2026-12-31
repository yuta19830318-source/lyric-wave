import SwiftUI
import ShazamKit
import AVFoundation
import WebKit

struct LyricLine: Identifiable {
    let id = UUID()
    let time: Double
    let text: String
}

final class Recognizer: NSObject, ObservableObject, SHSessionDelegate {
    @Published var running = false
    @Published var status = "停止中"
    @Published var title = ""
    @Published var artist = ""
    @Published var artworkURL: URL?
    @Published var lines: [LyricLine] = []
    @Published var position: Double = 0
    @Published var calibration: Double = 0.5 {
        didSet { if !currentKey.isEmpty { UserDefaults.standard.set(calibration, forKey: "calib:" + currentKey) } }
    }
    @Published var youtubeID: String?
    @Published var youtubeStart: Int = 0

    private let session = SHSession()
    private let engine = AVAudioEngine()
    private var anchorOffset: Double = 0
    private var anchorDate = Date()
    private var timer: Timer?
    private var currentKey = ""

    override init() {
        super.init()
        session.delegate = self
    }

    var currentIndex: Int {
        let pos = position + calibration
        return lines.lastIndex(where: { $0.time <= pos }) ?? -1
    }
    var previousLine: String {
        let idx = currentIndex
        return idx > 0 ? lines[idx - 1].text : ""
    }
    var currentLine: String {
        currentIndex >= 0 ? lines[currentIndex].text : ""
    }
    var hue: Double {
        let seed = abs((title + artist).hashValue % 360)
        return Double((seed + max(currentIndex, 0) * 18) % 360) / 360.0
    }

    func toggle() { running ? stop() : start() }

    private func start() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else { self.status = "マイク許可が必要です"; return }
                self.begin()
            }
        }
    }

    private func begin() {
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.record, mode: .measurement)
            try s.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
                self?.session.matchStreamingBuffer(buffer, at: time)
            }
            engine.prepare()
            try engine.start()
            running = true
            status = "認識中…"
            UIApplication.shared.isIdleTimerDisabled = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, !self.title.isEmpty else { return }
                self.position = self.anchorOffset + Date().timeIntervalSince(self.anchorDate)
            }
        } catch {
            status = "開始失敗: \(error.localizedDescription)"
        }
    }

    private func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        timer?.invalidate()
        running = false
        status = "停止中"
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        guard let item = match.mediaItems.first else { return }
        let offset = item.predictedCurrentMatchOffset
        let newTitle = item.title ?? ""
        let newArtist = item.artist ?? ""
        DispatchQueue.main.async {
            let key = "\(newArtist)|\(newTitle)"
            if key != self.currentKey {
                self.currentKey = key
                self.calibration = UserDefaults.standard.object(forKey: "calib:" + key) as? Double ?? 0.5
                self.title = newTitle
                self.artist = newArtist
                self.artworkURL = item.artworkURL
                self.lines = []
                self.anchorOffset = offset
                self.anchorDate = Date()
                self.position = offset
                self.status = "歌詞取得中…"
                self.fetchLyrics(title: newTitle, artist: newArtist)
                self.youtubeID = nil
                self.fetchYouTube(title: newTitle, artist: newArtist, offset: offset)
            } else {
                // 同じ曲: 位置をなめらかに補正
                let predicted = self.anchorOffset + Date().timeIntervalSince(self.anchorDate)
                let diff = offset - predicted
                if abs(diff) > 2 {
                    self.anchorOffset = offset
                } else {
                    self.anchorOffset = predicted + diff * 0.5
                }
                self.anchorDate = Date()
            }
        }
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {}


    private func fetchYouTube(title: String, artist: String, offset: Double) {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/search?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20240101.00.00"]],
            "query": "\(artist) \(title) official"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else { return }
            var found: String?
            if let range = text.range(of: "\"videoId\": \"") {
                let rest = text[range.upperBound...]
                if let end = rest.firstIndex(of: "\"") { found = String(rest[..<end]) }
            }
            DispatchQueue.main.async {
                if self.currentKey == "\(artist)|\(title)", let found {
                    self.youtubeStart = max(0, Int(offset))
                    self.youtubeID = found
                }
            }
        }.resume()
    }

    private func fetchLyrics(title: String, artist: String) {
        // 表記ゆれ対策：括弧・feat・Remaster等を落とした候補も試す
        func clean(_ t: String) -> String {
            var v = t
            for p in ["\\s*\\([^)]*\\)", "\\s*\\[[^]]*\\]", "\\s*-\\s*.*[Rr]emaster.*", "\\s*feat\\..*", "\\s*\\(feat[^)]*\\)"] {
                v = v.replacingOccurrences(of: p, with: "", options: .regularExpression)
            }
            return v.trimmingCharacters(in: .whitespaces)
        }
        let queries = [
            (title, artist),
            (clean(title), artist),
            (clean(title), clean(artist)),
            (clean(title), ""),
            (title, "")
        ]
        tryLyrics(queries: queries, index: 0, title: title, artist: artist)
    }

    private func tryLyrics(queries: [(String, String)], index: Int, title: String, artist: String) {
        guard index < queries.count else { return }
        let (t, a) = queries[index]
        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        comps.queryItems = [URLQueryItem(name: "track_name", value: t)]
        if !a.isEmpty { comps.queryItems?.append(URLQueryItem(name: "artist_name", value: a)) }
        guard let url = comps.url else { return }
        var req = URLRequest(url: url)
        req.setValue("LYRIC WAVE (personal DJ app)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self else { return }
            var parsed: [LyricLine] = []
            if let data,
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                // アーティスト名が一致するものを優先し、同名異曲を避ける
                let sorted = arr.sorted { x, y in
                    func score(_ o: [String: Any]) -> Int {
                        let an = (o["artistName"] as? String ?? "").lowercased()
                        let tn = (o["trackName"] as? String ?? "").lowercased()
                        var sc = 0
                        if !artist.isEmpty && an.contains(artist.lowercased()) { sc += 10 }
                        if !artist.isEmpty && artist.lowercased().contains(an) && !an.isEmpty { sc += 8 }
                        if tn == title.lowercased() { sc += 5 }
                        return sc
                    }
                    return score(x) > score(y)
                }
                for obj in sorted {
                    let an = (obj["artistName"] as? String ?? "").lowercased()
                    if !artist.isEmpty && !an.isEmpty && !an.contains(artist.lowercased()) && !artist.lowercased().contains(an) {
                        continue
                    }
                    if let synced = obj["syncedLyrics"] as? String, !synced.isEmpty {
                        parsed = Self.parseLRC(synced)
                        if !parsed.isEmpty { break }
                    }
                }
            }
            if parsed.isEmpty {
                self.tryLyrics(queries: queries, index: index + 1, title: title, artist: artist)
                return
            }
            DispatchQueue.main.async {
                if self.currentKey == "\(artist)|\(title)" {
                    self.lines = parsed
                    self.status = "再生中"
                }
            }
        }.resume()
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = String(line[line.index(after: line.startIndex)..<close])
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
            let body = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {
                result.append(LyricLine(time: m * 60 + s, text: body))
            }
        }
        return result.sorted { $0.time < $1.time }
    }
}

struct ContentView: View {
    @StateObject private var r = Recognizer()
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let fontSize = min(geo.size.width, geo.size.height) * (landscape ? 0.13 : 0.11)
            ZStack {
                LinearGradient(
                    colors: [
                        Color(hue: r.hue, saturation: 0.75, brightness: 0.38),
                        Color.black
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 1.2), value: r.hue)

                if let url = r.artworkURL {
                    AsyncImage(url: url) { img in
                        img.resizable().scaledToFill()
                    } placeholder: { Color.clear }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .blur(radius: 70)
                    .opacity(0.55)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    Color.black.opacity(0.45).ignoresSafeArea().allowsHitTesting(false)
                }

                VStack {
                    HStack {
                        Button(r.running ? "停止" : "認識開始") { r.toggle() }
                            .buttonStyle(.borderedProminent)
                        Text(r.status).foregroundStyle(.gray).font(.footnote)
                        Spacer()
                        Button("-0.5") { r.calibration -= 0.5 }
                        Text(String(format: "%+.1f", r.calibration)).foregroundStyle(.gray)
                        Button("+0.5") { r.calibration += 0.5 }
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .opacity(showControls ? 1 : 0)
                    .animation(.easeInOut(duration: 0.4), value: showControls)

                    Spacer()

                    if !r.title.isEmpty && r.currentLine.isEmpty {
                        VStack(spacing: 16) {
                            if let url = r.artworkURL {
                                AsyncImage(url: url) { img in img.resizable().scaledToFill() } placeholder: { Color.gray }
                                .frame(width: min(geo.size.height * 0.58, geo.size.width * 0.55), height: min(geo.size.height * 0.58, geo.size.width * 0.55))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .shadow(radius: 20)
                            }
                            Text(r.title).foregroundStyle(.white).font(.system(size: 60, weight: .bold)).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.5)
                            Text(r.artist).foregroundStyle(.white.opacity(0.8)).font(.system(size: 38)).lineLimit(1).minimumScaleFactor(0.5)
                        }
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity, maxHeight: geo.size.height * 0.85)
                        .transition(.opacity)
                    } else {
                    AnimatedLyric(previous: r.previousLine, text: r.currentLine.isEmpty ? (r.title.isEmpty ? "LYRIC WAVE" : "") : r.currentLine,
                                  index: r.currentIndex,
                                  baseSize: fontSize)
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity, maxHeight: geo.size.height * 0.55)
                    }

                    Spacer()

                    HStack(alignment: .bottom, spacing: 12) {
                        if let url = r.artworkURL {
                            AsyncImage(url: url) { img in
                                img.resizable().scaledToFill()
                            } placeholder: { Color.gray }
                            .frame(width: 110, height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        VStack(alignment: .leading) {
                            Text(r.title).foregroundStyle(.white).font(.system(size: 30, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                            Text(r.artist).foregroundStyle(.white.opacity(0.75)).font(.system(size: 22)).lineLimit(1).minimumScaleFactor(0.6)
                        }
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 10)
                    .opacity(!r.title.isEmpty && r.currentLine.isEmpty ? 0 : 1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                showControls.toggle()
                scheduleHide()
            }
            .onAppear { scheduleHide() }
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard showControls else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled {
                await MainActor.run { showControls = false }
            }
        }
    }
}



struct GeometryLayer: View {
    let seed: Int
    @State private var rotate = false
    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(0..<4, id: \.self) { i in
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        .frame(width: geo.size.width * (0.35 + Double(i) * 0.22))
                        .offset(x: geo.size.width * 0.18, y: -geo.size.height * 0.08)
                }
                ForEach(0..<24, id: \.self) { i in
                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: 1, height: geo.size.height * 0.42)
                        .offset(y: -geo.size.height * 0.21)
                        .rotationEffect(.degrees(Double(i) * 15))
                        .offset(x: geo.size.width * 0.18, y: -geo.size.height * 0.08)
                }
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    .frame(width: geo.size.width * 0.5, height: geo.size.width * 0.5)
                    .rotationEffect(.degrees(rotate ? 18 : -8))
                    .offset(x: -geo.size.width * 0.22, y: geo.size.height * 0.1)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .rotationEffect(.degrees(rotate ? 6 : -6))
            .animation(.easeInOut(duration: 9).repeatForever(autoreverses: true), value: rotate)
            .onAppear { rotate = true }
        }
    }
}

struct AnimatedLyric: View {
    var tint: Color { Color(hue: Double((abs(index) * 47) % 360) / 360.0, saturation: 0.55, brightness: 1.0) }
    let previous: String
    let text: String
    let index: Int
    let baseSize: CGFloat
    @State private var shown = false
    var style: Int { let isJP = text.unicodeScalars.contains { $0.value > 0x2FFF }; var v = ((index % 10) + 10) % 10; if v == 2 { v = 0 }; return v }
    var body: some View {
        let chars = Array(text)
        ZStack {
            Group {
                switch style {
                case 0: kinetic(chars)
                case 1: diagonal(chars)
                case 2: vertical(chars)
                case 3: hugeCenter
                case 4: leftRise
                case 5: spaced
                case 6: rightRise
                case 7: outline
                case 8: zoomBlur
                default: bottomBig
                }
            }
            .shadow(color: .black.opacity(0.7), radius: 10, x: 0, y: 2)
        }
        .id(text + String(index))
        .onAppear { shown = false; DispatchQueue.main.async { shown = true } }
    }
    func kinetic(_ chars: [Character]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                Text(String(ch))
                    .font(.custom("HiraMinProN-W6", size: baseSize * (i % 4 == 0 ? 1.25 : 0.92)))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(shown ? Double((i % 3) - 1) * 2 : 10))
                    .offset(y: shown ? Double((i % 3) - 1) * baseSize * 0.06 : 26)
                    .opacity(shown ? 1 : 0)
                    .animation(.spring(response: 0.45, dampingFraction: 0.75).delay(Double(i) * 0.05), value: shown)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.3)
    }
    func diagonal(_ chars: [Character]) -> some View {
        let mid = max(1, chars.count / 2)
        return VStack(alignment: .leading, spacing: -baseSize * 0.08) {
            Text(String(chars.prefix(mid)))
                .offset(x: shown ? 0 : -30, y: shown ? 0 : 18).opacity(shown ? 1 : 0)
            if chars.count > mid {
                Text(String(chars.dropFirst(mid)))
                    .offset(x: shown ? baseSize * 0.9 : baseSize * 0.9 + 30, y: shown ? -baseSize * 0.12 : 6)
                    .opacity(shown ? 1 : 0)
            }
        }
        .font(.custom("HiraMinProN-W6", size: baseSize))
        .foregroundStyle(.white)
        .scaleEffect(shown ? 1.06 : 0.96)
        .animation(.easeOut(duration: 0.9), value: shown)
        .lineLimit(1).minimumScaleFactor(0.35)
    }
    func vertical(_ chars: [Character]) -> some View {
        HStack(alignment: .top, spacing: baseSize * 0.3) {
            VStack(spacing: 2) {
                ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                    Text(String(ch))
                        .opacity(shown ? 1 : 0)
                        .offset(y: shown ? 0 : 14)
                        .animation(.easeOut(duration: 0.45).delay(Double(i) * 0.045), value: shown)
                }
            }
            Rectangle().fill(Color.white.opacity(0.8)).frame(width: 2, height: shown ? baseSize * 3 : 0)
                .animation(.easeOut(duration: 0.8), value: shown)
        }
        .font(.custom("HiraMinProN-W6", size: min(baseSize * 0.62, 560 / CGFloat(max(chars.count,1)))))
        .foregroundStyle(.white)
    }
    var hugeCenter: some View {
        Text(text)
            .font(.custom("HiraMinProN-W6", size: baseSize * 1.45))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .scaleEffect(shown ? 1.05 : 0.9)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 1.0), value: shown)
            .lineLimit(2).minimumScaleFactor(0.3)
    }
    var leftRise: some View {
        Text(text)
            .font(.custom("HiraMinProN-W6", size: baseSize))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(y: shown ? 0 : 40)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.8), value: shown)
            .lineLimit(2).minimumScaleFactor(0.35)
    }
    var spaced: some View {
        Text(text)
            .font(.custom("HiraMinProN-W3", size: baseSize * 0.95))
            .kerning(shown ? 8 : 0)
            .foregroundStyle(.white)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 1.1), value: shown)
            .lineLimit(2).minimumScaleFactor(0.3)
    }

    var rightRise: some View {
        Text(text)
            .font(.custom("HiraMinProN-W6", size: baseSize))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .multilineTextAlignment(.trailing)
            .offset(y: shown ? 0 : -40)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.8), value: shown)
            .lineLimit(2).minimumScaleFactor(0.35)
    }
    var outline: some View {
        ZStack {
            Text(text).font(.custom("HiraMinProN-W6", size: baseSize * 1.2))
                .foregroundStyle(.clear)
                .overlay(Text(text).font(.custom("HiraMinProN-W6", size: baseSize * 1.2)).foregroundStyle(.white.opacity(0.25)).offset(x: 3, y: 3))
            Text(text).font(.custom("HiraMinProN-W6", size: baseSize * 1.2)).foregroundStyle(.white)
        }
        .multilineTextAlignment(.center)
        .opacity(shown ? 1 : 0)
        .animation(.easeIn(duration: 0.6), value: shown)
        .lineLimit(2).minimumScaleFactor(0.3)
    }
    var zoomBlur: some View {
        Text(text)
            .font(.custom("HiraMinProN-W6", size: baseSize * 1.15))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .blur(radius: shown ? 0 : 18)
            .scaleEffect(shown ? 1 : 1.25)
            .opacity(shown ? 1 : 0)
            .animation(.easeOut(duration: 0.9), value: shown)
            .lineLimit(2).minimumScaleFactor(0.3)
    }
    var bottomBig: some View {
        Text(text)
            .font(.system(size: baseSize * 1.1, weight: .heavy, design: .rounded))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(y: shown ? baseSize * 0.8 : baseSize * 1.6)
            .opacity(shown ? 1 : 0)
            .animation(.spring(response: 0.6, dampingFraction: 0.8), value: shown)
            .lineLimit(2).minimumScaleFactor(0.3)
    }
}


struct FlowText: View {
    let chars: [Character]
    let shown: Bool
    let align: HorizontalAlignment
    var body: some View {
        // 行全体を中央に置き、文字ごとに遅延フェード
        Text(chars.enumerated().reduce(AttributedString("")) { acc, pair in
            var a = acc
            var part = AttributedString(String(pair.element))
            part.foregroundColor = .white.opacity(shown ? 1 : 0)
            a += part
            return a
        })
        .multilineTextAlignment(align == .leading ? .leading : (align == .trailing ? .trailing : .center))
        .animation(.easeOut(duration: 0.5), value: shown)
    }
}

struct YouTubeBackground: UIViewRepresentable {
    let videoID: String
    let start: Int
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var lastID: String? }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        context.coordinator.lastID = videoID
        load(web)
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {
        if context.coordinator.lastID != videoID { context.coordinator.lastID = videoID; load(web) }
    }
    private func load(_ web: WKWebView) {
        let html = """
        <html><head><meta name=viewport content='width=device-width,initial-scale=1'>
        <style>body{margin:0;background:#000;overflow:hidden}iframe{width:100vw;height:100vh;border:0;filter:blur(6px) brightness(0.7);transform:scale(1.15)}</style></head>
        <body><iframe src='https://www.youtube.com/embed/\(videoID)?autoplay=1&mute=1&controls=0&playsinline=1&start=\(start)&rel=0&origin=https://www.youtube.com' allow='autoplay; encrypted-media' referrerpolicy='strict-origin-when-cross-origin'></iframe></body></html>
        """
        web.loadHTMLString(html, baseURL: URL(string: "https://www.youtube.com"))
    }
}
