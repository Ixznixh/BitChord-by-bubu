import Foundation

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// Lightweight ActivityKit bridge that keeps the Lock Screen / Dynamic Island Live Activity
/// synchronized with Now Playing state without polling timers.
@MainActor
final class LiveActivityCoordinator {
    static let shared = LiveActivityCoordinator()

    private var lastState: NowPlayingActivityAttributes.ContentState?

    private init() {}

    func sync(
        videoId: String?,
        title: String,
        artist: String,
        isPlaying: Bool,
        positionSeconds: Double,
        durationSeconds: Double,
        smartDJActive: Bool = false
    ) {
        guard #available(iOS 16.2, *) else { return }
        guard let videoId, !videoId.isEmpty else {
            endAll()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let nextState = NowPlayingActivityAttributes.ContentState(
            videoId: videoId,
            title: title,
            artist: artist,
            isPlaying: isPlaying,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            smartDJActive: smartDJActive
        )
        // Avoid redundant IPC updates when nothing visible changed.
        if let last = lastState,
           last.videoId == nextState.videoId,
           last.title == nextState.title,
           last.artist == nextState.artist,
           last.isPlaying == nextState.isPlaying,
           last.smartDJActive == nextState.smartDJActive,
           abs(last.positionSeconds - nextState.positionSeconds) < 15 {
            return
        }
        let content = ActivityContent(state: nextState, staleDate: Date().addingTimeInterval(300))
        if let current = Activity<NowPlayingActivityAttributes>.activities.first {
            lastState = nextState
            Task { await current.update(content) }
        } else {
            let attributes = NowPlayingActivityAttributes()
            if (try? Activity<NowPlayingActivityAttributes>.request(attributes: attributes, content: content, pushType: nil)) != nil {
                lastState = nextState
            }
        }
    }

    func endAll() {
        guard #available(iOS 16.2, *) else { return }
        lastState = nil
        let activities = Activity<NowPlayingActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        Task {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
#endif
