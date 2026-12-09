// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `NativeOffloads/PlayerOffloadBridge.swift` (sessions by
// id, an AVPlayer per video, playback with `.mixWithOthers`, duration /
// codec / size read from the asset, the four-character codec name, stop
// ends the session) and the players it presents (`MinisVideoFullscreenPlayer`,
// `MinisAudioPreviewView`). Adapted for Daypost: one AVPlayer for audio and
// video, shown as a sheet over the chat with AVKit's player; the files
// browser plays media files inline the same way. Nothing leaves the device.
import AVFoundation
import AVKit
import LocalJournalCore
import SwiftUI

@MainActor
@Observable
final class AssistantMediaPlayback: AssistantMediaPlayer {
    final class Session: Identifiable {
        let id: String
        let file: String
        let isVideo: Bool
        let player: AVPlayer

        init(id: String, file: String, isVideo: Bool, player: AVPlayer) {
            self.id = id
            self.file = file
            self.isVideo = isVideo
            self.player = player
        }
    }

    /// The session on screen; the chat shows it as a sheet.
    var presented: Session?
    @ObservationIgnored private var sessions: [String: Session] = [:]

    func play(_ url: URL, file: String, isVideo: Bool) async throws -> AssistantMediaStatus {
        Self.activateAudio()
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true else {
            throw AssistantMediaError.cannotPlay("This file can't be played on this device: \(file)")
        }
        let session = Session(id: id, file: file, isVideo: isVideo, player: AVPlayer(playerItem: AVPlayerItem(asset: asset)))
        sessions[id] = session
        presented = session
        session.player.play()
        var status = await Self.metadata(asset, session: session)
        status.status = "playing"
        return status
    }

    func pause(_ sessionID: String) async throws -> AssistantMediaStatus {
        let session = try find(sessionID)
        session.player.pause()
        return status(session, "paused")
    }

    func resume(_ sessionID: String) async throws -> AssistantMediaStatus {
        let session = try find(sessionID)
        if presented?.id != session.id { presented = session }
        session.player.play()
        return status(session, "playing")
    }

    func seek(_ sessionID: String, to seconds: Double) async throws -> AssistantMediaStatus {
        let session = try find(sessionID)
        await session.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        return status(session, session.player.rate > 0 ? "playing" : "paused")
    }

    func status(_ sessionID: String) async throws -> AssistantMediaStatus {
        let session = try find(sessionID)
        return status(session, session.player.rate > 0 ? "playing" : "paused")
    }

    func stop(_ sessionID: String) async throws -> AssistantMediaStatus {
        let session = try find(sessionID)
        let result = status(session, "stopped")
        end(session)
        return result
    }

    /// Closing the sheet ends its session, as upstream's dismiss does.
    func close() {
        if let presented { end(presented) }
    }

    private func end(_ session: Session) {
        session.player.pause()
        sessions[session.id] = nil
        if presented?.id == session.id { presented = nil }
    }

    private func find(_ id: String) throws -> Session {
        guard let session = sessions[id] else { throw AssistantMediaError.sessionNotFound(id) }
        return session
    }

    private func status(_ session: Session, _ state: String) -> AssistantMediaStatus {
        AssistantMediaStatus(
            sessionID: session.id, file: session.file, mediaType: session.isVideo ? "video" : "audio", status: state,
            duration: Self.seconds(session.player.currentItem?.duration), currentTime: Self.seconds(session.player.currentTime())
        )
    }

    private static func metadata(_ asset: AVURLAsset, session: Session) async -> AssistantMediaStatus {
        var status = AssistantMediaStatus(sessionID: session.id, file: session.file,
                                          mediaType: session.isVideo ? "video" : "audio", status: "playing")
        status.duration = seconds(try? await asset.load(.duration))
        for track in (try? await asset.load(.tracks)) ?? [] {
            if let description = (try? await track.load(.formatDescriptions))?.first {
                status.codec = fourCC(CMFormatDescriptionGetMediaSubType(description))
            }
            if track.mediaType == .video, let size = try? await track.load(.naturalSize) {
                status.width = Int(size.width)
                status.height = Int(size.height)
            }
        }
        return status
    }

    static func seconds(_ time: CMTime?) -> Double {
        guard let time else { return 0 }
        let value = CMTimeGetSeconds(time)
        return value.isFinite ? value : 0
    }

    /// Upstream's fourCCToString.
    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        let text = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
        return text.isEmpty ? "unknown" : text
    }

    /// Upstream plays with `.mixWithOthers` so other apps' audio is not taken over.
    static func activateAudio() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    static func isMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return MediaPlayerTool.audioExtensions.contains(ext) || MediaPlayerTool.videoExtensions.contains(ext)
    }
}

/// The player sheet over the chat.
struct AssistantMediaPlayerSheet: View {
    let session: AssistantMediaPlayback.Session
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            AssistantMediaSurface(player: session.player, isVideo: session.isVideo, name: (session.file as NSString).lastPathComponent)
                .navigationTitle((session.file as NSString).lastPathComponent)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", action: onClose).accessibilityIdentifier("media-player-done")
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 380)
        #endif
    }
}

/// AVKit's player; audio gets a waveform card above the controls.
struct AssistantMediaSurface: View {
    let player: AVPlayer
    let isVideo: Bool
    let name: String

    var body: some View {
        VideoPlayer(player: player) {
            if !isVideo {
                VStack(spacing: 12) {
                    Image(systemName: "waveform").font(.system(size: 56)).foregroundStyle(.secondary)
                    Text(name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityIdentifier("media-player")
    }
}

/// A media file in the files browser, played in place.
struct AssistantInlineMediaView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                AssistantMediaSurface(player: player, isVideo: MediaPlayerTool.videoExtensions.contains(url.pathExtension.lowercased()),
                                      name: url.lastPathComponent)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            AssistantMediaPlayback.activateAudio()
            player = AVPlayer(url: url)
        }
        .onDisappear { player?.pause() }
    }
}
