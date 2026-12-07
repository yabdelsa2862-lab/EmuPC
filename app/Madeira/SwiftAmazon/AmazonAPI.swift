// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 EmuPC contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import Security

// Amazon Games (Prime Gaming) services: the HTTPS endpoints the Amazon Games app for
// Windows uses, as Nile (github.com/imLinguin/nile, GPL-3.0) and Heroic use them on
// Linux. Sign-in is Amazon's own web login for a registered device: the login page
// redirects to amazon.com with a one-use authorization code, which registers this
// device and returns an access and refresh token. The tokens live in one Keychain
// item; nothing else stores them. Log lines name operations and HTTP statuses only,
// never a token, code, name or account id.

/// The signed-in account, as stored in the Keychain.
struct AmazonSession: Codable, Sendable {
    var userID: String
    var name: String
    var accessToken: String
    var accessExpires: Date
    var refreshToken: String
    /// The device serial Amazon registered (the library request's hardware hash).
    var serial: String
}

enum AmazonAPIError: LocalizedError, Equatable {
    case signedOut
    case http(Int)
    case invalid(String)
    case manifest(String)

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to Amazon Games to continue."
        case .http(let status): return "Amazon's server answered with HTTP \(status). Try again later."
        case .invalid(let what): return "Amazon sent an unexpected answer (\(what))."
        case .manifest(let what): return "The game's file list from Amazon could not be read (\(what)). Try again."
        }
    }

    /// Short and credential-free, for the log.
    var reason: String {
        switch self {
        case .signedOut: return "signed-out"
        case .http(let status): return "http-\(status)"
        case .invalid(let what): return "invalid-\(what)"
        case .manifest(let what): return "manifest-\(what)"
        }
    }
}

/// A game the account is entitled to.
struct AmazonEntitlement: Sendable {
    var entitlementID: String
    var productID: String
    var title: String
    var sku: String
    var cover: URL?
    var wide: URL?
}

/// One file of a build: its path inside the game folder ("\" separators as Amazon
/// stores them), size and content hash.
struct AmazonManifestFile: Sendable, Hashable {
    enum Algorithm: Int, Sendable { case sha256 = 0, shake128 = 1 }
    var path: String
    var size: Int64
    var algorithm: Algorithm
    var hash: Data
    var hashHex: String { hash.map { String(format: "%02x", $0) }.joined() }
}

/// A build's file list (manifest.proto): a 4-byte big-endian header length, the
/// ManifestHeader message (compression, hash, RSA signature), then the Manifest
/// message, LZMA-compressed and signed with Amazon's key. Only the first package
/// is installed, as Nile does.
struct AmazonManifest: Sendable {
    var files: [AmazonManifestFile]

    /// Amazon's manifest signing key (the one Nile embeds), SubjectPublicKeyInfo DER.
    private static let publicKeyBase64 = """
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA6fSRMUi3VpTtv9P4+KvM\
    AcAIP4SYbTQfB1ns7vyUjsj8nrF2lGNtQTtGLnrNmM2ElZ2R7VmQtNiRtPMxToIW\
    Rajin0H0OyzGrHA8P6w96Mj4q1JeORCzJeVFgLOBClCCMmB+5bJBWnJcq/sEMwu9\
    gGynCeiYNLt7ZMVpL1GOsNjl+yLk7OMMGpMj1JWCVFfgYE9Lud1QZJllFAWhRBoT\
    wTctAUZTikObFUoBm+KEiCsKIcay4WOybvJwxTNBUl2GL8c+ihrT2ntLPpb9aIJE\
    /gXU3Ihl5oXe/0P/QN0CRu/ybXWLiGzIYqKIok4nepkdo8V3gWR55K801pOuck0B\
    awIDAQAB
    """

    static func parse(_ data: Data) throws -> AmazonManifest {
        let bytes = [UInt8](data)
        guard bytes.count > 4 else { throw AmazonAPIError.manifest("short") }
        let headerSize = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        guard headerSize > 0, 4 + headerSize <= bytes.count else { throw AmazonAPIError.manifest("header-size") }
        // proto2 leaves a field at its default (0: none, sha256_with_rsa) out of the message.
        var compression = 0, signatureAlgorithm = 0
        var signature = Data()
        var header = ProtoReader(bytes[4 ..< 4 + headerSize])
        while let (field, value) = try header.next() {
            switch (field, value) {
            case (1, .bytes(let body)):
                var settings = ProtoReader(body)
                while let (f, v) = try settings.next() { if f == 1, case .varint(let n) = v { compression = Int(n) } }
            case (3, .bytes(let body)):
                var sig = ProtoReader(body)
                while let (f, v) = try sig.next() {
                    if f == 1, case .varint(let n) = v { signatureAlgorithm = Int(n) }
                    if f == 2, case .bytes(let b) = v { signature = Data(b) }
                }
            default: break
            }
        }
        let body = Data(bytes[(4 + headerSize)...])
        let raw: Data
        switch compression {
        case 0: raw = body
        case 1: raw = try decompress(body)
        default: throw AmazonAPIError.manifest("compression-\(compression)")
        }
        guard signatureAlgorithm == 0 else { throw AmazonAPIError.manifest("signature-algorithm") }
        guard verify(raw, signature: signature) else { throw AmazonAPIError.manifest("signature") }

        var files: [AmazonManifestFile] = []
        var manifest = ProtoReader(ArraySlice([UInt8](raw)))
        var firstPackage = true
        while let (field, value) = try manifest.next() {
            guard field == 1, case .bytes(let packageBody) = value else { continue }
            defer { firstPackage = false }
            guard firstPackage else { continue }
            var package = ProtoReader(packageBody)
            while let (f, v) = try package.next() {
                guard f == 2, case .bytes(let fileBody) = v else { continue }
                var path = "", size: Int64 = 0, algorithm = 0
                var hash = Data()
                var file = ProtoReader(fileBody)
                while let (ff, fv) = try file.next() {
                    switch (ff, fv) {
                    case (1, .bytes(let b)): path = String(decoding: b, as: UTF8.self)
                    case (3, .varint(let n)): size = Int64(bitPattern: n)
                    case (5, .bytes(let b)):
                        var h = ProtoReader(b)
                        while let (hf, hv) = try h.next() {
                            if hf == 1, case .varint(let n) = hv { algorithm = Int(n) }
                            if hf == 2, case .bytes(let hb) = hv { hash = Data(hb) }
                        }
                    default: break
                    }
                }
                guard !path.isEmpty, size >= 0, let alg = AmazonManifestFile.Algorithm(rawValue: algorithm), !hash.isEmpty else {
                    throw AmazonAPIError.manifest("file")
                }
                files.append(AmazonManifestFile(path: path, size: size, algorithm: alg, hash: hash))
            }
        }
        guard !files.isEmpty else { throw AmazonAPIError.manifest("empty") }
        return AmazonManifest(files: files)
    }

    private static func decompress(_ data: Data) throws -> Data {
        var out: UnsafeMutablePointer<UInt8>?
        var size = 0
        let status = data.withUnsafeBytes { raw -> Int32 in
            lzma_shim_auto_decode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, 512 << 20, &out, &size)
        }
        guard status == 0, let out else { throw AmazonAPIError.manifest("lzma-\(status)") }
        defer { free(out) }
        return Data(bytes: out, count: size)
    }

    /// PKCS #1 v1.5 RSA with SHA-256 over the decompressed manifest.
    private static func verify(_ message: Data, signature: Data) -> Bool {
        guard let spki = Data(base64Encoded: publicKeyBase64), spki.count > 24 else { return false }
        // The 24-byte SubjectPublicKeyInfo prefix of a 2048-bit RSA key; Security wants the PKCS #1 key after it.
        let pkcs1 = spki.dropFirst(24)
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
                                         kSecAttrKeySizeInBits as String: 2048]
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil)
    }
}

/// Just enough protobuf for manifest.proto: varints and length-delimited fields.
struct ProtoReader {
    enum Value { case varint(UInt64), bytes(ArraySlice<UInt8>), skipped }
    private var bytes: ArraySlice<UInt8>
    private var index: Int
    init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes; index = bytes.startIndex }

    private mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0, shift: UInt64 = 0
        while true {
            guard index < bytes.endIndex, shift < 64 else { throw AmazonAPIError.manifest("varint") }
            let byte = bytes[index]; index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    mutating func next() throws -> (Int, Value)? {
        guard index < bytes.endIndex else { return nil }
        let key = try varint()
        let field = Int(key >> 3)
        switch key & 7 {
        case 0: return (field, .varint(try varint()))
        case 1: guard index + 8 <= bytes.endIndex else { throw AmazonAPIError.manifest("fixed64") }; index += 8; return (field, .skipped)
        case 5: guard index + 4 <= bytes.endIndex else { throw AmazonAPIError.manifest("fixed32") }; index += 4; return (field, .skipped)
        case 2:
            let length = try varint()
            guard length <= UInt64(bytes.endIndex - index) else { throw AmazonAPIError.manifest("length") }
            let end = index + Int(length)
            defer { index = end }
            return (field, .bytes(bytes[index ..< end]))
        default: throw AmazonAPIError.manifest("wire-type")
        }
    }
}

enum AmazonLog {
    static func event(_ message: String) { LogStore.shared.log(message) }
}

/// A login in progress: the page to show and what registering the device needs after it.
struct AmazonLogin: Sendable {
    var url: URL
    var verifier: String
    var serial: String
    var clientID: String
}

actor AmazonAPI {
    static let shared = AmazonAPI()

    static let deviceType = "A2UMVHOX7UP4V7"
    private static let marketplace = "ATVPDKIKX0DER"
    private static let api = URL(string: "https://api.amazon.com")!
    private static let distribution = URL(string: "https://gaming.amazon.com/api/distribution/v2/public")!
    private static let entitlementsURL = URL(string: "https://gaming.amazon.com/api/distribution/entitlements")!
    /// The Amazon Games app's own download channel (its Fuel SDK, which games load).
    private static let launcherChannel = URL(string: "https://gaming.amazon.com/api/distribution/v2/public/download/channel/87d38116-4cbf-4af0-a371-a5b498975346")!
    private static let agent = "com.amazon.agslauncher.win/3.0.9202.1"
    private static let appName = "AGSLauncher for Windows"
    private static let appVersion = "1.0.0"

    private static let service = "madeira.amazon.tokens"
    private static let account = "session"

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["User-Agent": "AGSLauncher/1.0.0"]
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()
    private var cached: AmazonSession?
    private var refreshing: Task<AmazonSession, Error>?

    // MARK: Login

    /// A fresh device serial, PKCE verifier and Amazon's login page for them.
    nonisolated static func newLogin() -> AmazonLogin {
        var random = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        let verifier = base64URL(Data(random))
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let serial = UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        let clientID = Data((serial + "#" + deviceType).utf8).map { String(format: "%02x", $0) }.joined()
        var components = URLComponents(string: "https://www.amazon.com/ap/signin")!
        components.queryItems = [
            URLQueryItem(name: "openid.ns", value: "http://specs.openid.net/auth/2.0"),
            URLQueryItem(name: "openid.claimed_id", value: "http://specs.openid.net/auth/2.0/identifier_select"),
            URLQueryItem(name: "openid.identity", value: "http://specs.openid.net/auth/2.0/identifier_select"),
            URLQueryItem(name: "openid.mode", value: "checkid_setup"),
            URLQueryItem(name: "openid.oa2.scope", value: "device_auth_access"),
            URLQueryItem(name: "openid.ns.oa2", value: "http://www.amazon.com/ap/ext/oauth/2"),
            URLQueryItem(name: "openid.oa2.response_type", value: "code"),
            URLQueryItem(name: "openid.oa2.code_challenge_method", value: "S256"),
            URLQueryItem(name: "openid.oa2.client_id", value: "device:" + clientID),
            URLQueryItem(name: "language", value: "en_US"),
            URLQueryItem(name: "marketPlaceId", value: marketplace),
            URLQueryItem(name: "openid.return_to", value: "https://www.amazon.com"),
            URLQueryItem(name: "openid.pape.max_auth_age", value: "0"),
            URLQueryItem(name: "openid.assoc_handle", value: "amzn_sonic_games_launcher"),
            URLQueryItem(name: "pageId", value: "amzn_sonic_games_launcher"),
            URLQueryItem(name: "openid.oa2.code_challenge", value: challenge),
        ]
        // URLComponents leaves ":" and "/" in values; Amazon accepts them as Python's urlencode would send them encoded.
        components.percentEncodedQuery = components.queryItems?.map {
            "\(encode($0.name))=\(encode($0.value ?? ""))"
        }.joined(separator: "&")
        return AmazonLogin(url: components.url!, verifier: verifier, serial: serial, clientID: clientID)
    }

    nonisolated private static func encode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The authorization code in the page Amazon's login redirects to, or nil.
    nonisolated static func authorizationCode(in url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased(), host == "amazon.com" || host.hasSuffix(".amazon.com"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return items.first { $0.name == "openid.oa2.authorization_code" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Registers this device with the code from the login page and keeps the tokens.
    func signIn(code: String, login: AmazonLogin) async throws -> AmazonSession {
        let body: [String: Any] = [
            "auth_data": [
                "authorization_code": code, "client_domain": "DeviceLegacy", "client_id": login.clientID,
                "code_algorithm": "SHA-256", "code_verifier": login.verifier, "use_global_authentication": false,
            ] as [String: Any],
            "registration_data": [
                "app_name": Self.appName, "app_version": Self.appVersion, "device_model": "Windows", "device_name": NSNull(),
                "device_serial": login.serial, "device_type": Self.deviceType, "domain": "Device", "os_version": "10.0.19044.0",
            ] as [String: Any],
            "requested_extensions": ["customer_info", "device_info"],
            "requested_token_type": ["bearer", "mac_dms"],
            "user_context_map": [String: Any](),
        ]
        let json = try await post(Self.api.appendingPathComponent("auth/register"), json: body, headers: [:], context: "register")
        guard let success = (json["response"] as? [String: Any])?["success"] as? [String: Any],
              let bearer = (success["tokens"] as? [String: Any])?["bearer"] as? [String: Any],
              let access = bearer["access_token"] as? String, let refresh = bearer["refresh_token"] as? String else {
            throw AmazonAPIError.invalid("register")
        }
        let extensions = success["extensions"] as? [String: Any]
        let customer = extensions?["customer_info"] as? [String: Any]
        let device = extensions?["device_info"] as? [String: Any]
        let value = AmazonSession(
            userID: customer?["user_id"] as? String ?? "", name: customer?["given_name"] as? String ?? customer?["name"] as? String ?? "",
            accessToken: access, accessExpires: Date().addingTimeInterval(Self.seconds(bearer["expires_in"]) - 120),
            refreshToken: refresh, serial: device?["device_serial_number"] as? String ?? login.serial)
        try store(value)
        AmazonLog.event("[amazon-api] register ok")
        return value
    }

    private static func seconds(_ value: Any?) -> TimeInterval {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String, let n = Double(s) { return n }
        return 3600
    }

    func account() -> (id: String, name: String)? {
        guard let session = try? load() else { return nil }
        return (session.userID, session.name)
    }

    /// A session whose access token is good for a few minutes more, refreshed if needed.
    func validSession() async throws -> AmazonSession {
        guard let current = try load() else { throw AmazonAPIError.signedOut }
        if current.accessExpires > Date() { return current }
        if let refreshing { return try await refreshing.value }
        let task = Task { () throws -> AmazonSession in
            let body: [String: Any] = ["source_token": current.refreshToken, "source_token_type": "refresh_token",
                                       "requested_token_type": "access_token", "app_name": Self.appName, "app_version": Self.appVersion]
            let json: [String: Any]
            do {
                json = try await post(Self.api.appendingPathComponent("auth/token"), json: body, headers: [:], context: "refresh")
            } catch AmazonAPIError.http(let status) where status == 400 || status == 401 || status == 403 {
                // The refresh token was refused: the device was deregistered or the sign-in expired.
                deleteStored()
                throw AmazonAPIError.signedOut
            }
            guard let access = json["access_token"] as? String else { throw AmazonAPIError.invalid("refresh") }
            var next = current
            next.accessToken = access
            next.accessExpires = Date().addingTimeInterval(Self.seconds(json["expires_in"]) - 120)
            try store(next)
            return next
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    /// Deregisters the device (best effort) and forgets the tokens.
    func signOut() async {
        if let current = try? load() {
            var request = URLRequest(url: Self.api.appendingPathComponent("auth/deregister"))
            request.httpMethod = "POST"
            request.setValue("bearer " + current.accessToken, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["request_metadata": ["app_name": Self.appName, "app_version": Self.appVersion]])
            _ = try? await session.data(for: request)
        }
        deleteStored()
        AmazonLog.event("[amazon-api] signed out")
    }

    // MARK: Library and downloads

    /// Every game the account is entitled to, in pages of 50.
    func entitlements() async throws -> [AmazonEntitlement] {
        let current = try await validSession()
        let hardwareHash = SHA256.hash(data: Data(current.serial.utf8)).map { String(format: "%02X", $0) }.joined()
        var next: String?
        var result: [String: AmazonEntitlement] = [:]
        var order: [String] = []
        for _ in 0..<200 {
            let body: [String: Any] = ["Operation": "GetEntitlements", "clientId": "Sonic", "syncPoint": NSNull(),
                                       "nextToken": next.map { $0 as Any } ?? NSNull(), "maxResults": 50, "productIdFilter": NSNull(),
                                       "keyId": "d5dc8b8b-86c8-4fc4-ae93-18c0def5314d", "hardwareHash": hardwareHash]
            let json = try await distribution(Self.entitlementsURL,
                                              target: "com.amazon.animusdistributionservice.entitlement.AnimusEntitlementsService.GetEntitlements",
                                              body: body, token: current.accessToken)
            for item in json["entitlements"] as? [[String: Any]] ?? [] {
                guard let id = item["id"] as? String, let product = item["product"] as? [String: Any],
                      let productID = product["id"] as? String, result[productID] == nil else { continue }
                let detail = product["productDetail"] as? [String: Any]
                let details = detail?["details"] as? [String: Any]
                func url(_ any: Any?) -> URL? { (any as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil } }
                result[productID] = AmazonEntitlement(
                    entitlementID: id, productID: productID, title: (product["title"] as? String) ?? productID,
                    sku: product["sku"] as? String ?? "",
                    cover: url(details?["backgroundUrl2"]) ?? url(detail?["iconUrl"]),
                    wide: url(details?["backgroundUrl1"]) ?? url(details?["backgroundUrl2"]))
                order.append(productID)
            }
            guard let token = json["nextToken"] as? String, !token.isEmpty else { break }
            next = token
        }
        return order.compactMap { result[$0] }
    }

    /// Where the current build of an entitled game downloads from, its version, and the
    /// CloudFront cookies Amazon may hand out with it (sent with every file request).
    func gameDownload(entitlementID: String) async throws -> (url: URL, version: String, cookie: String?) {
        let current = try await validSession()
        let json = try await distribution(Self.distribution,
                                          target: "com.amazon.animusdistributionservice.external.AnimusDistributionService.GetGameDownload",
                                          body: ["entitlementId": entitlementID, "Operation": "GetGameDownload"], token: current.accessToken)
        guard let link = json["downloadUrl"] as? String, let url = URL(string: link), url.scheme == "https" else {
            throw AmazonAPIError.invalid("download-url")
        }
        return (url, json["versionId"] as? String ?? "", Self.cookie(json))
    }

    /// downloadCookieHeaders as one Cookie header, or nil.
    nonisolated static func cookie(_ json: [String: Any]) -> String? {
        guard let headers = json["downloadCookieHeaders"] as? [String: String], !headers.isEmpty else { return nil }
        return headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// The live build version of each product, for update checks.
    func liveVersions(productIDs: [String]) async throws -> [String: String] {
        guard !productIDs.isEmpty else { return [:] }
        let current = try await validSession()
        let json = try await distribution(Self.distribution,
                                          target: "com.amazon.animusdistributionservice.external.AnimusDistributionService.GetLiveVersionIds",
                                          body: ["adgProductIds": productIDs, "Operation": "GetLiveVersions"], token: current.accessToken)
        return json["adgProductIdToVersionIdMap"] as? [String: String] ?? [:]
    }

    /// The download location of the Amazon Games app itself (no sign-in needed).
    func launcherDownload() async throws -> (url: URL, cookie: String?) {
        let (data, response) = try await session.data(from: Self.launcherChannel)
        try Self.check(response, context: "launcher-channel")
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let link = json["downloadUrl"] as? String,
              let url = URL(string: link), url.scheme == "https" else { throw AmazonAPIError.invalid("launcher-channel") }
        return (url, Self.cookie(json))
    }

    /// A build's file list.
    func manifest(base: URL, cookie: String?) async throws -> (AmazonManifest, Data) {
        var request = URLRequest(url: Self.url(base, appending: "manifest.proto"))
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: request)
        try Self.check(response, context: "manifest")
        guard data.count < 256 << 20 else { throw AmazonAPIError.manifest("size") }
        let manifest = try await Task.detached(priority: .userInitiated) { try AmazonManifest.parse(data) }.value
        return (manifest, data)
    }

    /// `base`'s path plus a component, its query kept (Amazon's download links can be signed).
    nonisolated static func url(_ base: URL, appending component: String) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base.appendingPathComponent(component) }
        components.percentEncodedPath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            ? "/" + component : components.percentEncodedPath.replacingOccurrences(of: "/+$", with: "", options: .regularExpression) + "/" + component
        return components.url ?? base.appendingPathComponent(component)
    }

    // MARK: HTTP

    private func distribution(_ url: URL, target: String, body: [String: Any], token: String) async throws -> [String: Any] {
        do {
            return try await post(url, json: body, headers: ["X-Amz-Target": target, "x-amzn-token": token, "UserAgent": Self.agent,
                                                            "Content-Encoding": "amz-1.0"], context: target.split(separator: ".").last.map(String.init) ?? "call")
        } catch AmazonAPIError.http(let status) where status == 401 || status == 403 {
            throw AmazonAPIError.signedOut
        }
    }

    private func post(_ url: URL, json body: [String: Any], headers: [String: String], context: String) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try Self.check(response, context: context)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AmazonAPIError.invalid(context) }
        return json
    }

    nonisolated static func check(_ response: URLResponse, context: String) throws {
        guard let http = response as? HTTPURLResponse else { throw AmazonAPIError.invalid(context) }
        guard (200..<300).contains(http.statusCode) else {
            AmazonLog.event("[amazon-api] \(context) http=\(http.statusCode)")
            throw AmazonAPIError.http(http.statusCode)
        }
    }

    // MARK: Keychain

    /// The stored session; nil when there is none. A Keychain that cannot be read right
    /// now (locked) throws instead, so it is never taken for a sign-out.
    private func load() throws -> AmazonSession? {
        if let cached { return cached }
        switch StoreKeychain.read(service: Self.service, account: Self.account) {
        case .found(let data):
            guard let value = try? JSONDecoder().decode(AmazonSession.self, from: data) else { return nil }
            cached = value
            return value
        case .missing: return nil
        case .unavailable: throw AmazonAPIError.invalid("keychain-locked")
        }
    }

    private func store(_ value: AmazonSession) throws {
        cached = value
        guard StoreKeychain.write(try JSONEncoder().encode(value), service: Self.service, account: Self.account) else {
            throw AmazonAPIError.invalid("keychain")
        }
    }

    private func deleteStored() {
        cached = nil
        StoreKeychain.delete(service: Self.service, account: Self.account)
    }
}
