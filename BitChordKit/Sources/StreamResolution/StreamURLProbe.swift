import BitChordCore
import Foundation

/// Reads from a URL before trusting it. Port of `StreamResolver.probe`.
///
/// This is the whole difference between a track that fails and a track that fails *visibly and
/// instantly*. A URL that 403s is indistinguishable from a good one until something reads from
/// it; handed to AVPlayer, the failure surfaces as a track that spins and never starts.
///
/// The range has to be as large as the real fetch will ask for, not a token one: a URL minted
/// for a session Google has reservations about serves small ranges to anybody and then refuses
/// the multi-megabyte ranges listening is made of. It starts past the first megabyte when the
/// file is that long, because some clients' URLs serve the opening and 403 everything after —
/// measured today for ANDROID_VR, whose URLs stop at about a minute of audio. Sixteen kilobytes
/// of the answer still have to actually arrive, so a response that stalls after its headers is
/// a failure too. The headers are the ones the media fetch will really use.
struct StreamURLProbe: Sendable {
    enum Verdict: Equatable, Sendable {
        /// Served media bytes; safe to play and to cache.
        case ok
        /// Answered, but refused this request — the client is the problem.
        case refused
        /// Never got an answer worth interpreting; blame nothing in particular.
        case unreachable
    }

    let session: URLSession
    /// Short, because waiting out a long timeout is indistinguishable from the stall being tested for.
    var timeout: TimeInterval = 6

    /// Where googlevideo stops authorising some clients' URLs (InnerTubeX: "CDN 403 after 1 MiB").
    static let authBoundaryBytes: Int64 = 1024 * 1024
    /// High-bitrate / multichannel tracks (384 kbps AAC, itag 258/328) can pass a 1 MiB probe
    /// and still 403 around 2.0–2.5 MiB (~40–50 s in).
    static let highBitrateLengthThreshold: Int64 = 6_000_000
    static let highBitrateAuthBoundaryBytes: Int64 = 2_621_440
    /// How much of the answer must actually arrive, to catch a stalled body.
    static let readBytes: Int64 = 16 * 1024
    static let refusalCodes: Set<Int> = [403, 404, 410]

    /// The byte range the probe asks for: past the auth boundary when the file is long enough,
    /// and as wide as one real range request for this client.
    static func probeRange(for url: URL) -> ClosedRange<Int64> {
        let length = url.streamQueryValue("clen").flatMap { Int64($0) }
        let start: Int64
        if let length, length >= highBitrateLengthThreshold {
            start = highBitrateAuthBoundaryBytes
        } else if let length, length > authBoundaryBytes + readBytes {
            start = authBoundaryBytes
        } else {
            start = 0
        }
        let chunk = StreamPlayerClient.rangeBytes(for: url)
        let (sum, overflow) = start.addingReportingOverflow(chunk)
        let limit = overflow ? Int64.max : sum
        let end = min(limit, length ?? Int64.max) - 1
        return start...max(start, end)
    }

    func probe(_ url: URL, headers: [String: String], videoId: String? = nil) async -> Verdict {
        let range = Self.probeRange(for: url)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        let session = self.session
        let timeout = self.timeout

        let finalRequest = request
        do {
            return try await withStreamTimeout(timeout) {
                await Self.read(finalRequest, url: url, range: range, videoId: videoId, session: session)
            }
        } catch is StreamTimeoutError {
            streamLog.warning("probe timed out after \(timeout, privacy: .public)s")
            if let videoId {
                TrackLog.w(StreamResolver.logCategory, "probe timed out after \(timeout)s (c=\(url.streamQueryValue("c") ?? "?"), itag=\(url.streamQueryValue("itag") ?? "?"))", about: videoId)
            }
            return .unreachable
        } catch {
            return .unreachable
        }
    }

    private static func read(
        _ request: URLRequest, url: URL, range: ClosedRange<Int64>, videoId: String?, session: URLSession
    ) async -> Verdict {
        let detail = "range=\(range.lowerBound)-\(range.upperBound) clen=\(url.streamQueryValue("clen") ?? "?") c=\(url.streamQueryValue("c") ?? "?") itag=\(url.streamQueryValue("itag") ?? "?") pot=\(url.streamQueryValue("pot") != nil)"
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .unreachable }
            let code = http.statusCode
            let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            if refusalCodes.contains(code) {
                streamLog.warning("probe refused: HTTP \(code) type=\(type, privacy: .public) \(detail, privacy: .public)")
                if let videoId {
                    TrackLog.w(StreamResolver.logCategory, "probe refused: HTTP \(code) type=\(type) \(detail)", about: videoId)
                }
                return .refused
            }
            if !(200...299).contains(code) && code != 416 {
                streamLog.warning("probe unreachable: HTTP \(code) type=\(type, privacy: .public) \(detail, privacy: .public)")
                if let videoId {
                    TrackLog.w(StreamResolver.logCategory, "probe unreachable: HTTP \(code) type=\(type) \(detail)", about: videoId)
                }
                return .unreachable
            }
            // A refusal dressed as a success: an error page, or the consent/captcha
            // interstitial, rather than audio.
            if !type.hasPrefix("audio/") {
                streamLog.warning("probe non-audio: HTTP \(code) type=\(type, privacy: .public) \(detail, privacy: .public)")
                if let videoId {
                    TrackLog.w(StreamResolver.logCategory, "probe non-audio: HTTP \(code) type=\(type) \(detail)", about: videoId)
                }
                return .refused
            }
            // Headers can arrive long before a body that never does. Insisting on the bytes is
            // the point: a trickle that yields its first byte and stalls is a failure too.
            var received: Int64 = 0
            for try await _ in bytes {
                received += 1
                if received >= readBytes { return .ok }
            }
            streamLog.warning("probe short body: \(received)/\(readBytes)B HTTP \(code) \(detail, privacy: .public)")
            if let videoId {
                TrackLog.w(StreamResolver.logCategory, "probe short body: \(received)/\(readBytes)B HTTP \(code) \(detail)", about: videoId)
            }
            return .unreachable
        } catch {
            if !(error is CancellationError) {
                streamLog.warning("probe failed: \(error.localizedDescription, privacy: .public)")
                if let videoId {
                    TrackLog.w(StreamResolver.logCategory, "probe failed: \(error.localizedDescription) \(detail)", about: videoId)
                }
            }
            return .unreachable
        }
    }
}
