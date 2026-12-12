import Foundation
import PDFKit

/// 从 PDF / 文本类文件中提取文字，用于文件问答
enum FileTextExtractor {
    enum ExtractError: LocalizedError {
        case pdfFailed
        case readFailed
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .pdfFailed: return "PDF 解析失败"
            case .readFailed: return "文件读取失败"
            case .unsupportedFormat: return "不支持的文件格式"
            }
        }
    }

    static func extractText(from url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()

        if ext == "pdf" {
            guard let document = PDFDocument(url: url) else {
                throw ExtractError.pdfFailed
            }
            var text = ""
            for index in 0..<document.pageCount {
                if let page = document.page(at: index), let pageText = page.string {
                    text += pageText + "\n"
                }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let data = try? Data(contentsOf: url) else {
            throw ExtractError.readFailed
        }

        // 常见编码依次尝试：UTF-8 → UTF-16 → GBK（中文 txt 常见）→ Latin1 兜底
        if let text = String(data: data, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let text = String(data: data, encoding: .utf16),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let gbkText = decodeWithGBK(data),
           !gbkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return gbkText
        }
        if let text = String(data: data, encoding: .isoLatin1),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        throw ExtractError.unsupportedFormat
    }

    private static func decodeWithGBK(_ data: Data) -> String? {
        let gbkEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding("gbk" as CFString)
            )
        )
        guard gbkEncoding != .utf8 else { return nil }
        return String(data: data, encoding: gbkEncoding)
    }
}