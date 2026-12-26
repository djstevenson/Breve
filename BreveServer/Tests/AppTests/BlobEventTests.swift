@testable import App
import BreveSyncAPI
import Crypto
import Fluent
import Foundation
import Testing
import VaporTesting

func sha256(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

extension ServerTests {
  @Suite struct BlobTests {
    @Test func blobsRoundTrip() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let bytes = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let sha = sha256(bytes)
        let path = "/v1/blobs/\(sha)"

        #expect(try await app.testing().sendRequest(.HEAD, path, headers: bearer(mac.token)).status == .notFound)
        #expect(try await app.testing().sendRequest(.GET, path, headers: bearer(mac.token)).status == .notFound)

        for _ in 1...2 {  // Uploading twice is harmless.
          let put = try await app.testing().sendRequest(.PUT, path, headers: bearer(mac.token), body: ByteBuffer(data: bytes))
          #expect(put.status == .noContent)
        }

        let head = try await app.testing().sendRequest(.HEAD, path, headers: bearer(mac.token))
        #expect(head.status == .ok)
        #expect(head.headers.first(name: .contentLength) == "100000")

        let get = try await app.testing().sendRequest(.GET, path, headers: bearer(mac.token))
        #expect(get.status == .ok)
        #expect(Data(buffer: get.body) == bytes)

        // Now an attachment record for it can be pushed.
        let photo = SyncRecord(id: UUID(), changedAt: t0, payload: .attachment(.init(
          noteID: UUID(), filename: "photo.png", uti: "public.png", createdAt: t0, sha256: sha, size: Int64(bytes.count)
        )))
        _ = try appliedSeq(try await mac.push(photo))
      }
    }

    @Test func badHashesAndNamesAreRefused() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let wrong = sha256(Data("something else".utf8))
        let put = try await app.testing().sendRequest(.PUT, "/v1/blobs/\(wrong)", headers: bearer(mac.token), body: ByteBuffer(string: "hello"))
        #expect(put.status == .badRequest)
        #expect(!app.blobs.exists(wrong))

        let notAHash = try await app.testing().sendRequest(.GET, "/v1/blobs/..%2Fetc", headers: bearer(mac.token))
        #expect(notAHash.status == .badRequest)

        let anonymous = try await app.testing().sendRequest(.GET, "/v1/blobs/\(wrong)")
        #expect(anonymous.status == .unauthorized)
      }
    }
  }

  @Suite struct EventTests {
    @Test func devicesHearAboutPushes() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let other = try await TestDevice("Home Mac", in: app)
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        let port = try #require(app.http.server.shared.localAddress?.port)

        // Without a token there's no socket.
        await #expect(throws: (any Error).self) {
          try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/v1/events", on: app.eventLoopGroup) { _ in }.get()
        }

        let (messages, received) = AsyncStream.makeStream(of: String.self)
        let (sockets, connected) = AsyncStream.makeStream(of: WebSocket.self)
        try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/v1/events", headers: bearer(other.token), on: app.eventLoopGroup) { socket in
          socket.onText { _, text in received.yield(text) }
          connected.yield(socket)
        }.get()
        let client = try #require(await sockets.first { _ in true })
        // The server registers the socket just after the upgrade completes.
        for _ in 0..<100 where await app.events.connectionCount == 0 {
          try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await app.events.connectionCount == 1)

        let seq = try appliedSeq(try await mac.push(tag("ideas")))
        var iterator = messages.makeAsyncIterator()
        let text = try #require(await iterator.next())
        let event = try SyncAPI.makeDecoder().decode(ServerEvent.self, from: Data(text.utf8))
        #expect(event == .changed(seq: seq))

        // Closing the socket removes it from the hub. (Otherwise shutdown waits for it.)
        try await client.close()
        for _ in 0..<100 where await app.events.connectionCount > 0 {
          try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await app.events.connectionCount == 0)
        await app.server.shutdown()
      }
    }
  }

  @Suite struct PurgeTests {
    @Test func oldTombstonesArePurged() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let old = tag("old")
        let recent = tag("recent")
        let live = tag("live")
        let seqs = try await mac.push([old, recent, live].map { PushChange(record: $0, baseSeq: nil) }).map(appliedSeq)
        let oldGone = try appliedSeq(try await mac.push(.tombstone(kind: .tag, id: old.id, changedAt: t0 + 1), baseSeq: seqs[0]))
        _ = try appliedSeq(try await mac.push(.tombstone(kind: .tag, id: recent.id, changedAt: t0 + 1), baseSeq: seqs[1]))

        // Pretend the first tombstone was stored long ago.
        let row = try #require(try await TagRow.find(old.id, on: app.db))
        row.storedAt = Date().addingTimeInterval(-Double(SyncAPI.tombstoneRetentionDays + 1) * 86_400)
        try await row.save(on: app.db)

        let (count, purgedThrough) = try await TombstonePurge.run(on: app.db)
        #expect(count == 1 && purgedThrough == oldGone)
        #expect(try await TagRow.find(old.id, on: app.db) == nil)
        #expect(try await TagRow.find(recent.id, on: app.db) != nil)

        let gone = try await app.testing().sendRequest(.GET, "/v1/changes?after=\(oldGone - 1)", headers: bearer(mac.token))
        #expect(gone.status == .gone)
        #expect(try await mac.pull(after: oldGone).records.map(\.id) == [recent.id])

        // Running it again changes nothing.
        #expect(try await TombstonePurge.run(on: app.db) == (0, oldGone))
      }
    }
  }
}
