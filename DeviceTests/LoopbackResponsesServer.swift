#if CLANKY_LIVE_UI_TEST && targetEnvironment(simulator)
import Foundation
import Darwin
import XCTest

final class LoopbackResponsesServer {
    struct Exchange {
        let accept: (Request) -> Bool
        let body: Data
        var status = "200 OK"
    }

    struct Request: Decodable {
        struct Item: Decodable {
            struct Content: Decodable {
                let text: String
            }

            let type: String
            let role: String?
            let content: [Content]?
            let callID: String?
            let output: String?

            enum CodingKeys: String, CodingKey {
                case type, role, content, output
                case callID = "call_id"
            }
        }

        struct Tool: Decodable {
            let name: String
        }

        let model: String
        let input: [Item]
        let tools: [Tool]

        func hasPrompt(_ text: String) -> Bool {
            input.contains { item in
                item.role == "user" && item.content?.contains { $0.text == text } == true
            }
        }

        func hasResult(_ call: String, stdout: String, stderr: String = "", exitCode: Int = 0) -> Bool {
            struct Result: Decodable {
                struct Outcome: Decodable {
                    let type: String
                    let exit_code: Int
                }
                let stdout: String
                let stderr: String
                let outcome: Outcome
            }

            guard let item = input.last(where: { $0.type == "function_call_output" }),
                  item.callID == call,
                  let output = item.output,
                  let result = try? JSONDecoder().decode(Result.self, from: Data(output.utf8))
            else { return false }
            return result.stdout == stdout && result.stderr == stderr
                && result.outcome.type == "exit" && result.outcome.exit_code == exitCode
        }
    }

    private var listener: DispatchSourceRead?
    private let queue = DispatchQueue(label: "Clanky.loopback-responses")
    private let key: String
    private let model: String
    private let exchanges: [Exchange]
    private var next = 0
    private var firstResponseReleased = false
    private var sendFirstResponse: (() -> Void)?
    private var failure: String?
    private var clients: Set<Int32> = []

    init(key: String, model: String, exchanges: [Exchange]) {
        self.key = key
        self.model = model
        self.exchanges = exchanges
    }

    func start() throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.socketError("socket") }
        var started = false
        defer { if !started { close(fd) } }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0 else { throw Self.socketError("bind loopback") }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 8) == 0 else {
            throw Self.socketError("listen")
        }
        var length = size
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { throw Self.socketError("getsockname") }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClient(fd) }
        source.setCancelHandler { close(fd) }
        listener = source
        started = true
        source.activate()
        return "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/v1"
    }

    func releaseFirstResponse() {
        queue.sync {
            firstResponseReleased = true
            sendFirstResponse?()
            sendFirstResponse = nil
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            sendFirstResponse = nil
            clients.forEach { close($0) }
            clients.removeAll()
        }
    }

    func verifyExchanges(file: StaticString = #filePath, line: UInt = #line) {
        let (count, error) = queue.sync { (next, failure) }
        XCTAssertNil(error, file: file, line: line)
        XCTAssertEqual(count, exchanges.count, "Completed Responses exchanges", file: file, line: line)
    }

    private func acceptClient(_ listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        clients.insert(client)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var disableSIGPIPE: Int32 = 1
        guard fcntl(client, F_SETFL, 0) == 0,
              setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &disableSIGPIPE, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            failure = failure ?? "Could not configure the fixture client socket"
            closeClient(client)
            return
        }

        var bytes = [UInt8](repeating: 0, count: 16_384)
        var request = Data()
        while request.count <= 1_048_576 {
            let count = recv(client, &bytes, bytes.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            request.append(contentsOf: bytes.prefix(count))
            if let parsed = parse(request) {
                handle(client, header: parsed.header, body: parsed.body)
                return
            }
        }
        reject(client)
    }

    private func parse(_ request: Data) -> (header: [String], body: Data)? {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)),
              let text = String(data: request[..<end.lowerBound], encoding: .utf8)
        else { return nil }
        let header = text.components(separatedBy: "\r\n")
        let size = header.dropFirst().lazy.compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first
        guard let size, size >= 0, request.count - end.upperBound >= size else { return nil }
        return (header, request.subdata(in: end.upperBound..<(end.upperBound + size)))
    }

    private func handle(_ connection: Int32, header: [String], body: Data) {
        guard next < exchanges.count,
              header.first == "POST /v1/responses HTTP/1.1",
              header.dropFirst().contains(where: { line in
                  let prefix = "authorization:"
                  return line.lowercased().hasPrefix(prefix)
                      && line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) == "Bearer \(key)"
              }),
              body.range(of: Data(key.utf8)) == nil,
              let request = try? JSONDecoder().decode(Request.self, from: body),
              request.model == model, request.tools.contains(where: { $0.name == "bash" }),
              exchanges[next].accept(request)
        else { reject(connection); return }

        let exchange = exchanges[next]
        let hold = next == 0 && !firstResponseReleased
        next += 1
        if hold {
            sendFirstResponse = { [weak self] in
                self?.reply(connection, status: exchange.status, body: exchange.body)
            }
        } else {
            reply(connection, status: exchange.status, body: exchange.body)
        }
    }

    private func reject(_ connection: Int32) {
        failure = failure ?? "Unexpected Responses request at exchange \(next + 1)"
        reply(connection, status: "400 Bad Request", body: Data("{}".utf8))
    }

    private func reply(_ connection: Int32, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let response = Data(header.utf8) + body
        let written = response.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let count = send(connection, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        if !written { failure = failure ?? "Could not send the fixture HTTP response" }
        closeClient(connection)
    }

    private func closeClient(_ connection: Int32) {
        clients.remove(connection)
        close(connection)
    }

    private static func socketError(_ action: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "Loopback fixture failed to \(action).",
        ])
    }
}
#endif
