import SwiftUI
import WidgetKit

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// Native iOS Lock Screen and Dynamic Island Live Activity for Now Playing.
/// Uses the existing ``NowPlayingActivityAttributes`` contract with zero polling timers.
@available(iOS 16.2, *)
struct NowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingActivityAttributes.self) { context in
            LockScreenLiveActivityView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.86))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(SharedConstants.openAppURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.smartDJActive ? "waveform.circle.fill" : "music.note")
                        .font(.title2)
                        .foregroundStyle(context.state.smartDJActive ? .pink : .white)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.state.title)
                            .font(.headline)
                            .lineLimit(1)
                            .foregroundStyle(.white)
                        Text(context.state.artist)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: context.state.progress)
                        .tint(.pink)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.smartDJActive ? "waveform" : "music.note")
                    .foregroundStyle(context.state.smartDJActive ? .pink : .white)
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: "music.note")
                    .foregroundStyle(.pink)
            }
            .widgetURL(SharedConstants.openAppURL)
        }
    }
}

@available(iOS 16.2, *)
private struct LockScreenLiveActivityView: View {
    let state: NowPlayingActivityAttributes.ContentState

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: state.smartDJActive ? "waveform.circle.fill" : "music.note.tv.fill")
                    .font(.title2)
                    .foregroundStyle(state.smartDJActive ? .pink : .white.opacity(0.9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.artist)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: state.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
            }
            ProgressView(value: state.progress)
                .tint(.pink)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
#endif
