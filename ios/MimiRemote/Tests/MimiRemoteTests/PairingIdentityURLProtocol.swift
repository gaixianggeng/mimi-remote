import Foundation
import XCTest
@testable import MimiRemote

/// 每个请求均在本地终止，未知路径直接失败。夹具固定扮演 B，无跨用例共享状态。
final class PairingIdentityURLProtocol: URLProtocol {
    enum Fault: String, CaseIterable {
        case emptyClaim, missingIdentity, blankIdentity, unboundPlaceholder, unauthorized
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let fault = request.value(forHTTPHeaderField: "X-Fixture-Fault").flatMap(Fault.init(rawValue:))
            let body: Data
            var status = 200
            switch url.path {
            case "/api/pair/claim":
                body = try JSONSerialization.data(withJSONObject: [
                    "endpoint": "", "token": fault == .emptyClaim ? " " : "claimed-fixture",
                    "tailcat_address": "tailcat:stable-b"
                ])
            case "/api/version":
                let identity: String?
                switch fault {
                case .missingIdentity: identity = nil
                case .blankIdentity: identity = "  "
                case .unboundPlaceholder: identity = "unbound:profile-a"
                default: identity = " INSTALLATION-B "
                }
                if fault == .unauthorized { status = 401 }
                body = try JSONEncoder().encode(VersionResponse(
                    name: "agentd", version: "test", installationID: identity, deviceName: "Studio"
                ))
            case "/api/app-server/config":
                body = try JSONEncoder().encode(makeDirectAppServerConfig(project: makeProject(id: "fixture-b")))
            default:
                throw URLError(.fileDoesNotExist)
            }
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
