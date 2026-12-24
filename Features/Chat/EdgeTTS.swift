import Foundation
import CryptoKit

/// Microsoft Edge-TTS：免费神经网络音色（无需 API Key），自然接近真人。
/// 协议参考 msedge-tts / edge-tts：Sec-MS-GEC v2 令牌 + WebSocket 合成。
enum EdgeTTS {
    static let trustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    static let edgeCopyright = "Copyright (C) Microsoft Corporation. All rights reserved."
    static let secMsGecVersion = "2-143.0.3650.96"

    struct VoiceOption: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// 中文神经网络音色（均为免费）
    static let voiceOptions: [VoiceOption] = [
        VoiceOption(id: "zh-CN-XiaoxiaoNeural", name: "晓晓 · 温暖女声"),
        VoiceOption(id: "zh-CN-XiaoyiNeural", name: "晓伊 · 活力女声"),
        VoiceOption(id: "zh-CN-YunxiNeural", name: "云希 · 自然男声"),
        VoiceOption(id: "zh-CN-YunyangNeural", name: "云扬 · 沉稳男声"),
        VoiceOption(id: "zh-CN-XiaochenNeural", name: "晓辰 · 灵动女声"),
        VoiceOption(id: "zh-CN-YunxiaNeural", name: "云夏 · 童声")
    ]

    enum EdgeTTSError: Error {
        case badURL
        case timeout
        case noAudio
    }

    // MARK: - 对外方法

    /// 把文本合成为 MP3 数据（长文本自动分段并拼接）
    static func synthesize(text: String, voice: String, rate: String = "+0%") async throws -> Data {
        let cleaned = text
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return Data() }
        var result = Data()
        for segment in splitSegments(cleaned) {
            try Task.checkCancellation()
            result.append(try await synthesizeSegment(segment, voice: voice, rate: rate))
        }
        return result
    }

    // MARK: - Sec-MS-GEC v2 令牌

    static func makeSecMsGec() -> String {
        var ticks = Int(Date().timeIntervalSince1970) + 11644473600
        ticks -= ticks % 300
        let windowsTicks = ticks * 10_000_000
        let message = Data((edgeCopyright + String(windowsTicks) + trustedClientToken).utf8)
        let digest = Data(SHA256.hash(data: message))
        return cs64(message: message, digest: digest).hexUpperString + "-" + digest.hexUpperString
    }

    private struct SwapConstants {
        let swappedWord: UInt32
        let swappedSum: UInt32
        let swappedProduct: UInt32
    }

    private static let swapFirst = SwapConstants(swappedWord: 0xEF0569FB, swappedSum: 0x76F50F34, swappedProduct: 0xC3EFEA97)
    private static let swapSecond = SwapConstants(swappedWord: 0xC31713DB, swappedSum: 0x1881CE3C, swappedProduct: 0x35BD1EC9)
    private static let mixFirst: [UInt32] = [0xCF98B111, 0x87085B9F, 0x12CEB96D, 0x257E1D83]
    private static let mixSecond: [UInt32] = [0xA27416F5, 0xD38396FF, 0x7C932B89, 0xBFA49F69]

    private static func swapHalves(_ value: UInt32) -> UInt32 {
        (value << 16) | (value >> 16)
    }

    private static func swapTerm(_ word: UInt32, _ key: UInt32, _ constants: SwapConstants) -> UInt32 {
        let sum = word &* key &+ swapHalves(word) &* constants.swappedWord
        let product = swapHalves(sum) &* constants.swappedSum
        return swapHalves(product) &* constants.swappedProduct &+ product
    }

    private static func swapAndMultiply(_ value: UInt32, by multipliers: [UInt32]) -> UInt32 {
        var result = value
        for multiplier in multipliers {
            result = swapHalves(result) &* multiplier
        }
        return result
    }

    private static func u32le(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
            UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 |
            UInt32(bytes[offset + 3]) << 24
    }

    private static func cs64(message: Data, digest: Data) -> Data {
        let digestBytes = [UInt8](digest)
        let firstKey = u32le(digestBytes, 0) | 1
        let secondKey = u32le(digestBytes, 4) | 1

        var padded = [UInt8](message)
        while padded.count % 8 != 0 { padded.append(0) }

        var swapSum: UInt32 = 0
        var lastSwap: UInt32 = 0
        var mix: UInt32 = 0
        var mixSum: UInt32 = 0

        var offset = 0
        while offset < padded.count {
            let firstWord = u32le(padded, offset)
            let secondWord = u32le(padded, offset + 4)
            let firstSwap = swapTerm(firstWord, firstKey, swapFirst)
            lastSwap = swapTerm(secondWord, secondKey, swapSecond)
            swapSum = swapSum &+ firstSwap &+ lastSwap
            mix = swapAndMultiply((mix &+ firstWord) &* firstKey, by: mixFirst)
            mixSum = mixSum &+ mix
            mix = swapAndMultiply((mix &+ secondWord) &* secondKey, by: mixSecond)
            mixSum = mixSum &+ mix
            offset += 8
        }

        let word0 = lastSwap ^ mix
        let word1 = swapSum ^ mixSum
        var output = Data(count: 8)
        for index in 0..<4 {
            output[index] = UInt8(truncatingIfNeeded: word0 >> UInt32(index * 8))
            output[index + 4] = UInt8(truncatingIfNeeded: word1 >> UInt32(index * 8))
        }
        return output
    }

    // MARK: - WebSocket 合成

    private static func synthesizeSegment(_ text: String, voice: String, rate: String) async throws -> Data {
        let token = makeSecMsGec()
        let connectionId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

        var components = URLComponents()
        components.scheme = "wss"
        components.host = "speech.platform.bing.com"
        components.path = "/consumer/speech/synthesize/readaloud/edge/v1"
        components.queryItems = [
            URLQueryItem(name: "TrustedClientToken", value: trustedClientToken),
            URLQueryItem(name: "Sec-MS-GEC", value: token),
            URLQueryItem(name: "Sec-MS-GEC-Version", value: secMsGecVersion),
            URLQueryItem(name: "ConnectionId", value: connectionId)
        ]
        guard let url = components.url else { throw EdgeTTSError.badURL }

        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 Edg/143.0.0.0", forHTTPHeaderField: "User-Agent")
        request.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")

        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        socket.resume()
        // Task 取消时同步断开 WebSocket，停止合成与下载
        final class SocketBox: @unchecked Sendable { var socket: URLSessionWebSocketTask? }
        let box = SocketBox()
        box.socket = socket
        return try await withTaskCancellationHandler {
        try await runSegment(socket: socket, session: session, text: text, voice: voice, rate: rate)
        } onCancel: {
            box.socket?.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func runSegment(socket: URLSessionWebSocketTask, session: URLSession,
                                   text: String, voice: String, rate: String) async throws -> Data {
        do {
            let configMessage = "Content-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n" +
                "{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}"
            try await socket.send(.string(configMessage))

            let requestId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
            let ssml = "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" xml:lang=\"zh-CN\">" +
                "<voice name=\"\(voice)\"><prosody pitch=\"+0Hz\" rate=\"\(rate)\" volume=\"+0%\">" +
                escapeXML(text) +
                "</prosody></voice></speak>"
            let ssmlMessage = "X-RequestId:\(requestId)\r\nContent-Type:application/ssml+xml\r\nPath:ssml\r\n\r\n" + ssml
            try await socket.send(.string(ssmlMessage))

            var audio = Data()
            let audioDelimiter = Data("Path:audio\r\n".utf8)
            let doubleCRLF = Data("\r\n\r\n".utf8)

            while true {
                try Task.checkCancellation()
                let message = try await receiveWithTimeout(socket)
                switch message {
                case .string(let payload):
                    if payload.contains("Path:turn.end") {
                        guard !audio.isEmpty else { throw EdgeTTSError.noAudio }
                        socket.cancel(with: .normalClosure, reason: nil)
                        session.finishTasksAndInvalidate()
                        return audio
                    }
                case .data(let payload):
                    if let delimiterRange = payload.range(of: audioDelimiter) {
                        audio.append(payload[delimiterRange.upperBound...])
                    } else if let headerRange = payload.range(of: doubleCRLF) {
                        audio.append(payload[headerRange.upperBound...])
                    }
                @unknown default:
                    break
                }
            }
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
            throw error
        }
    }

    private static func receiveWithTimeout(_ socket: URLSessionWebSocketTask, seconds: TimeInterval = 30) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask {
                try await socket.receive()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw EdgeTTSError.timeout
            }
            defer { group.cancelAll() }
            guard let message = try await group.next() else {
                throw EdgeTTSError.timeout
            }
            return message
        }
    }

    // MARK: - 文本处理

    private static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func splitSegments(_ text: String, maxLength: Int = 1200) -> [String] {
        var segments: [String] = []
        for paragraph in text.components(separatedBy: "\n") {
            let trimmed = paragraph.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count <= maxLength {
                segments.append(trimmed)
                continue
            }
            var buffer = ""
            for character in trimmed {
                buffer.append(character)
                if "。！？!?；;".contains(character) || buffer.count >= maxLength {
                    segments.append(buffer)
                    buffer = ""
                }
            }
            if !buffer.isEmpty { segments.append(buffer) }
        }
        return segments.isEmpty ? [text] : segments
    }
}

private extension Data {
    var hexUpperString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}