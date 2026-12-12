import Foundation
import Security

let qwenModelID = "qwen3-asr-flash-filetrans"
let keychainService = "local.cantosub.qwen-api"

func keychainRead() throws -> String? {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "qwen", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var value: CFTypeRef?
    let result = SecItemCopyMatching(query as CFDictionary, &value)
    if result == errSecItemNotFound { return nil }
    guard result == errSecSuccess, let data = value as? Data, let key = String(data: data, encoding: .utf8) else { throw SubError(message: "無法讀取鑰匙圈中的 API Key（\(result)）。") }
    return key
}
func keychainSave(_ key: String) throws {
    let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "qwen"]
    let data = Data(key.utf8)
    let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
        var item = base; item[kSecValueData as String] = data; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw SubError(message: "無法儲存 API Key（\(added)）。") }
    } else if status != errSecSuccess { throw SubError(message: "無法更新 API Key（\(status)）。") }
}
func keychainDelete() throws {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "qwen"]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw SubError(message: "無法移除 API Key（\(status)）。") }
}

final class QwenNetwork: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private var bytes = Data()
    private var resultError: Error?
    private let completed = DispatchSemaphore(value: 0)
    private let onUpload: ((Double) -> Void)?
    init(onUpload: ((Double) -> Void)? = nil) { self.onUpload = onUpload }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if bytes.count + data.count <= 20_000_000 { bytes.append(data) } else { resultError = SubError(message: "API 回應過大。") ; dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData sent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 { onUpload?(Double(totalBytesSent) / Double(totalBytesExpectedToSend)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward credentials across hosts or permit insecure redirects.
        if request.url?.scheme == "https", request.url?.host == task.originalRequest?.url?.host { completionHandler(request) }
        else { completionHandler(nil) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if resultError == nil { resultError = error }
        completed.signal()
    }
    func execute(_ request: URLRequest, upload: URL? = nil, cancellation: JobCancellation, secret: String) throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120; config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel(); cancellation.clearNetwork() }
        let task: URLSessionTask = upload.map { session.uploadTask(with: request, fromFile: $0) } ?? session.dataTask(with: request)
        try cancellation.startNetwork(task)
        completed.wait()
        try cancellation.check()
        if let resultError { throw SubError(message: "網絡請求失敗：\(resultError.localizedDescription)") }
        guard let response = task.response as? HTTPURLResponse else { throw SubError(message: "沒有收到服務回應。") }
        guard (200...299).contains(response.statusCode) else {
            let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
            let message = (body?["message"] as? String ?? body?["code"] as? String ?? "請檢查 API Key、地區及額度。").replacingOccurrences(of: secret, with: "[已隱藏]")
            throw SubError(message: "Qwen API 錯誤（HTTP \(response.statusCode)）：\(String(message.prefix(350)))")
        }
        return bytes
    }
}

func qwenJSONObject(_ data: Data) throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SubError(message: "Qwen 回應格式不正確。") }
    return result
}
func qwenRequest(_ url: URL, method: String = "GET", key: String? = nil, body: [String: Any]? = nil, extraHeaders: [String: String] = [:]) throws -> URLRequest {
    var req = URLRequest(url: url); req.httpMethod = method
    if let key { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
    if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    for (k,v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
    return req
}
func safeQwenHost(_ url: URL, allowLocalMock: Bool = false) -> Bool {
    if allowLocalMock && url.host == "127.0.0.1" && url.scheme == "http" { return true }
    guard url.scheme == "https", url.user == nil, url.password == nil, let h = url.host?.lowercased() else { return false }
    return h == "aliyuncs.com" || h.hasSuffix(".aliyuncs.com") || h == "qwencloudapi.com" || h.hasSuffix(".qwencloudapi.com")
}
func writeQwenMultipart(policy: [String: Any], audio: URL, output: URL, cancellation: JobCancellation) throws -> (URL, String, String) {
    func get(_ key: String) throws -> String {
        guard let value = policy[key] as? String, !value.isEmpty else { throw SubError(message: "上載授權資料不完整。") }
        return value
    }
    guard let host = URL(string: try get("upload_host")) else { throw SubError(message: "上載伺服器網址不正確。") }
    let objectKey = try get("upload_dir") + "/" + UUID().uuidString + ".wav"
    let fields = [("OSSAccessKeyId", try get("oss_access_key_id")), ("Signature", try get("signature")), ("policy", try get("policy")), ("x-oss-object-acl", try get("x_oss_object_acl")), ("x-oss-forbid-overwrite", try get("x_oss_forbid_overwrite")), ("key", objectKey), ("success_action_status", "200")]
    let boundary = "CantoSub-" + UUID().uuidString
    FileManager.default.createFile(atPath: output.path, contents: nil)
    let out = try FileHandle(forWritingTo: output); defer { try? out.close() }
    for (name, value) in fields {
        try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
    let source = try FileHandle(forReadingFrom: audio); defer { try? source.close() }
    while true {
        try cancellation.check()
        let part = try source.read(upToCount: 1024 * 1024) ?? Data()
        if part.isEmpty { break }
        try out.write(contentsOf: part)
    }
    try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    return (host, "oss://" + objectKey, boundary)
}
func qwenSRT(_ json: [String: Any]) throws -> String {
    guard let transcripts = json["transcripts"] as? [[String: Any]] else { throw SubError(message: "Qwen 沒有返回帶時間碼的字幕。") }
    var rows: [(Int, Int, String)] = []
    for transcript in transcripts {
        for sentence in transcript["sentences"] as? [[String: Any]] ?? [] {
            guard let start = (sentence["begin_time"] as? NSNumber)?.intValue, let end = (sentence["end_time"] as? NSNumber)?.intValue,
                  start >= 0, end > start, let value = sentence["text"] as? String else { continue }
            let text = value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { rows.append((start, end, text)) }
        }
    }
    guard !rows.isEmpty else { throw SubError(message: "Qwen 沒有返回可用的字幕時間碼，沒有輸出 SRT。") }
    rows.sort { $0.0 < $1.0 }
    func stamp(_ t: Int) -> String { String(format: "%02d:%02d:%02d,%03d", t / 3600000, (t / 60000) % 60, (t / 1000) % 60, t % 1000) }
    return rows.enumerated().map { index, row in "\(index + 1)\n\(stamp(row.0)) --> \(stamp(row.1))\n\(row.2)\n" }.joined(separator: "\n")
}
func transcribeQwen(_ input: URL, settings: Settings, apiKey: String, region: String, cancellation: JobCancellation, status: @escaping (String, Double?) -> Void, baseOverride: URL? = nil, allowLocalMock: Bool = false) throws -> (url: URL, outputs: [URL], review: URL, warning: Bool) {
    let fm = FileManager.default
    let base = baseOverride ?? URL(string: region == "beijing" ? "https://cn-beijing.maas.qwencloudapi.com" : "https://ap-southeast-1.maas.qwencloudapi.com")!
    let temp = fm.temporaryDirectory.appendingPathComponent("CantoSub-Qwen-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    status("正在準備音訊…", nil)
    let audio = temp.appendingPathComponent("audio.wav")
    try extractAudio(input, output: audio, cancellation: cancellation)
    let length = (try fm.attributesOfItem(atPath: audio.path)[.size] as? NSNumber)?.int64Value ?? 0
    guard length > 44, length <= 1_000_000_000 else { throw SubError(message: "音訊超過 Qwen 臨時上載 1 GB 限制；請先分段。") }
    status("正在取得上載授權…", nil)
    var components = URLComponents(url: base.appendingPathComponent("api/v1/uploads"), resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "action", value: "getPolicy"), URLQueryItem(name: "model", value: qwenModelID)]
    let policyData = try QwenNetwork().execute(qwenRequest(components.url!, key: apiKey), cancellation: cancellation, secret: apiKey)
    guard let policy = try qwenJSONObject(policyData)["data"] as? [String: Any] else { throw SubError(message: "Qwen 沒有返回上載授權。") }
    let multipart = temp.appendingPathComponent("upload.body")
    let (uploadURL, ossURL, boundary) = try writeQwenMultipart(policy: policy, audio: audio, output: multipart, cancellation: cancellation)
    guard safeQwenHost(uploadURL, allowLocalMock: allowLocalMock) else { throw SubError(message: "Qwen 上載伺服器網址不受信任。") }
    status("正在上載音訊至 Qwen…", 0)
    var uploadReq = URLRequest(url: uploadURL); uploadReq.httpMethod = "POST"; uploadReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    _ = try QwenNetwork(onUpload: { status("正在上載音訊至 Qwen…", $0) }).execute(uploadReq, upload: multipart, cancellation: cancellation, secret: apiKey)
    status("正在提交雲端辨識…", nil)
    let body: [String: Any] = ["model": qwenModelID, "input": ["file_url": ossURL], "parameters": ["language": "yue", "channel_id": [0], "enable_itn": false, "enable_words": false]]
    let submit = try qwenRequest(base.appendingPathComponent("api/v1/services/audio/asr/transcription"), method: "POST", key: apiKey, body: body, extraHeaders: ["X-DashScope-Async": "enable", "X-DashScope-OssResourceResolve": "enable"])
    let submitted: [String: Any]
    do { submitted = try qwenJSONObject(QwenNetwork().execute(submit, cancellation: cancellation, secret: apiKey)) }
    catch {
        try cancellation.check()
        throw SubError(message: "提交結果未能確認；雲端可能已接受並收費，請先檢查 Qwen 控制台再重試。\(error.localizedDescription)")
    }
    guard let out = submitted["output"] as? [String: Any], let taskID = out["task_id"] as? String, !taskID.isEmpty, taskID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { throw SubError(message: "Qwen 未返回有效任務編號；請到服務商控制台檢查是否已提交，以免重試重複收費。") }
    status("Qwen 雲端辨識中（已提交後可能收費）…", nil)
    var resultURL: URL?
    for _ in 0..<7200 {
        try cancellation.check()
        let query = try qwenRequest(base.appendingPathComponent("api/v1/tasks/" + taskID), key: apiKey)
        let response: [String: Any]
        do { response = try qwenJSONObject(QwenNetwork().execute(query, cancellation: cancellation, secret: apiKey)) }
        catch {
            try cancellation.check()
            throw SubError(message: "查詢雲端任務失敗（任務編號：\(taskID)）；請先到控制台檢查，以免重試重複收費。\(error.localizedDescription)")
        }
        guard let output = response["output"] as? [String: Any], let state = output["task_status"] as? String else { throw SubError(message: "Qwen 任務狀態不完整；任務編號：\(taskID)。") }
        if state == "SUCCEEDED" {
            if let result = output["result"] as? [String: Any], let link = result["transcription_url"] as? String { resultURL = URL(string: link) }
            break
        }
        if ["FAILED", "CANCELED", "CANCELLED", "UNKNOWN"].contains(state) {
            let message = (output["message"] as? String ?? state).replacingOccurrences(of: apiKey, with: "[已隱藏]")
            throw SubError(message: "Qwen 任務未完成：\(String(message.prefix(300)))")
        }
        for _ in 0..<12 { try cancellation.check(); Thread.sleep(forTimeInterval: 0.25) }
    }
    guard let url = resultURL, safeQwenHost(url, allowLocalMock: allowLocalMock) else { throw SubError(message: "Qwen 未返回可信的字幕結果網址；請到控制台檢查任務 \(taskID)。") }
    status("正在下載辨識結果…", nil)
    let resultData = try QwenNetwork().execute(qwenRequest(url), cancellation: cancellation, secret: apiKey)
    let raw = try qwenSRT(qwenJSONObject(resultData))
    let traditional = raw.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? raw
    let checked = processSubtitles(traditional, rules: settings.rules, suspects: settings.suspects, names: settings.names)
    let files = try cancellation.commit { try writeVersions(checked: checked, beside: input, suffix: "", outputScript: settings.outputScript) }
    return (files.outputs[0], files.outputs, files.review, false)
}
