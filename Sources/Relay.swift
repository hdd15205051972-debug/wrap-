import Foundation
import Network

/// Splits a TLS ClientHello into several TLS records of `size` bytes. The handshake bytes are
/// unchanged and usque still verifies the server's key; only the record boundaries move, so a
/// middlebox that reads the SNI from a single record no longer finds it.
/// Returns nil while the ClientHello is still incomplete.
func splitClientHello(_ bytes: Data, size: Int = 48) -> [Data]? {
    let b = [UInt8](bytes)
    guard b.count >= 5 else { return nil }
    let length = Int(b[3]) << 8 | Int(b[4])
    guard b[0] == 22, length > 0, length <= 16384 else { return [bytes] } // not a handshake record
    guard b.count >= 5 + length else { return nil }
    guard b[5] == 1 else { return [bytes] }                                // not a ClientHello
    var records: [Data] = []
    var offset = 5
    while offset < 5 + length {
        let n = min(size, 5 + length - offset)
        var part = Data([22, b[1], b[2], UInt8(n >> 8), UInt8(n & 0xff)])
        part.append(contentsOf: b[offset..<offset + n])
        records.append(part)
        offset += n
    }
    if b.count > 5 + length { records.append(Data(b[(5 + length)...])) }
    return records
}

/// 127.0.0.1:port → entry:443, a plain byte relay that can split the first ClientHello.
final class HelloRelay {
    let entry: String, fragment: Bool, port: UInt16
    private let queue = DispatchQueue(label: "warpcat.relay")
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: RelaySession] = [:]

    init(entry: String, fragment: Bool, port: UInt16) { self.entry = entry; self.fragment = fragment; self.port = port }

    func start() throws {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        let server = try NWListener(using: params)
        server.newConnectionHandler = { [weak self] client in
            guard let self else { client.cancel(); return }
            let s = RelaySession(client: client, entry: self.entry, fragment: self.fragment, queue: self.queue)
            let id = ObjectIdentifier(s)
            s.onClose = { [weak self] in self?.sessions.removeValue(forKey: id) }
            self.sessions[id] = s
            s.start()
        }
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        server.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failure = e; ready.signal()
            default: break
            }
        }
        listener = server
        server.start(queue: queue)
        if ready.wait(timeout: .now() + 4) == .timedOut { server.cancel(); throw UserError("本机转发端口 \(port) 启动超时") }
        if let failure { server.cancel(); throw UserError("本机转发端口 \(port) 无法使用：\(failure.localizedDescription)") }
    }

    func stop() {
        queue.sync {
            listener?.cancel(); listener = nil
            let all = Array(sessions.values)
            sessions.removeAll()
            all.forEach { $0.close() }
        }
    }
}

private final class RelaySession {
    let client: NWConnection, upstream: NWConnection
    let fragment: Bool, queue: DispatchQueue
    var onClose: (() -> Void)?
    private var closed = false, first = true
    private var pending = Data()

    init(client: NWConnection, entry: String, fragment: Bool, queue: DispatchQueue) {
        self.client = client; self.fragment = fragment; self.queue = queue
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        upstream = NWConnection(host: NWEndpoint.Host(entry), port: 443, using: NWParameters(tls: nil, tcp: tcp))
    }

    func start() {
        client.stateUpdateHandler = { [weak self] s in if case .failed = s { self?.close() }; if case .cancelled = s { self?.close() } }
        upstream.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready: self.readClient(); self.readServer()
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        client.start(queue: queue)
        upstream.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in if let self, self.first { self.close() } }
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.stateUpdateHandler = nil; upstream.stateUpdateHandler = nil
        client.cancel(); upstream.cancel()
        onClose?()
    }

    private func readClient() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if error != nil { self.close(); return }
            guard let data, !data.isEmpty else { if complete { self.close() } else { self.readClient() }; return }
            var pieces = [data]
            if self.first && self.fragment {
                self.pending.append(data)
                guard let split = splitClientHello(self.pending) else {
                    if complete { self.close() } else { self.readClient() }; return
                }
                pieces = split; self.pending.removeAll()
            }
            self.first = false
            self.write(pieces, 0, slow: self.fragment && pieces.count > 1, complete: complete)
        }
    }

    private func write(_ pieces: [Data], _ i: Int, slow: Bool, complete: Bool) {
        guard !closed else { return }
        guard i < pieces.count else {
            if complete { upstream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
            else { readClient() }
            return
        }
        upstream.send(content: pieces[i], completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.close(); return }
            if slow {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(Int.random(in: 2...6))) { self.write(pieces, i + 1, slow: slow, complete: complete) }
            } else { self.write(pieces, i + 1, slow: slow, complete: complete) }
        })
    }

    private func readServer() {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if error != nil { self.close(); return }
            self.client.send(content: data, contentContext: complete ? .finalMessage : .defaultMessage, isComplete: complete,
                             completion: .contentProcessed { [weak self] e in
                guard let self else { return }
                if e != nil || complete { self.close() } else { self.readServer() }
            })
        }
    }
}
