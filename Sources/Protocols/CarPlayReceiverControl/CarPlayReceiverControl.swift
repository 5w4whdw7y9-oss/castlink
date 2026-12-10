import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CastLinkCore
import Foundation
import RTSPMessage

/// CarPlay/AirPlay 接收端控制面状态机（纯内核，无 I/O）。
///
/// 职责（对齐 CarWithin/PlayPort 的真机接收端流程）：
/// - RTSP 增量解析 + 端点分发：OPTIONS、POST /auth-setup（可选）、POST /pair-setup、POST /pair-verify、
///   GET|POST /info、SETUP、RECORD、POST /feedback、POST /command、TEARDOWN。
/// - pair-verify M4 通过后切换加密控制通道：
///   收 = HKDF(共享密钥, "Control-Salt", "Control-Write-Encryption-Key")，
///   发 = HKDF(共享密钥, "Control-Salt", "Control-Read-Encryption-Key")；
///   帧 = 2 字节小端长度(AAD) + 密文 + tag，发送按 16384 分块（与 iOS 实现一致）。
/// - SETUP/command/feedback/auth-setup 的业务语义交给注入的处理器（端口分配、配件身份鉴权等不进入本内核）。
public final class CarPlayReceiverControl {
    /// 控制面处理失败时的结构化错误类别（绝不包含自由文本、对端原文或载荷字节）。
    public enum TraceErrorKind: String, Sendable, Equatable {
        case malformed
        case authenticationFailed = "auth_failed"
        case limitExceeded = "limit_exceeded"
        case negotiationFailed = "negotiation_failed"
        case closed
        case timedOut = "timed_out"
        case handlerFailed = "handler_failed"

        static func classify(_ error: any Error) -> TraceErrorKind {
            guard let proto = error as? ProtocolError else { return .handlerFailed }
            switch proto {
            case .malformed: return .malformed
            case .authenticationFailed: return .authenticationFailed
            case .limitExceeded: return .limitExceeded
            case .negotiationFailed: return .negotiationFailed
            case .closed: return .closed
            case .timedOut: return .timedOut
            }
        }
    }

    /// 单条 RTSP 请求的脱敏追踪事件（仅含净化后的方法、路径、状态码、字节数与阶段，绝不含载荷或密钥字节）。
    public struct TraceEvent: Sendable, Equatable {
        public let method: String
        public let path: String
        public let status: Int?
        public let requestBytes: Int
        public let responseBytes: Int
        public let encrypted: Bool
        public let pairSetupStage: PairSetupServer.Stage
        public let pairVerifyStage: PairVerifyServer.Stage
        public let authSetupCompleted: Bool
        public let error: TraceErrorKind?
    }

    /// 业务处理器；除 `authSetup` 透传原始二进制外，其余返回值均编成二进制 plist 回给手机。
    public struct Handlers {
        /// 可选 `POST /auth-setup` 回调槽位（默认 `nil`）。
        ///
        /// 当注入非 `nil` 时：
        /// - 接受 `POST /auth-setup`（验证之前、之后来都收），原样透传请求体与响应体；
        /// - `SETUP` 会要求此前已完成至少一次成功的 `POST /auth-setup`；
        /// - 内核本身不读取证书或实现认证密码学，仅由外部身份适配器注入。
        public var authSetup: ((Data) throws -> Data)?
        public var info: () -> BinaryPlist.Value
        public var setup: (BinaryPlist.Value) throws -> BinaryPlist.Value
        public var command: (BinaryPlist.Value) throws -> BinaryPlist.Value?
        public var feedback: () -> BinaryPlist.Value?
        public var teardown: (BinaryPlist.Value?) -> Void
        /// 可选脱敏追踪回调（供诊断记录每条 RTSP 请求的方法、路径、状态码与配对阶段）。
        public var onTrace: ((TraceEvent) -> Void)?

        public init(
            authSetup: ((Data) throws -> Data)? = nil,
            info: @escaping () -> BinaryPlist.Value = { .dict([:]) },
            setup: @escaping (BinaryPlist.Value) throws -> BinaryPlist.Value = { _ in
                .dict([:])
            },
            command: @escaping (BinaryPlist.Value) throws -> BinaryPlist.Value? = { _ in nil },
            feedback: @escaping () -> BinaryPlist.Value? = { nil },
            teardown: @escaping (BinaryPlist.Value?) -> Void = { _ in },
            onTrace: ((TraceEvent) -> Void)? = nil
        ) {
            self.authSetup = authSetup
            self.info = info
            self.setup = setup
            self.command = command
            self.feedback = feedback
            self.teardown = teardown
            self.onTrace = onTrace
        }
    }

    public static let plistType = "application/x-apple-binary-plist"
    public static let tlv8Type = "application/pairing+tlv8"
    /// 没有指明内容类型（含空体）时写的那一种。
    static let defaultType = "application/octet-stream"
    static let serverName = "CastLink/1.0"
    static let publicMethods = "OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN"
    static let cipherChunk = 16384
    static let maxBuffer = 4 * 1024 * 1024

    private var pairSetup: PairSetupServer
    private var pairVerify: PairVerifyServer
    private let verifyCrypto: CarPlayVerifyCrypto
    private let handlers: Handlers

    private var cipher: HAPSecureSession?
    private var buffer = Data()
    private var failed = false

    /// pair-verify 通过后暴露：媒体密钥（投屏/音频数据流的 HKDF 输入）与控制端 ID。
    public private(set) var mediaSecret: Data?
    public private(set) var controllerID: Data?
    /// 当注入了 `handlers.authSetup` 时，标记是否已成功完成 `POST /auth-setup`。
    public private(set) var authSetupCompleted = false
    /// 是否已切到加密控制通道。
    public var encrypted: Bool { cipher != nil }

    public init(
        pairSetup: PairSetupServer, pairVerify: PairVerifyServer,
        verifyCrypto: CarPlayVerifyCrypto, handlers: Handlers
    ) {
        self.pairSetup = pairSetup
        self.pairVerify = pairVerify
        self.verifyCrypto = verifyCrypto
        self.handlers = handlers
    }

    /// 喂入网络字节，返回要写回的字节（加密通道启用后自动加解密）。
    /// 任何协议错误都会使会话永久失效（调用方应断开连接）。
    public func receive(_ data: Data) throws -> Data {
        guard !failed else { throw ProtocolError.closed }
        do {
            if let cipher {
                for plain in try cipher.pushInbound(data) { buffer.append(plain) }
            } else {
                buffer.append(data)
            }
            guard buffer.count <= Self.maxBuffer else { throw ProtocolError.limitExceeded("控制缓冲") }
            var output = Data()
            while let (request, consumed) = try RTSPMessage.parseRequest(buffer) {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
                let rawPath = request.uri.components(separatedBy: "?")[0]
                let safeMethod = Self.sanitizeTraceToken(request.method, limit: 16)
                let safePath = Self.sanitizeTracePath(rawPath)
                let wasEncrypted = cipher != nil
                let response: RTSPMessage.Response
                let activateCipher: HAPSecureSession?
                do {
                    (response, activateCipher) = try respond(request)
                } catch {
                    handlers.onTrace?(
                        TraceEvent(
                            method: safeMethod, path: safePath, status: nil,
                            requestBytes: request.body.count, responseBytes: 0,
                            encrypted: wasEncrypted, pairSetupStage: pairSetup.stage,
                            pairVerifyStage: pairVerify.stage,
                            authSetupCompleted: authSetupCompleted,
                            error: TraceErrorKind.classify(error)))
                    throw error
                }
                handlers.onTrace?(
                    TraceEvent(
                        method: safeMethod, path: safePath, status: response.statusCode,
                        requestBytes: request.body.count, responseBytes: response.body.count,
                        encrypted: wasEncrypted, pairSetupStage: pairSetup.stage,
                        pairVerifyStage: pairVerify.stage,
                        authSetupCompleted: authSetupCompleted, error: nil))
                let encoded = RTSPMessage.encode(response)
                if let cipher {
                    output.append(try encryptChunked(encoded, cipher: cipher))
                } else {
                    output.append(encoded)
                }
                if let activateCipher {
                    cipher = activateCipher
                    // 验证最后一步的应答是明文回的，之后的字节才加密。手机要是把下一条请求紧跟着发来，那些字节
                    // 已经躺在缓冲里了，而且是密文：拿出来过一遍解密再接着读。留在缓冲里当明文的话，后面每一条
                    // 都对不上（参考实现在这里也是把读进来的余下字节交给新密钥）。
                    if !buffer.isEmpty {
                        let pending = buffer
                        buffer = Data()
                        for plain in try activateCipher.pushInbound(pending) { buffer.append(plain) }
                    }
                }
            }
            return output
        } catch {
            failed = true
            buffer = Data()
            throw error
        }
    }

    // MARK: - 分发

    private func respond(_ request: RTSPMessage.Request) throws -> (
        RTSPMessage.Response, HAPSecureSession?
    ) {
        let path = request.uri.components(separatedBy: "?")[0]
        switch (request.method, path) {
        case ("OPTIONS", _):
            return (ok(request), nil)
        case ("POST", "/auth-setup"):
            guard let authSetup = handlers.authSetup else {
                return (notImplemented(request), nil)
            }
            // 验证之前、之后来都收：手机把它排在配对的哪一侧没有依据，参考实现两种都收，只要求它在 SETUP 之前。
            let reply = try authSetup(request.body)
            authSetupCompleted = true
            return (ok(request, body: reply), nil)
        case ("POST", "/pair-setup"):
            guard cipher == nil else { throw ProtocolError.malformed("加密通道内收到 pair-setup") }
            return (ok(request, body: pairSetup.step(request.body), type: Self.tlv8Type), nil)
        case ("POST", "/pair-verify"):
            guard cipher == nil else { throw ProtocolError.malformed("加密通道内收到 pair-verify") }
            let reply = pairVerify.step(request.body)
            var newCipher: HAPSecureSession?
            if pairVerify.stage == .completed, let secret = verifyCrypto.sharedSecret {
                mediaSecret = secret
                controllerID = verifyCrypto.verifiedControllerID
                newCipher = HAPSecureSession(
                    sendKey: Self.deriveControlKey(secret, info: "Control-Read-Encryption-Key"),
                    recvKey: Self.deriveControlKey(secret, info: "Control-Write-Encryption-Key"))
            }
            return (ok(request, body: reply, type: Self.tlv8Type), newCipher)
        case ("GET", "/info"), ("POST", "/info"):
            return (ok(request, body: try BinaryPlist.serialize(handlers.info()), type: Self.plistType), nil)
        case ("SETUP", _):
            guard cipher != nil, mediaSecret != nil else {
                throw ProtocolError.authenticationFailed("验证前收到 SETUP")
            }
            if handlers.authSetup != nil, !authSetupCompleted {
                throw ProtocolError.authenticationFailed("配件认证(/auth-setup)前收到 SETUP")
            }
            let body = try BinaryPlist.parse(request.body)
            let reply = try handlers.setup(body)
            return (ok(request, body: try BinaryPlist.serialize(reply), type: Self.plistType), nil)
        case ("RECORD", _):
            guard cipher != nil else { throw ProtocolError.authenticationFailed("验证前收到 RECORD") }
            return (ok(request), nil)
        case ("POST", "/feedback"):
            if let plist = handlers.feedback() {
                return (ok(request, body: try BinaryPlist.serialize(plist), type: Self.plistType), nil)
            }
            return (ok(request), nil)
        case ("POST", "/command"):
            guard cipher != nil else { throw ProtocolError.authenticationFailed("验证前收到 command") }
            let body = try BinaryPlist.parse(request.body)
            if let reply = try handlers.command(body) {
                return (ok(request, body: try BinaryPlist.serialize(reply), type: Self.plistType), nil)
            }
            return (ok(request), nil)
        case ("TEARDOWN", _):
            handlers.teardown(try? BinaryPlist.parse(request.body))
            return (ok(request), nil)
        default:
            return (notImplemented(request), nil)
        }
    }

    private func notImplemented(_ request: RTSPMessage.Request) -> RTSPMessage.Response {
        RTSPMessage.Response(
            statusCode: 501, reason: "Not Implemented",
            headers: Self.responseHeaders(for: request, bodyLength: 0, type: nil), body: Data(),
            version: request.version)
    }

    private func ok(_ request: RTSPMessage.Request, body: Data = Data(), type: String? = nil)
        -> RTSPMessage.Response
    {
        RTSPMessage.Response(
            statusCode: 200, reason: "OK",
            headers: Self.responseHeaders(
                for: request, bodyLength: body.count, type: body.isEmpty ? nil : type),
            body: body, version: request.version)
    }

    /// 照这条请求回一个空的 200：头部和控制通道上的空应答一样，起始行用请求的协议名。
    /// 事件通道上手机发来的请求用它答——参考实现在两条通道上回的是同一种空应答。
    public static func emptyOK(to request: RTSPMessage.Request) -> RTSPMessage.Response {
        RTSPMessage.Response(
            statusCode: 200, reason: "OK", headers: responseHeaders(for: request, bodyLength: 0, type: nil),
            body: Data(), version: request.version)
    }

    /// 每条应答都带的头部，项和次序照参考实现：
    /// `Server`、`Content-Length`（空体写 0）、`Content-Type`（没指明就是通用的那一种）、请求带了 `CSeq` 就原样
    /// 带回，OPTIONS 另带 `Public`。手机认不认这些头没有验过；照着已知能用的写法给全。
    static func responseHeaders(for request: RTSPMessage.Request, bodyLength: Int, type: String?)
        -> RTSPHeaders
    {
        var headers = RTSPHeaders()
        headers.add("Server", serverName)
        headers.add("Content-Length", String(bodyLength))
        headers.add("Content-Type", type ?? defaultType)
        if let cseq = request.headers["CSeq"] { headers.add("CSeq", cseq) }
        if request.method == "OPTIONS" { headers.add("Public", publicMethods) }
        return headers
    }

    public static func deriveControlKey(_ secret: Data, info: String) -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("Control-Salt".utf8), info: Data(info.utf8), count: 32)
    }

    private static func sanitizeTraceToken(_ raw: String, limit: Int) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, limit))
        for scalar in raw.unicodeScalars {
            guard out.count < limit else { break }
            if scalar.value >= 0x21 && scalar.value <= 0x7E {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.isEmpty ? "?" : out
    }

    private static func sanitizeTracePath(_ raw: String) -> String {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("rtsp://") { return "rtsp:" }
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") { return "http:" }
        return sanitizeTraceToken(raw, limit: 48)
    }

    private func encryptChunked(_ message: Data, cipher: HAPSecureSession) throws -> Data {
        var output = Data()
        var offset = message.startIndex
        repeat {
            let end = min(
                message.endIndex,
                message.index(offset, offsetBy: Self.cipherChunk, limitedBy: message.endIndex)
                    ?? message.endIndex)
            output.append(try cipher.encrypt(Data(message[offset..<end])))
            offset = end
        } while offset < message.endIndex
        return output
    }
}
