import Foundation

enum HTTPStream {
    static func ssePayloads(
        session: URLSession,
        request: URLRequest
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = [UInt8]()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count == 2048 { break }
                        }
                        throw LLMError.httpStatus(http.statusCode, String(decoding: body, as: UTF8.self))
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        if let payload = SSEParser.payload(fromLine: line) {
                            if payload == "[DONE]" { break }
                            continuation.yield(payload)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
