// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/AgentWidget/AgentLiveActivityWidget.swift
//
// [Daypost] Upstream's layout: the Assistant's name and the number of running
// chats, the chat on show with what it is doing and a run clock, a check
// mark when all are done. Without the audio pill and loop counter.
import ActivityKit
import SwiftUI
import WidgetKit

struct AssistantLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AssistantActivityAttributes.self) { context in
            AssistantLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(night)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(state.name, systemImage: "sparkles")
                        .font(.caption.bold())
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.15), in: Capsule())
                        .padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    AssistantCountBadge(state: state)
                        .padding(.trailing, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let session = state.current {
                        AssistantSessionRow(session: session, state: state, startDate: context.attributes.startDate)
                            .padding(.horizontal, 8)
                            .padding(.top, 4)
                    }
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                    Text("\(state.active)").bold().contentTransition(.numericText())
                }
                .font(.callout)
            } compactTrailing: {
                Image(systemName: state.allCompleted ? "checkmark.circle.fill" : (state.current?.icon ?? "ellipsis"))
                    .foregroundStyle(state.allCompleted ? .green : gold)
            } minimal: {
                Image(systemName: state.allCompleted ? "checkmark.circle.fill" : "sparkles")
                    .foregroundStyle(state.allCompleted ? .green : gold)
            }
            .widgetURL(URL(string: "daypost://assistant"))
        }
    }
}

private struct AssistantCountBadge: View {
    let state: AssistantActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 3) {
            if state.allCompleted {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("\(state.sessions.count)")
            } else {
                Text("\(state.active)").contentTransition(.numericText())
                Text(state.active == 1 ? "chat" : "chats")
            }
        }
        .font(.caption.bold())
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background((state.allCompleted ? Color.green.opacity(0.18) : .white.opacity(0.15)), in: Capsule())
    }
}

private struct AssistantSessionRow: View {
    let session: AssistantActivityAttributes.Session
    let state: AssistantActivityAttributes.ContentState
    let startDate: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "bubble.left.fill").font(.caption).foregroundStyle(gold)
                Text(session.title).font(.callout.bold()).lineLimit(1)
                if state.sessions.count > 1 {
                    Text("\(state.index + 1)/\(state.sessions.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 6)
                if let finishedAt = state.finishedAt {
                    Text(Duration.seconds(max(0, finishedAt.timeIntervalSince(startDate))).formatted(.time(pattern: .minuteSecond)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(timerInterval: startDate...Date.distantFuture, countsDown: false)
                        .font(.caption2.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 52)
                }
            }
            HStack(spacing: 5) {
                Image(systemName: session.isCompleted ? "checkmark.circle.fill" : session.icon)
                    .font(.caption)
                    .foregroundStyle(session.isCompleted ? .green : gold)
                Text(session.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct AssistantLockScreenView: View {
    let attributes: AssistantActivityAttributes
    let state: AssistantActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(state.name, systemImage: "sparkles").font(.subheadline.bold())
                Spacer()
                AssistantCountBadge(state: state)
            }
            ForEach(Array(state.sessions.prefix(3).enumerated()), id: \.offset) { _, session in
                AssistantSessionRow(session: session, state: state, startDate: attributes.startDate)
            }
        }
        .foregroundStyle(.white)
        .padding(14)
    }
}
