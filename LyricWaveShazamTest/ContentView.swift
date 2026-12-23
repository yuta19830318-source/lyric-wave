import SwiftUI
import ShazamKit
import AVFoundation

final class Recognizer: NSObject, ObservableObject, SHSessionDelegate {
    @Published var status = "停止中"
    @Published var title = "-"
    @Published var artist = "-"
    @Published var offset = "-"
    @Published var log: [String] = []

    private let session = SHSession()
    private let engine = AVAudioEngine()
    private var running = false

    override init() {
        super.init()
        session.delegate = self
    }

    func toggle() {
        running ? stop() : start()
    }

    private func start() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else {
                    self.status = "マイク許可が必要です"
                    return
                }
                self.begin()
            }
        }
    }

    private func begin() {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement)
            try audioSession.setActive(true)

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
                self?.session.matchStreamingBuffer(buffer, at: time)
            }
            engine.prepare()
            try engine.start()
            running = true
            status = "認識中… スピーカーで曲を流してください"
        } catch {
            status = "開始失敗: \(error.localizedDescription)"
        }
    }

    private func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        status = "停止中"
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        guard let item = match.mediaItems.first else { return }
        let seconds = match.predictedCurrentMatchOffset
        DispatchQueue.main.async {
            self.title = item.title ?? "(タイトルなし)"
            self.artist = item.artist ?? "(アーティストなし)"
            self.offset = String(format: "%.2f 秒", seconds)
            let line = "\(self.artist) / \(self.title) / offset \(self.offset)"
            if self.log.first != line {
                self.log.insert(line, at: 0)
            }
            self.status = "認識しました"
        }
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        DispatchQueue.main.async {
            if let error {
                self.status = "エラー: \(error.localizedDescription)"
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var recognizer = Recognizer()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("LYRIC WAVE Shazamテスト")
                .font(.title2.bold())

            Button(recognizer.status.hasPrefix("認識中") ? "停止" : "認識開始") {
                recognizer.toggle()
            }
            .buttonStyle(.borderedProminent)

            Text(recognizer.status)
                .foregroundStyle(.secondary)

            Group {
                Text("曲名: \(recognizer.title)")
                Text("アーティスト: \(recognizer.artist)")
                Text("曲内位置(offset): \(recognizer.offset)")
            }
            .font(.headline)

            Divider()
            Text("テスト対象: 粉雪 / 白い恋人達 / 雪國")
                .font(.subheadline)
            Text("別スピーカーで流して、3曲とも拾えるかとoffsetが出るか確認してください。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            List(recognizer.log, id: \.self) { line in
                Text(line).font(.footnote)
            }
        }
        .padding()
    }
}
