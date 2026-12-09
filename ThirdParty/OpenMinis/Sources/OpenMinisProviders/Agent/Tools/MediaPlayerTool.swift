// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `NativeOffloads/PlayerOffload.m` and
// `PlayerOffloadBridge.swift` (the `apple-player` command): play a workspace
// audio or video file in the app's player, then pause / resume / seek /
// status / stop it by session id, with upstream's extension lists, usage
// errors and result keys (session_id, file, media_type, duration, codec,
// width, height, status, current_time). Adapted for Daypost: a tool instead
// of a shell command; the app supplies the player through
// `AssistantMediaPlayer`. Nothing leaves the device.
import Foundation

public struct AssistantMediaStatus: Sendable, Equatable {
    public var sessionID: String
    public var file: String
    public var mediaType: String
    public var status: String
    public var duration: Double
    public var currentTime: Double
    public var codec: String
    public var width: Int
    public var height: Int

    public init(sessionID: String, file: String, mediaType: String, status: String, duration: Double = 0,
                currentTime: Double = 0, codec: String = "unknown", width: Int = 0, height: Int = 0) {
        self.sessionID = sessionID
        self.file = file
        self.mediaType = mediaType
        self.status = status
        self.duration = duration
        self.currentTime = currentTime
        self.codec = codec
        self.width = width
        self.height = height
    }

    /// Upstream's dictionary, as JSON.
    public var json: String {
        let dict: [String: Any] = [
            "session_id": sessionID, "file": file, "media_type": mediaType, "status": status,
            "duration": duration, "current_time": currentTime, "codec": codec, "width": width, "height": height,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

public enum AssistantMediaError: Error, LocalizedError, Equatable {
    case sessionNotFound(String)
    case cannotPlay(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound(let id): "Session '\(id)' not found"
        case .cannotPlay(let reason): reason
        }
    }
}

/// The app's player. Each `play` opens a session the other calls name.
public protocol AssistantMediaPlayer: Sendable {
    func play(_ url: URL, file: String, isVideo: Bool) async throws -> AssistantMediaStatus
    func pause(_ sessionID: String) async throws -> AssistantMediaStatus
    func resume(_ sessionID: String) async throws -> AssistantMediaStatus
    func seek(_ sessionID: String, to seconds: Double) async throws -> AssistantMediaStatus
    func status(_ sessionID: String) async throws -> AssistantMediaStatus
    func stop(_ sessionID: String) async throws -> AssistantMediaStatus
}

public struct MediaPlayerTool: AssistantTool {
    public static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "avi", "mkv", "webm", "ts", "mts", "3gp", "3g2"]
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "aif", "wma", "caf"]

    let workspace: AssistantWorkspace
    let player: any AssistantMediaPlayer

    public init(workspace: AssistantWorkspace, player: any AssistantMediaPlayer) {
        self.workspace = workspace
        self.player = player
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "media_player",
            description: "Play an audio or video file from your workspace in the app's player for the user, and control it. "
                + "action=play with path starts a session and returns its session_id, duration and, for video, codec and size; "
                + "pause, resume, status and stop take session_id; seek takes session_id and seconds. "
                + "Audio: mp3, m4a, aac, wav, flac, ogg, opus, aiff, caf. Video: mp4, m4v, mov and others the system can open.",
            parameters: [
                .init("action", .string, "play, pause, resume, seek, status or stop", required: true,
                      enumValues: ["play", "pause", "resume", "seek", "status", "stop"]),
                .init("path", .string, "File to play (for play), e.g. /attachments/uploads/song.m4a"),
                .init("session_id", .string, "Session from play (for the other actions)"),
                .init("seconds", .integer, "Position to seek to, in seconds (for seek)"),
            ],
            scope: .none, effect: .read
        )
    }

    /// Playing a file in a folder the user added is asked once per conversation.
    public func readScope(_ arguments: AssistantArguments) -> AssistantScope {
        workspace.isInMount(arguments.string("path") ?? "") ? .folders : .none
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let action = arguments.string("action") ?? ""
        do {
            if action == "play" {
                guard let path = arguments.string("path"), !path.isEmpty else {
                    return .failure("No file path provided. Usage: media_player action=play path=<file>")
                }
                guard let url = workspace.resolve(path), FileManager.default.fileExists(atPath: url.path) else {
                    return .failure("File not found: \(path)")
                }
                let ext = url.pathExtension.lowercased()
                return AssistantToolOutput(try await player.play(url, file: workspace.display(url), isVideo: Self.videoExtensions.contains(ext)).json)
            }
            guard ["pause", "resume", "seek", "status", "stop"].contains(action) else {
                return .failure("Unknown action '\(action)'. Use play, pause, resume, seek, status or stop.")
            }
            guard let id = arguments.string("session_id"), !id.isEmpty else {
                return .failure(action == "seek"
                    ? "Usage: media_player action=seek session_id=<id> seconds=<n>"
                    : "No session_id provided. Usage: media_player action=\(action) session_id=<id>")
            }
            switch action {
            case "pause": return AssistantToolOutput(try await player.pause(id).json)
            case "resume": return AssistantToolOutput(try await player.resume(id).json)
            case "status": return AssistantToolOutput(try await player.status(id).json)
            case "stop": return AssistantToolOutput(try await player.stop(id).json)
            default:
                guard let seconds = Self.seconds(arguments) else {
                    return .failure("Usage: media_player action=seek session_id=<id> seconds=<n>")
                }
                return AssistantToolOutput(try await player.seek(id, to: max(0, seconds)).json)
            }
        } catch {
            return .failure("Error: \(error.localizedDescription)")
        }
    }

    /// Lenient: a number or a numeric string, fractions kept.
    static func seconds(_ arguments: AssistantArguments) -> Double? {
        switch arguments.raw["seconds"] {
        case let value as NSNumber: value.doubleValue
        case let value as String: Double(value.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }
}
