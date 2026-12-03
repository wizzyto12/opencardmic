import Foundation

/// Forwards the card's live Opus packets to the server over a WebSocket (`GET /v1/phone/live`, upload token).
///
/// Nothing is buffered while the socket is down: audio that arrives then is lost, and the sequence number still advances
/// so the server records the gap. The socket reconnects on its own and resumes the same session within 60 s; after that a
/// new session starts with the next packet.
@MainActor
final class LiveStreamer {
    var config: () -> ServerConfig? = { nil }
    var serial: () -> String? = { nil }
    var callInfo: () -> CallInfo? = { nil }
    var onLog: ((String) -> Void)?
    /// A new session opened / the stream finished (for the UI and for keeping other link users away).
    var onActiveChanged: ((Bool) -> Void)?

    private(set) var session: LiveSessionState? {
        didSet { if (oldValue == nil) != (session == nil) { onActiveChanged?(session != nil) } }
    }
    var isActive: Bool { return session != nil }

    private var assembler = LivePacketAssembler()
    private var task: URLSessionWebSocketTask?
    private var ready = false
    private var queue: [[UInt8]] = []
    private var sending = false
    private var connecting: Task<Void, Never>?
    private var silenceTimer: Task<Void, Never>?
    private var lastPacketAt: Date?
    /// The card's own file for this recording, once known, so the server can link the two.
    private var cardFilename: String?
    private var cardFilenameSent = false
    private var sentPackets = 0
    private var droppedPackets = 0
    private let bg = SyncController.CallBackgroundTask()
    private static let maxQueuedFrames = 100

    private static let urlSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c)
    }()

    private func log(_ s: String) { onLog?("Live: " + s) }

    // MARK: input from the card

    /// One notification from the card's live characteristic.
    func feed(_ bytes: [UInt8], now: Date = Date()) {
        let packets = assembler.push(bytes)
        guard !packets.isEmpty else { return }
        lastPacketAt = now
        if let s = session, !s.connected, !s.canResume(now: now), connecting == nil {
            log("session \(s.id.prefix(8)) can no longer resume; starting a new one")
            abandonSession()
        }
        if session == nil { startSession(now: now) }
        guard var s = session else { return }
        let first = s.take(packets.count)
        session = s
        if ready, task != nil {
            for f in LiveFrame.frames(firstSeq: first, packets: packets) {
                if queue.count >= LiveStreamer.maxQueuedFrames { queue.removeFirst(); droppedPackets += 1 }
                queue.append(f)
            }
            sentPackets += packets.count
            pump()
        } else {
            droppedPackets += packets.count
            ensureConnecting()
        }
    }

    /// The card's file name for the running recording (from a state push, the start reply or the stop notice).
    func noteCardFilename(_ raw: String?) {
        guard let name = LiveMessages.cardFilename(raw), name != cardFilename else { return }
        cardFilename = name
        cardFilenameSent = false
        sendCardFilenameIfReady()
    }

    private func sendCardFilenameIfReady() {
        guard !cardFilenameSent, ready, let socket = task, let name = cardFilename, session != nil else { return }
        cardFilenameSent = true
        socket.send(.string(LiveMessages.meta(call: nil, cardFilename: name))) { _ in }
    }

    /// Like `finish`, but waits a moment for the card's file name when the state push came first: the link between the
    /// live copy and the card file is worth more than a second.
    func finishSoon(reason: String) {
        guard let s = session else { return }
        if cardFilename != nil { finish(reason: reason); return }
        let id = s.id
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.session?.id == id { self?.finish(reason: reason) }
        }
    }

    /// The recording ended (state push, our own stop, link loss or silence). Sends `end` with the call, if it is known.
    func finish(reason: String) {
        guard let s = session else { assembler.reset(); return }
        silenceTimer?.cancel()
        silenceTimer = nil
        let call = LiveMessages.callObject(callInfo())
        let name = cardFilename
        let nameSent = cardFilenameSent
        cardFilename = nil
        cardFilenameSent = false
        let oldTask = ready ? task : nil
        log("recording over (\(reason)): \(s.nextSeq) packets numbered, \(droppedPackets) lost")
        // Detach first: the next recording may start while the end message is still on its way.
        let pending = queue
        queue.removeAll()
        task = nil
        ready = false
        sending = false
        connecting?.cancel()
        connecting = nil
        session = nil
        assembler.reset()
        lastPacketAt = nil
        sentPackets = 0
        droppedPackets = 0
        bg.begin()
        Task { [weak self] in
            await self?.sendEnd(state: s, socket: oldTask, pending: pending, reason: reason, call: call,
                                cardFilename: nameSent ? nil : name)
            self?.bg.end()
        }
    }

    // MARK: session and socket

    private func startSession(now: Date) {
        let s = LiveSessionState(startedAt: now)
        session = s
        sentPackets = 0
        droppedPackets = 0
        log("session \(s.id.prefix(8)) starts")
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self = self, !Task.isCancelled else { return }
                if LiveSilencePolicy.isOver(lastPacket: self.lastPacketAt, now: Date()) { self.finish(reason: LiveEndReason.silence) }
            }
        }
        ensureConnecting()
    }

    private func abandonSession() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        ready = false
        queue.removeAll()
        session = nil
        cardFilename = nil
        cardFilenameSent = false
        silenceTimer?.cancel()
        silenceTimer = nil
    }

    private func ensureConnecting() {
        guard connecting == nil, let s = session else { return }
        let id = s.id
        connecting = Task { [weak self] in
            var attempt = 0
            while let me = self, !Task.isCancelled, let cur = me.session, cur.id == id {
                if !cur.canResume(now: Date()) && cur.connected == false && attempt > 0 && cur.nextSeq > 0
                    && Date().timeIntervalSince(cur.lastConnected) >= LiveAudio.resumeWindow {
                    me.log("giving up on session \(id.prefix(8)) after 60 s without a connection")
                    me.connecting = nil
                    return
                }
                attempt += 1
                do {
                    try await me.openSocket(for: cur)
                    me.connecting = nil
                    return
                } catch {
                    if Task.isCancelled { return }
                    me.log("connect failed (attempt \(attempt)): \(error.localizedDescription)")
                    if let e = error as? LiveServerError, e.fatal { me.connecting = nil; me.abandonSession(); return }
                    try? await Task.sleep(nanoseconds: UInt64(LiveReconnect.delay(attempt: attempt) * 1_000_000_000))
                }
            }
            self?.connecting = nil
        }
    }

    struct LiveServerError: Error, LocalizedError {
        let code: String
        var fatal: Bool { return ["session_ended", "session_finalized", "serial_mismatch", "unsupported", "bad_start"].contains(code) }
        var errorDescription: String? { return "server: \(code)" }
    }

    private func request() throws -> URLRequest {
        guard let cfg = config(), let url = ServerEndpoint.url(base: cfg.url, segments: LiveAudio.endpointPath) else {
            throw SyncFailure("No server configured")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        return req
    }

    private func openSocket(for state: LiveSessionState) async throws {
        guard let serial = serial() else { throw SyncFailure("No device") }
        let socket = LiveStreamer.urlSession.webSocketTask(with: try request())
        socket.resume()
        let nameAtStart = cardFilename
        let start = LiveMessages.start(sessionID: state.id, serial: serial, startedAt: state.startedAt,
                                       call: LiveMessages.callObject(callInfo()), cardFilename: nameAtStart)
        do {
            try await socket.send(.string(start))
            let reply = try await LiveStreamer.receiveReady(socket)
            guard session?.id == state.id else { socket.cancel(with: .goingAway, reason: nil); return }
            task = socket
            ready = true
            session?.markConnected(at: Date(), serverNextSeq: reply.nextSeq, name: reply.recordingName)
            log("connected\(reply.resumed ? " (resumed)" : "") as \(reply.recordingName ?? "?")")
            // A name that arrived while the socket was opening was not in the start message: send it now.
            cardFilenameSent = nameAtStart != nil && cardFilename == nameAtStart
            readLoop(socket)
            sendCardFilenameIfReady()
            pump()
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }

    private static func receiveReady(_ socket: URLSessionWebSocketTask) async throws -> LiveMessages.Ready {
        return try await withThrowingTaskGroup(of: LiveMessages.Ready.self) { group in
            group.addTask {
                while true {
                    let m = try await socket.receive()
                    if case .string(let s) = m {
                        if let code = LiveMessages.parseError(s) { throw LiveServerError(code: code) }
                        if let r = LiveMessages.parseReady(s) { return r }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                socket.cancel(with: .goingAway, reason: nil)
                throw SyncFailure("The server didn't answer the live start")
            }
            let r = try await group.next()!
            group.cancelAll()
            return r
        }
    }

    private func readLoop(_ socket: URLSessionWebSocketTask) {
        Task { [weak self] in
            while true {
                do {
                    let m = try await socket.receive()
                    if case .string(let s) = m, let code = LiveMessages.parseError(s) {
                        self?.log("server error: \(code)")
                    }
                } catch {
                    self?.socketDropped(socket, error: error)
                    return
                }
            }
        }
    }

    private func socketDropped(_ socket: URLSessionWebSocketTask, error: Error) {
        guard socket === task else { return }
        log("socket dropped: \(error.localizedDescription)")
        task = nil
        ready = false
        sending = false
        queue.removeAll()
        session?.markDisconnected(at: Date())
        if session != nil { ensureConnecting() }
    }

    private func pump() {
        guard !sending, ready, let socket = task else { return }
        guard !queue.isEmpty else { return }
        sending = true
        let frame = queue.removeFirst()
        socket.send(.data(Data(frame))) { [weak self] error in
            Task { @MainActor in
                guard let self = self else { return }
                self.sending = false
                if let error = error { self.socketDropped(socket, error: error) } else { self.pump() }
            }
        }
    }

    private func sendEnd(state: LiveSessionState, socket: URLSessionWebSocketTask?, pending: [[UInt8]],
                         reason: String, call: [String: Any]?, cardFilename: String?) async {
        var s = state
        var live = socket
        if live == nil, s.canResume(now: Date()) {
            // The socket is down: one attempt to resume the same session just to say it is over.
            do {
                guard let serial = serial() else { return }
                let sock = LiveStreamer.urlSession.webSocketTask(with: try request())
                sock.resume()
                try await sock.send(.string(LiveMessages.start(sessionID: s.id, serial: serial, startedAt: s.startedAt,
                                                               call: LiveMessages.callObject(callInfo()))))
                _ = try await LiveStreamer.receiveReady(sock)
                live = sock
            } catch {
                log("couldn't reach the server to end the session: \(error.localizedDescription)")
            }
        }
        guard let sock = live else { return }
        for f in pending { try? await sock.send(.data(Data(f))) }
        do {
            if let name = cardFilename { try await sock.send(.string(LiveMessages.meta(call: nil, cardFilename: name))) }
            try await sock.send(.string(LiveMessages.end(reason: reason, call: call)))
            // The server answers `ended` and closes; give it a moment so the end message is not cut off.
            _ = try? await withThrowingTaskGroup(of: Void.self) { g in
                g.addTask { _ = try await sock.receive() }
                g.addTask { try await Task.sleep(nanoseconds: 3_000_000_000); throw CancellationError() }
                _ = try await g.next()
                g.cancelAll()
            }
        } catch {
            log("end message failed: \(error.localizedDescription)")
        }
        s.markEnded()
        sock.cancel(with: .normalClosure, reason: nil)
    }
}
