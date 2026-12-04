import Darwin
import Foundation

/// Newline-delimited JSON over a Unix domain socket. The plugin is the only
/// client; a missing socket simply means the app is not running yet.
final class IPCServer {
    typealias Handler = ([String: Any]) -> [String: Any]

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "app.dsh.cua.monitor.ipc")
    private var listenFD: Int32 = -1
    private var listener: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]

    private struct Client {
        let fd: Int32
        let source: DispatchSourceRead
        var buffer = Data()
    }

    init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    func start() throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.posix("socket", errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw IPCError.pathTooLong(path)
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { chars in
                for index in 0..<bytes.count { chars[index] = CChar(bitPattern: bytes[index]) }
                chars[bytes.count] = 0
            }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count + 1)
        let bound = withUnsafePointer(to: &address) { raw -> Int32 in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw IPCError.posix("bind", code)
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw IPCError.posix("listen", code)
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptReady() }
        source.setCancelHandler { close(fd) }
        source.resume()
        listener = source
    }

    func stop() {
        queue.sync {
            for (_, client) in clients {
                client.source.cancel()
            }
            clients.removeAll()
            listener?.cancel()
            listener = nil
            unlink(path)
        }
    }

    /// Broadcast an unsolicited event (for example a panel the user closed).
    func emit(_ event: [String: Any]) {
        guard let payload = Self.encode(event) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            for (fd, _) in self.clients {
                self.write(fd: fd, payload: payload)
            }
        }
    }

    private func acceptReady() {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { return }
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            source.setEventHandler { [weak self] in self?.readReady(clientFD) }
            source.setCancelHandler { close(clientFD) }
            source.resume()
            clients[clientFD] = Client(fd: clientFD, source: source)
        }
    }

    private func readReady(_ fd: Int32) {
        var scratch = [UInt8](repeating: 0, count: 1 << 16)
        let count = read(fd, &scratch, scratch.count)
        if count <= 0 {
            dropClient(fd)
            return
        }
        guard var client = clients[fd] else { return }
        client.buffer.append(contentsOf: scratch[0..<count])
        while let newline = client.buffer.firstIndex(of: 0x0A) {
            let line = client.buffer[client.buffer.startIndex..<newline]
            client.buffer.removeSubrange(client.buffer.startIndex...newline)
            guard !line.isEmpty else { continue }
            handle(line: Data(line), fd: fd)
        }
        clients[fd] = client
    }

    private func handle(line: Data, fd: Int32) {
        let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
        let commandID = request["id"] as? String
        let response = handler(request)
        var body: [String: Any] = ["ok": response["error"] == nil]
        if let commandID { body["id"] = commandID }
        for key in ["data", "error", "code"] {
            if let value = response[key] { body[key] = value }
        }
        if let payload = Self.encode(body) { write(fd: fd, payload: payload) }
    }

    private func write(fd: Int32, payload: Data) {
        payload.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, base, remaining)
                if written <= 0 {
                    if errno == EAGAIN {
                        usleep(2000)
                        continue
                    }
                    dropClient(fd)
                    return
                }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
    }

    private func dropClient(_ fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.source.cancel()
    }

    private static func encode(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        var payload = data
        payload.append(0x0A)
        return payload
    }

    enum IPCError: Error, CustomStringConvertible {
        case posix(String, Int32)
        case pathTooLong(String)

        var description: String {
            switch self {
            case let .posix(call, code): return "\(call) failed with errno \(code)"
            case let .pathTooLong(path): return "socket path too long: \(path)"
            }
        }
    }
}