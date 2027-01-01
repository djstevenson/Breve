import BreveSyncAPI
import Foundation

/// The sync server over HTTPS, with this device's bearer token (SYNC-API.md).
public struct HTTPSyncTransport: SyncTransport {
  /// The server, e.g. `https://breve.example.com` (paths like `/v1/changes` are added to it).
  public let baseURL: URL
  let token: String
  let session: URLSession

  public init(baseURL: URL, token: String, session: URLSession = .shared) {
    self.baseURL = baseURL
    self.token = token
    self.session = session
  }

  public func info() async throws -> InfoResponse {
    try await get(.info)
  }

  public func pull(after: Int64, limit: Int) async throws -> ChangesResponse {
    try await get(.changes, query: [
      URLQueryItem(name: SyncAPI.Query.after, value: String(after)),
      URLQueryItem(name: SyncAPI.Query.limit, value: String(limit)),
    ])
  }

  public func snapshot(page: String?, limit: Int) async throws -> SnapshotResponse {
    var query = [URLQueryItem(name: SyncAPI.Query.limit, value: String(limit))]
    if let page { query.append(URLQueryItem(name: SyncAPI.Query.page, value: page)) }
    return try await get(.snapshot, query: query)
  }

  public func push(_ changes: [PushChange]) async throws -> PushResponse {
    var request = request(.changes, method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try SyncAPI.makeEncoder().encode(PushRequest(changes: changes))
    return try decode(PushResponse.self, from: try await send(request))
  }

  public func hasBlob(_ sha256: String) async throws -> Bool {
    do {
      _ = try await send(request(.blob(sha256: sha256), method: "HEAD"))
      return true
    } catch SyncTransportError.notFound {
      return false
    }
  }

  public func putBlob(_ data: Data, sha256: String) async throws {
    var request = request(.blob(sha256: sha256), method: "PUT")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    _ = try checked(try await session.upload(for: request, from: data))
  }

  public func blob(_ sha256: String) async throws -> Data {
    try await send(request(.blob(sha256: sha256)))
  }

  // MARK: Requests

  func request(_ endpoint: SyncAPI.Endpoint, method: String = "GET", query: [URLQueryItem] = []) -> URLRequest {
    var url = endpoint.components.reduce(baseURL) { $0.appending(component: $1) }
    if !query.isEmpty { url.append(queryItems: query) }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
  }

  private func get<T: Decodable>(_ endpoint: SyncAPI.Endpoint, query: [URLQueryItem] = []) async throws -> T {
    try decode(T.self, from: try await send(request(endpoint, query: query)))
  }

  private func send(_ request: URLRequest) async throws -> Data {
    try checked(try await session.data(for: request))
  }

  private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    try SyncAPI.makeDecoder().decode(type, from: data)
  }
}

/// The body, or the error the status stands for.
private func checked(_ result: (Data, URLResponse)) throws -> Data {
  let (data, response) = result
  let status = (response as? HTTPURLResponse)?.statusCode ?? 0
  switch status {
  case 200..<300: return data
  case 401: throw SyncTransportError.unauthorized
  case 404: throw SyncTransportError.notFound
  case 410: throw SyncTransportError.gone
  default:
    let reason = (try? SyncAPI.makeDecoder().decode(ErrorResponse.self, from: data))?.reason
    throw SyncTransportError.server(status: status, reason: reason ?? HTTPURLResponse.localizedString(forStatusCode: status))
  }
}
