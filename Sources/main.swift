import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AVFoundation
import CoreMedia
import CryptoKit

let whisperPath = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/whisper-cli").path
struct ModelSpec: Identifiable {
    let id: String
    let label: String
    let size: String
    let hash: String
    var filename: String { "ggml-\(id).bin" }
    var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/0b364b566045a405be7225ee1e415a073e04da77/\(filename)")! }
}
let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("廣東話字幕/Models")
let models: [ModelSpec] = [
    ModelSpec(id: "large-v3-turbo", label: "Large-v3-turbo（預設）", size: "1.62 GB", hash: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"),
    ModelSpec(id: "large-v3-turbo-q5_0", label: "Large-v3-turbo Q5（省空間）", size: "574 MB", hash: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
    ModelSpec(id: "large-v3", label: "Large-v3（完整模型）", size: "3.10 GB", hash: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2"),
    ModelSpec(id: "medium", label: "Medium", size: "1.53 GB", hash: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208"),
    ModelSpec(id: "small", label: "Small", size: "488 MB", hash: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"),
    ModelSpec(id: "qwen-cloud", label: "Qwen3-ASR（雲端 API）", size: "需 API Key", hash: "")
]

let defaultNames = "芒向編輯部\n許San\n義德臺仰"
let defaultRules = "望向編輯部 => 芒向編輯部\n網向編輯部 => 芒向編輯部"
let defaultSuspects = "許傘 => 許San\n許散 => 許San\n易得台仰 => 義德臺仰\n易得抬仰 => 義德臺仰"
enum OutputScript: String {
    case traditional, simplified, both
}

struct Settings {
    let outputScript: OutputScript
    let names: String
    let rules: String
    let suspects: String
}

struct Job: Identifiable {
    let id = UUID()
    let url: URL
    var status = "等候處理"
    var output: URL? = nil
    var outputs: [URL] = []
    var progress: Double? = nil
    var review: URL? = nil
    var finished = false
}

@MainActor final class AppModel: ObservableObject {
    @Published var jobs: [Job] = []
    @Published var busy = false
    @Published var hover = false
    @Published var error: String? = nil
    @Published var setupRunning = false
    @Published var setupMessage = "正在檢查辨識引擎及模型…"
    @Published var setupProgress: Double? = nil
    @Published var setupError: String? = nil
    @Published var selectedModelID: String = {
        let value = UserDefaults.standard.string(forKey: "selectedModelID") ?? "large-v3-turbo"
        return models.contains(where: { $0.id == value }) ? value : "large-v3-turbo"
    }()
    @Published var modelSizes: [String: Int64] = [:]
    @Published var activeModelID: String? = nil
    @Published var preparingModelID: String? = nil
    private var modelPath: String? = nil
    private var readyModelID: String? = nil
    private var setupStarted = false
    private var activeCancellation: JobCancellation? = nil
    @Published var cancelling = false

    func clearProgress() {
        jobs.removeAll()
        if let cancellation = activeCancellation {
            cancelling = true
            cancellation.cancel()
        }
    }

    func retry(_ job: Job) { add([job.url]) }

    func selectModel(_ id: String) {
        guard id != selectedModelID, models.contains(where: { $0.id == id }) else { return }
        selectedModelID = id
        UserDefaults.standard.set(id, forKey: "selectedModelID")
        if UserDefaults.standard.string(forKey: "deletedModelID") == id { UserDefaults.standard.removeObject(forKey: "deletedModelID") }
        modelPath = nil; readyModelID = nil; setupError = nil; setupStarted = false
        if setupRunning { setupMessage = "目前下載完成後，會準備所選模型…"; setupProgress = nil }
        else { startSetup() }
    }

    func refreshModels() {
        var sizes: [String: Int64] = [:]
        for spec in models {
            let url = modelDirectory.appendingPathComponent(spec.filename)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber {
                sizes[spec.id] = size.int64Value
            }
        }
        modelSizes = sizes
    }

    func deleteModel(_ spec: ModelSpec) throws {
        guard activeModelID != spec.id, preparingModelID != spec.id else { throw SubError(message: "此模型正在使用或準備，請稍後再試。") }
        let url = modelDirectory.appendingPathComponent(spec.filename)
        guard modelSizes[spec.id] != nil, FileManager.default.fileExists(atPath: url.path) else { refreshModels(); throw SubError(message: "找不到此 App 下載的模型。") }
        try FileManager.default.removeItem(at: url)
        refreshModels()
        if selectedModelID == spec.id && modelPath == url.path {
            modelPath = nil; readyModelID = nil; setupStarted = true
            UserDefaults.standard.set(spec.id, forKey: "deletedModelID")
            setupMessage = "所選模型已刪除；需要時可重新下載。"
            setupError = "模型未安裝。"
        }
    }

    func startSetup(force: Bool = false) {
        if force { UserDefaults.standard.removeObject(forKey: "deletedModelID") }
        if !force && UserDefaults.standard.string(forKey: "deletedModelID") == selectedModelID {
            setupStarted = true; setupMessage = "所選模型已刪除；需要時可重新下載。"; setupError = "模型未安裝。"; return
        }
        guard !setupRunning, let spec = models.first(where: { $0.id == selectedModelID }) else { return }
        if spec.id == "qwen-cloud" {
            setupStarted = true; readyModelID = spec.id; modelPath = nil; setupProgress = nil; setupError = nil
            setupMessage = "Qwen 雲端：請於字幕設定儲存 API Key。"
            processNext(); return
        }
        if readyModelID == spec.id && modelPath != nil { return }
        setupStarted = true
        setupRunning = true; preparingModelID = spec.id; setupError = nil; setupProgress = nil
        setupMessage = "正在檢查 \(spec.label)…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let model = try prepareModel(spec) { message, progress in
                    DispatchQueue.main.async {
                        guard self.selectedModelID == spec.id else { return }
                        self.setupMessage = message; self.setupProgress = progress
                    }
                }
                DispatchQueue.main.async {
                    self.setupRunning = false; self.preparingModelID = nil; self.setupProgress = nil; self.refreshModels()
                    guard self.selectedModelID == spec.id else { self.startSetup(); return }
                    self.modelPath = model.path; self.readyModelID = spec.id
                    self.setupMessage = "已準備好：\(spec.label)"
                    self.processNext()
                }
            } catch {
                DispatchQueue.main.async {
                    self.setupRunning = false; self.preparingModelID = nil; self.setupProgress = nil; self.refreshModels()
                    guard self.selectedModelID == spec.id else { self.startSetup(); return }
                    self.setupMessage = "模型未準備好"; self.setupError = error.localizedDescription
                    self.processNext()
                }
            }
        }
    }

    func add(_ urls: [URL]) {
        var invalid = false
        for original in urls {
            let url = original.standardizedFileURL
            guard ["mp4", "mp3", "srt"].contains(url.pathExtension.lowercased()) else { invalid = true; continue }
            guard !jobs.contains(where: { $0.url == url && !$0.finished }) else { continue }
            jobs.append(Job(url: url))
        }
        if invalid { error = "請選擇 MP4、MP3 或 SRT 檔案。" }
        processNext()
    }

    func choose(subtitles: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = subtitles ? "選擇 SRT 字幕" : "選擇影片或音訊"
        panel.allowedContentTypes = subtitles ? [UTType(filenameExtension: "srt") ?? .plainText] : [.mpeg4Movie, .mp3]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func processNext() {
        guard !busy, let index = jobs.firstIndex(where: { $0.status == "等候處理" }) else { return }
        let candidate = jobs[index].url
        let needsModel = candidate.pathExtension.lowercased() != "srt"
        if needsModel && (readyModelID != selectedModelID || (selectedModelID != "qwen-cloud" && modelPath == nil)) {
            if !setupStarted { startSetup() }
            return
        }
        let cloud = selectedModelID == "qwen-cloud"
        let cloudRegion = UserDefaults.standard.string(forKey: "qwenRegion") ?? "singapore"
        let selectedModel = modelPath ?? ""
        let cancellation = JobCancellation()
        activeCancellation = cancellation
        busy = true
        activeModelID = needsModel ? selectedModelID : nil
        let id = jobs[index].id
        let input = jobs[index].url
        let isSubtitle = input.pathExtension.lowercased() == "srt"
        jobs[index].status = isSubtitle ? "正在修正字幕…" : "正在準備音訊…"
        let defaults = UserDefaults.standard
        let settings = Settings(outputScript: OutputScript(rawValue: defaults.string(forKey: "outputScript") ?? "traditional") ?? .traditional,
                                names: defaults.string(forKey: "names") ?? defaultNames,
                                rules: defaults.string(forKey: "rules") ?? defaultRules,
                                suspects: defaults.string(forKey: "suspects") ?? defaultSuspects)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result: (url: URL, outputs: [URL], review: URL, warning: Bool)
                if isSubtitle { result = try reviseSRT(input, settings: settings, cancellation: cancellation) }
                else if cloud {
                    guard let key = try keychainRead(), !key.isEmpty else { throw SubError(message: "請先在「字幕設定 → Qwen API」儲存 API Key。") }
                    result = try transcribeQwen(input, settings: settings, apiKey: key, region: cloudRegion, cancellation: cancellation) { status, progress in
                        DispatchQueue.main.async {
                            if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i].status = status; self.jobs[i].progress = progress }
                        }
                    }
                } else {
                    result = try transcribe(input, settings: settings, modelPath: selectedModel, cancellation: cancellation) { value in
                        DispatchQueue.main.async {
                            if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i].status = "正在辨識廣東話…"; self.jobs[i].progress = value }
                        }
                    }
                }
                DispatchQueue.main.async {
                    if let i = self.jobs.firstIndex(where: { $0.id == id }) {
                        self.jobs[i].status = result.warning ? "完成：偵測到重複字幕，請檢查" : "完成"; self.jobs[i].output = result.url; self.jobs[i].outputs = result.outputs; self.jobs[i].review = result.review; self.jobs[i].progress = 1; self.jobs[i].finished = true
                    }
                    self.activeCancellation = nil; self.cancelling = false; self.busy = false; self.activeModelID = nil; self.processNext()
                }
            } catch {
                DispatchQueue.main.async {
                    if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i].status = "失敗：\(error.localizedDescription)"; self.jobs[i].finished = true }
                    self.activeCancellation = nil; self.cancelling = false; self.busy = false; self.activeModelID = nil; self.processNext()
                }
            }
        }
    }
}

final class JobCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    private var reader: AVAssetReader?
    private var networkTask: URLSessionTask?

    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw SubError(message: "已取消") }
    }
    func launch(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw SubError(message: "已取消") }
        try process.run(); self.process = process
    }
    func setReader(_ reader: AVAssetReader) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw SubError(message: "已取消") }
        self.reader = reader
    }
    func startNetwork(_ task: URLSessionTask) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw SubError(message: "已取消") }
        networkTask = task; task.resume()
    }
    func clearNetwork() { lock.lock(); networkTask = nil; lock.unlock() }
    func clearProcess() { lock.lock(); process = nil; lock.unlock() }
    func clearReader() { lock.lock(); reader = nil; lock.unlock() }
    func commit<T>(_ work: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw SubError(message: "已取消") }
        return try work()
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        reader?.cancelReading()
        networkTask?.cancel()
        if let process, process.isRunning { process.terminate() }
    }
}

struct SubError: LocalizedError { let message: String; var errorDescription: String? { message } }
func run(_ executable: String, _ args: [String], log: URL, cancellation: JobCancellation, onProgress: ((Double) -> Void)? = nil) throws {
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let handle = try FileHandle(forWritingTo: log)
    defer { try? handle.close() }
    let p = Process(); p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
    p.standardOutput = handle; p.standardError = handle
    do {
        try cancellation.launch(p)
        defer { cancellation.clearProcess() }
        var last = -1
        let regex = try NSRegularExpression(pattern: "progress\\s*=\\s*(\\d+)%")
        while p.isRunning {
            if let onProgress, let data = try? String(contentsOf: log, encoding: .utf8),
               let match = regex.matches(in: data, range: NSRange(data.startIndex..., in: data)).last,
               let range = Range(match.range(at: 1), in: data), let value = Int(data[range]), value > last {
                last = value
                onProgress(Double(value) / 100.0)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        p.waitUntilExit()
        try cancellation.check()
    } catch { throw SubError(message: "無法啟動程式：\(error.localizedDescription)") }
    if p.terminationStatus != 0 {
        let data = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let tail = data.split(separator: "\n").suffix(3).joined(separator: " ")
        throw SubError(message: tail.isEmpty ? "處理程式出錯" : String(tail.suffix(400)))
    }
}
func transcribe(_ input: URL, settings: Settings, modelPath: String, cancellation: JobCancellation, onProgress: @escaping (Double) -> Void) throws -> (url: URL, outputs: [URL], review: URL, warning: Bool) {
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: whisperPath) else { throw SubError(message: "找不到內置辨識引擎，請重新安裝 App。") }
    guard fm.fileExists(atPath: modelPath) else { throw SubError(message: "找不到所選模型，請重新準備模型。") }
    let temp = fm.temporaryDirectory.appendingPathComponent("CantoSub-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    let wav = temp.appendingPathComponent("audio.wav")
    let log = temp.appendingPathComponent("process.log")
    try extractAudio(input, output: wav, cancellation: cancellation)
    onProgress(0)
    let base = temp.appendingPathComponent("subtitle")
    var args = ["-m", modelPath, "-l", "zh", "-mc", "0", "-pp", "-osrt", "-of", base.path, "-f", wav.path]
    let names = settings.names.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    if !names.isEmpty { args += ["--prompt", "以下是粵語節目，可能提到：" + names.joined(separator: "、") + "。"] }
    try run(whisperPath, args, log: log, cancellation: cancellation, onProgress: onProgress)
    let generated = base.appendingPathExtension("srt")
    guard let content = try? String(contentsOf: generated, encoding: .utf8), !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SubError(message: "沒有產生字幕；請檢查檔案是否包含可辨識的語音。") }
    let traditional = content.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? content
    let checked = processSubtitles(traditional, rules: settings.rules, suspects: settings.suspects, names: settings.names)
    let files = try cancellation.commit { try writeVersions(checked: checked, beside: input, suffix: "", outputScript: settings.outputScript) }
    let blocks = checked.srt.components(separatedBy: "\n\n")
    var previous = "", repeats = 0, warning = false
    for block in blocks {
        let lines = block.components(separatedBy: .newlines)
        let text = lines.dropFirst(2).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && text == previous { repeats += 1 } else { repeats = 0 }
        if repeats >= 2 { warning = true }
        previous = text
    }
    return (files.outputs[0], files.outputs, files.review, warning)
}

func reviseSRT(_ input: URL, settings: Settings, cancellation: JobCancellation) throws -> (url: URL, outputs: [URL], review: URL, warning: Bool) {
    let content: String
    do { content = try String(contentsOf: input, encoding: .utf8) }
    catch { throw SubError(message: "無法讀取 SRT，請確認檔案為 UTF-8 編碼。") }
    let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
    let pattern = "(?m)^\\s*\\d{2,}:\\d{2}:\\d{2}[,.]\\d{3}\\s+-->\\s+\\d{2,}:\\d{2}:\\d{2}[,.]\\d{3}"
    guard normalized.range(of: pattern, options: .regularExpression) != nil else { throw SubError(message: "找不到有效的 SRT 時間碼，請檢查檔案格式。") }
    let traditional = normalized.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? normalized
    let checked = processSubtitles(traditional, rules: settings.rules, suspects: settings.suspects, names: settings.names)
    let files = try cancellation.commit { try writeVersions(checked: checked, beside: input, suffix: "-已修正", outputScript: settings.outputScript) }
    return (files.outputs[0], files.outputs, files.review, false)
}

func writeVersions(checked: (srt: String, report: String), beside input: URL, suffix: String, outputScript: OutputScript) throws -> (outputs: [URL], review: URL) {
    let fm = FileManager.default
    let directory = input.deletingLastPathComponent()
    let stem = input.deletingPathExtension().lastPathComponent + suffix
    var count = 1
    var outputs: [URL] = [], review: URL
    repeat {
        let label = stem + (count == 1 ? "" : " (\(count))")
        outputs = []
        if outputScript != .simplified { outputs.append(directory.appendingPathComponent(label + "-繁體.srt")) }
        if outputScript != .traditional { outputs.append(directory.appendingPathComponent(label + "-简体.srt")) }
        review = directory.appendingPathComponent(label + "-校對.txt")
        count += 1
    } while (outputs + [review]).contains(where: { fm.fileExists(atPath: $0.path) })
    let simplified: String
    if outputScript != .traditional {
        guard let converted = checked.srt.applyingTransform(StringTransform("Hant-Hans"), reverse: false) else {
            throw SubError(message: "無法轉換簡體字幕。")
        }
        simplified = converted
    } else { simplified = "" }
    var created: [URL] = []
    do {
        for output in outputs {
            try (output.lastPathComponent.hasSuffix("-简体.srt") ? simplified : checked.srt).write(to: output, atomically: true, encoding: .utf8)
            created.append(output)
        }
        try checked.report.write(to: review, atomically: true, encoding: .utf8)
        created.append(review)
    } catch {
        for file in created { try? fm.removeItem(at: file) }
        throw SubError(message: "無法儲存字幕或校對報告：\(error.localizedDescription)")
    }
    return (outputs, review)
}

func sha256File(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while true {
        let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
        if data.isEmpty { break }
        hash.update(data: data)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

final class ModelDownload: NSObject, URLSessionDownloadDelegate {
    let destination: URL
    let progress: (Double?) -> Void
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    var completed = false
    init(destination: URL, progress: @escaping (Double?) -> Void) { self.destination = destination; self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, (200...299).contains(response.statusCode) else { throw SubError(message: "模型下載伺服器回應錯誤。") }
            try FileManager.default.moveItem(at: location, to: destination)
            completed = true
        } catch { failure = error }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { failure = error }
        done.signal()
    }
    func download(_ url: URL) throws {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        session.downloadTask(with: url).resume()
        done.wait()
        if let failure { throw failure }
        guard completed else { throw SubError(message: "模型下載未完成。") }
    }
}

func prepareModel(_ spec: ModelSpec, _ progress: @escaping (String, Double?) -> Void) throws -> URL {
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: whisperPath) else { throw SubError(message: "內置辨識引擎缺失，請重新安裝 App。") }
    let check = Process(); check.executableURL = URL(fileURLWithPath: whisperPath); check.arguments = ["--version"]
    check.standardOutput = FileHandle.nullDevice; check.standardError = FileHandle.nullDevice
    do { try check.run(); check.waitUntilExit() } catch { throw SubError(message: "無法啟動內置辨識引擎：\(error.localizedDescription)") }
    guard check.terminationStatus == 0 else { throw SubError(message: "內置辨識引擎無法執行，請重新安裝 App。") }
    let parent = modelDirectory
    let installedModelURL = parent.appendingPathComponent(spec.filename)
    let subtitleEditURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Subtitle Edit/SpeechToText/Cpp/Models/\(spec.id).bin")
    for candidate in [installedModelURL, subtitleEditURL] where fm.fileExists(atPath: candidate.path) {
        progress("正在校驗 \(spec.label)…", nil)
        if (try? sha256File(candidate)) == spec.hash { return candidate }
    }
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let temp = parent.appendingPathComponent(".download-" + UUID().uuidString)
    defer { try? fm.removeItem(at: temp) }
    progress("正在下載 \(spec.label)（約 \(spec.size)）…", 0)
    do { try ModelDownload(destination: temp) { fraction in progress("正在下載 \(spec.label)（約 \(spec.size)）…", fraction) }.download(spec.url) }
    catch { throw SubError(message: "下載模型失敗，請檢查網絡或儲存空間後重試：\(error.localizedDescription)") }
    progress("正在校驗模型…", nil)
    guard try sha256File(temp) == spec.hash else { throw SubError(message: "下載的模型未通過完整性檢查，請重試。") }
    if fm.fileExists(atPath: installedModelURL.path) { try fm.removeItem(at: installedModelURL) }
    try fm.moveItem(at: temp, to: installedModelURL)
    return installedModelURL
}

func extractAudio(_ input: URL, output: URL, cancellation: JobCancellation) throws {
    try cancellation.check()
    let asset = AVURLAsset(url: input)
    guard let track = asset.tracks(withMediaType: .audio).first else { throw SubError(message: "檔案沒有可讀取的音訊。") }
    let reader = try AVAssetReader(asset: asset)
    try cancellation.setReader(reader)
    defer { cancellation.clearReader() }
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    let source = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    guard reader.canAdd(source) else { throw SubError(message: "無法讀取此檔案的音訊。") }
    reader.add(source)
    guard reader.startReading() else { throw SubError(message: reader.error?.localizedDescription ?? "無法開始讀取音訊。") }
    FileManager.default.createFile(atPath: output.path, contents: Data(repeating: 0, count: 44))
    let handle = try FileHandle(forWritingTo: output)
    defer { try? handle.close() }
    try handle.seekToEnd()
    var length: UInt64 = 0
    while let sample = source.copyNextSampleBuffer() {
        try cancellation.check()
        guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
        let count = CMBlockBufferGetDataLength(block)
        var bytes = Data(count: count)
        let result = bytes.withUnsafeMutableBytes { p in CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: p.baseAddress!) }
        guard result == kCMBlockBufferNoErr else { throw SubError(message: "讀取音訊失敗。") }
        length += UInt64(count)
        guard length <= UInt64(UInt32.max - 36) else { throw SubError(message: "音訊太長，無法產生 WAV 暫存檔。") }
        try handle.write(contentsOf: bytes)
    }
    try cancellation.check()
    guard reader.status == .completed else { throw SubError(message: reader.error?.localizedDescription ?? "讀取音訊失敗。") }
    guard length > 0 else { throw SubError(message: "音訊沒有內容。") }
    func word(_ value: UInt32) -> Data { var x = value.littleEndian; return Data(bytes: &x, count: 4) }
    func short(_ value: UInt16) -> Data { var x = value.littleEndian; return Data(bytes: &x, count: 2) }
    var header = Data("RIFF".utf8); header.append(word(UInt32(length) + 36)); header.append(Data("WAVEfmt ".utf8)); header.append(word(16))
    header.append(short(1)); header.append(short(1)); header.append(word(16000)); header.append(word(32000)); header.append(short(2)); header.append(short(16))
    header.append(Data("data".utf8)); header.append(word(UInt32(length)))
    try handle.seek(toOffset: 0); try handle.write(contentsOf: header)
}

struct Pair { let from: String; let to: String }
func parsePairs(_ raw: String) -> [Pair] {
    raw.components(separatedBy: .newlines).compactMap { line in
        let parts = line.components(separatedBy: "=>")
        guard parts.count == 2 else { return nil }
        let left = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let right = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty, left != right else { return nil }
        return Pair(from: left, to: right)
    }
}
func processSubtitles(_ content: String, rules: String, suspects: String, names: String = defaultNames) -> (srt: String, report: String) {
    let mappings = (parsePairs(rules) + parsePairs(suspects)).enumerated().sorted {
        if $0.element.from.count != $1.element.from.count { return $0.element.from.count > $1.element.from.count }
        return $0.offset < $1.offset
    }.map(\.element)
    let chineseNames = names.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { $0.count >= 4 && $0.unicodeScalars.allSatisfy { (0x4e00...0x9fff).contains($0.value) } }
        .sorted { $0.count > $1.count }
    var corrected: [String] = []
    let blocks = content.components(separatedBy: "\n\n").map { block -> String in
        var lines = block.components(separatedBy: "\n")
        guard lines.count >= 3, lines[1].contains(" --> ") else { return block }
        let time = lines[1].components(separatedBy: " --> ").first ?? lines[1]
        let before = lines.dropFirst(2).joined(separator: "\n")
        var after = "", remaining = before[...]
        while !remaining.isEmpty {
            if let pair = mappings.first(where: { remaining.range(of: $0.from, options: [.anchored, .caseInsensitive]) != nil }),
               let range = remaining.range(of: pair.from, options: [.anchored, .caseInsensitive]) {
                after += pair.to
                remaining = remaining[range.upperBound...]
                continue
            }
            if let exactName = chineseNames.first(where: { remaining.hasPrefix($0) }) {
                after += exactName; remaining.removeFirst(exactName.count)
                continue
            }
            let candidates = chineseNames.filter { name in
                let target = Array(name)
                guard remaining.count >= target.count else { return false }
                let candidate = Array(remaining.prefix(target.count))
                return candidate.allSatisfy { $0.unicodeScalars.allSatisfy { (0x4e00...0x9fff).contains($0.value) } }
                    && zip(candidate, target).filter { $0 != $1 }.count == 1
            }
            if let name = candidates.first {
                after += name; remaining.removeFirst(name.count)
            } else { after.append(remaining.removeFirst()) }
        }
        if before != after { corrected.append("[\(time)]\n原文：\(before)\n替換後：\(after)") }
        lines.replaceSubrange(2..., with: after.components(separatedBy: "\n"))
        return lines.joined(separator: "\n")
    }
    let report = "字幕校對報告\n\n已按設定及相似名稱自動替換；相似字詞可能被錯誤替換，請對照原音檢查。Whisper 漏聽或其他錯字未必能被發現。\n\n自動替換（\(corrected.count) 段）\n" + (corrected.isEmpty ? "沒有。" : corrected.joined(separator: "\n\n")) + "\n"
    return (blocks.joined(separator: "\n\n"), report)
}

struct QwenSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("qwenRegion") private var region = "singapore"
    @State private var stagedRegion = "singapore"
    @State private var key = ""
    @State private var keyExists = false
    @State private var problem: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Qwen API 設定").font(.title2.bold())
            Text("1. 到 QwenCloud 註冊／登入並開通服務。\n2. 在控制台建立按量付費 API Key，地區須與以下選擇相同。\n3. 將按量付費 Key 貼入下方並儲存，然後在辨識模型選擇 Qwen。\n此版本不支援 Token Plan 專用 Key（sk-sp-）。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Link("開啟 QwenCloud 控制台", destination: URL(string: "https://home.qwencloud.com/")!)
                Link("API Key 申請說明", destination: URL(string: "https://docs.qwencloud.com/api-reference/preparation/api-key")!)
            }
            Picker("API 地區", selection: $stagedRegion) {
                Text("新加坡（國際）").tag("singapore")
                Text("北京").tag("beijing")
            }.pickerStyle(.segmented)
            SecureField(keyExists ? "已儲存；留空可保留現有 Key" : "貼上 QwenCloud API Key", text: $key)
                .textFieldStyle(.roundedBorder)
            Text(keyExists ? "API Key 已儲存在此 Mac 的鑰匙圈。" : "API Key 尚未儲存；Key 只存在此 Mac 的鑰匙圈。")
                .font(.caption).foregroundStyle(.secondary)
            Text("雲端模式會上載音訊到所選地區的 Qwen 臨時儲存（最多 48 小時），API 可能收費。提交後清空進度未必取消雲端任務或費用。單個上載上限 1 GB。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if keyExists { Button("移除已儲存 Key") { do { try keychainDelete(); keyExists = false; key = "" } catch { problem = error.localizedDescription } } }
                Spacer()
                Button("取消") { dismiss() }
                Button("儲存") {
                    do {
                        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            guard !value.contains("\n"), !value.contains("\r"), !value.hasPrefix("sk-sp-") else { throw SubError(message: "請輸入按量付費 API Key；此版本不支援 Token Plan Key。") }
                            try keychainSave(value)
                        }
                        region = stagedRegion; dismiss()
                    } catch { problem = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 580)
        .onAppear {
            stagedRegion = region
            do { keyExists = try keychainRead() != nil } catch { problem = error.localizedDescription }
        }
        .alert("Qwen API 設定", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("好") { problem = nil }
        } message: { Text(problem ?? "") }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("outputScript") private var savedOutputScript = "traditional"
    @State private var outputScript = "traditional"
    @AppStorage("names") private var savedNames = defaultNames
    @AppStorage("rules") private var savedRules = defaultRules
    @AppStorage("suspects") private var savedSuspects = defaultSuspects
    @State private var names = ""
    @State private var rules = ""
    @State private var suspects = ""
    @State private var invalid = false
    @State private var showingQwen = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("字幕設定").font(.title2.bold())
                Spacer()
                Button("Qwen API…") { showingQwen = true }
            }
            Picker("輸出字幕", selection: $outputScript) {
                Text("只輸出繁體").tag("traditional")
                Text("只輸出簡體").tag("simplified")
                Text("繁體及簡體").tag("both")
            }.pickerStyle(.segmented)
            Text("簡體版本由修正後的繁體字幕轉換；校對報告使用繁體文字。")
                .font(.caption).foregroundStyle(.secondary)
            Text("辨識提示可提高機會，但無法保證名字一定正確；設定會用於之後開始的檔案。")
                .font(.callout).foregroundStyle(.secondary)
            Text("專有名詞（每行一個）").font(.headline)
            TextEditor(text: $names).font(.body).frame(height: 70).border(Color.gray.opacity(0.35))
            Text("自動替換（每行：錯字 => 正確字）").font(.headline)
            TextEditor(text: $rules).font(.body).frame(height: 80).border(Color.gray.opacity(0.35))
            Text("疑似字詞自動替換（每行：可疑字詞 => 正確名稱）").font(.headline)
            TextEditor(text: $suspects).font(.body).frame(height: 90).border(Color.gray.opacity(0.35))
            Text("與四字或以上中文名稱相差一字的片段亦會自動替換，可能有誤改；請查看校對報告。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("回復預設") { names = defaultNames; rules = defaultRules; suspects = defaultSuspects; outputScript = "traditional" }
                Spacer()
                Button("取消") { dismiss() }
                Button("儲存") {
                    func valid(_ text: String) -> Bool {
                        text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.allSatisfy { parsePairs($0).count == 1 }
                    }
                    guard valid(rules), valid(suspects) else { invalid = true; return }
                    savedNames = names; savedRules = rules; savedSuspects = suspects; savedOutputScript = outputScript; dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 640)
        .sheet(isPresented: $showingQwen) { QwenSettingsView() }
        .onAppear { names = savedNames; rules = savedRules; suspects = savedSuspects; outputScript = ["traditional", "simplified", "both"].contains(savedOutputScript) ? savedOutputScript : "traditional" }
        .alert("格式不正確", isPresented: $invalid) { Button("好") {} } message: { Text("請在每一行使用「錯字 => 正確字」，而且兩邊內容不能相同。") }
    }
}

struct ModelManagerView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pending: ModelSpec? = nil
    @State private var deleteError: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("管理模型").font(.title2.bold())
            Text("刪除不需要的模型可釋放空間。之後可在模型選單重新下載。")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(models.filter { $0.id != "qwen-cloud" }) { spec in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(spec.label).fontWeight(.medium)
                        if let size = model.modelSizes[spec.id] {
                            Text("已下載 · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("此 App 未下載").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if model.activeModelID == spec.id || model.preparingModelID == spec.id {
                        Text("使用或準備中").font(.caption).foregroundStyle(.secondary)
                    } else if model.modelSizes[spec.id] != nil {
                        Button("刪除…") { pending = spec }
                    }
                }.padding(8).background(Color(nsColor: .controlBackgroundColor)).cornerRadius(8)
            }
            Text("只管理此 App 下載的檔案；Subtitle Edit 或其他程式的模型不會被刪除。")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(24).frame(width: 560)
        .onAppear { model.refreshModels() }
        .alert(item: $pending) { spec in
            Alert(title: Text("刪除模型？"), message: Text("將永久刪除 App 下載的「\(spec.label)」模型，以釋放空間。需要時可重新下載。"),
                  primaryButton: .destructive(Text("刪除")) {
                      do { try model.deleteModel(spec) } catch { deleteError = error.localizedDescription }
                  }, secondaryButton: .cancel(Text("取消")))
        }
        .alert("無法刪除模型", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("好") { deleteError = nil }
        } message: { Text(deleteError ?? "") }
    }
}

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3" }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Image(systemName: "captions.bubble.fill").font(.system(size: 34)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("關於中文字幕生成器").font(.title2.bold())
                    Text("版本 v\(version)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("中文字幕生成器讓你將影片或音訊中的廣東話語音轉成 SRT 字幕，亦可修正現有字幕的專有名詞。")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                Label("拖放 MP4 或 MP3，辨識完成後按設定輸出繁體或簡體字幕。", systemImage: "waveform")
                Label("選擇不同 Whisper 模型，並可下載、切換或刪除模型。", systemImage: "square.stack.3d.up")
                Label("拖放現有 SRT，按設定自動修正專有名詞，並產生校對報告。", systemImage: "text.badge.checkmark")
                Label("清空處理進度，或重新辨識並另存新檔。", systemImage: "arrow.clockwise")
            }.font(.callout)
            Text("Whisper 在本機辨識；選用 Qwen API 會上載音訊並可能收費。自動辨識和名稱替換可能有誤，請對照原音和校對報告。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(24).frame(width: 560)
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showingAbout = false
    @State private var showingSettings = false
    @State private var showingModels = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "captions.bubble.fill").font(.system(size: 34)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("中文字幕生成器").font(.system(size: 26, weight: .bold))
                    Text("語音轉字幕，亦可修正現有 SRT").foregroundStyle(.secondary)
                }
                Spacer()
                Button("關於…") { showingAbout = true }
                Button("字幕設定…") { showingSettings = true }
            }
            VStack(spacing: 10) {
                Image(systemName: "arrow.down.doc.fill").font(.system(size: 31)).foregroundStyle(.blue)
                Text("將 MP4、MP3 或 SRT 拖放到這裏").font(.headline)
                Text("支援一次加入多個檔案").font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Button("選擇影片或音訊…") { model.choose() }
                    Button("修正現有 SRT…") { model.choose(subtitles: true) }
                }.padding(.top, 4)
            }
            .frame(maxWidth: .infinity).frame(height: 166)
            .background(model.hover ? Color.accentColor.opacity(0.13) : Color.accentColor.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])))
            .onDrop(of: [UTType.fileURL], isTargeted: $model.hover) { providers in
                for provider in providers {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }; DispatchQueue.main.async { model.add([url]) }
                    }
                }
                return !providers.isEmpty
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Picker("辨識模型", selection: Binding(get: { model.selectedModelID }, set: { model.selectModel($0) })) {
                        ForEach(models) { option in Text("\(option.label) · \(option.size)").tag(option.id) }
                    }.frame(maxWidth: 410, alignment: .leading)
                    Button("管理模型…") { model.refreshModels(); showingModels = true }
                }
                Text(model.selectedModelID == "qwen-cloud" ? "雲端模式會上載音訊至 Qwen，可能收費；暫存最多 48 小時。清空進度不保證取消已提交的雲端任務或收費。" : "切換後用於下一個檔案；未下載的模型會自動下載。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(model.setupMessage).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.setupRunning && model.setupProgress == nil { ProgressView().controlSize(.small) }
                    if model.setupError != nil { Button("下載／重試") { model.startSetup(force: true) }.controlSize(.small) }
                }
                if let progress = model.setupProgress {
                    HStack { ProgressView(value: progress); Text("\(Int(progress * 100))%").font(.caption.monospacedDigit()) }
                }
                if let error = model.setupError { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            }
            HStack {
                Text("處理進度").font(.headline)
                if model.busy { ProgressView().controlSize(.small) }
                if model.cancelling { Text("正在停止…").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("清空全部") { model.clearProgress() }.disabled(model.jobs.isEmpty)
                Text(model.selectedModelID == "qwen-cloud" ? "Qwen 雲端" : "Whisper.cpp").font(.caption).foregroundStyle(.secondary)
            }
            if model.jobs.isEmpty {
                Text("字幕及校對報告會儲存在原檔的資料夾。")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.jobs) { job in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: job.output == nil ? "doc" : "checkmark.circle.fill").foregroundStyle(job.output == nil ? Color.secondary : Color.green)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(job.url.lastPathComponent).lineLimit(1).fontWeight(.medium)
                                    Text(job.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    if let progress = job.progress, job.output == nil {
                                        HStack {
                                            ProgressView(value: progress).progressViewStyle(.linear)
                                            Text("\(Int(progress * 100))%")
                                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                if job.finished {
                                    VStack {
                                        Button(job.url.pathExtension.lowercased() == "srt" ? "重新處理" : "重新辨識") { model.retry(job) }
                                        if let output = job.output { Button("顯示字幕") { NSWorkspace.shared.activateFileViewerSelecting(job.outputs.isEmpty ? [output] : job.outputs) } }
                                        if let review = job.review { Button("開啟校對報告") { NSWorkspace.shared.open(review) } }
                                    }.controlSize(.small)
                                }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            HStack {
                Text("廣東話辨識 · 繁簡字幕 · Whisper／Qwen")
                Spacer()
                Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")")
                    .accessibilityLabel("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")")
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(minWidth: 560, minHeight: 520)
        .onAppear { model.startSetup() }
        .sheet(isPresented: $showingAbout) { AboutView() }
        .sheet(isPresented: $showingSettings) { SettingsView() }
        .sheet(isPresented: $showingModels) { ModelManagerView(model: model) }
        .alert("無法加入檔案", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

@main struct CantoSubApp: App {
    var body: some Scene { WindowGroup { ContentView() }.windowResizability(.contentMinSize) }
}
