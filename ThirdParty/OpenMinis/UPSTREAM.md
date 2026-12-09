# OpenMinis, ported

- Upstream: https://github.com/OpenMinis/OpenMinis
- Commit: `1a71df0`
- Licence: GNU GPL version 3 (`LICENSE` here and at the repository root).
  Upstream files carry no header of their own, so each ported file starts with
  one naming the project, licence and upstream path. Keep it.

## State

**Slice 1: the provider layer** and **slice 2: the app on the bridge** are
done. Core (`LocalJournalCore`, iOS and macOS, and SwiftPM) links
`OpenMinisProviders`; AI drafts, Quick Test and the Trips extraction send
through `OpenMinisBridge.send` with model-group fallback. Only
`Sources/LocalJournalCore/DiaryAIBridge.swift` and `DiaryAIBridgeConfig.swift`
import the package (`verify-architecture-boundaries` holds this).
`OpenMinisProviders` is a **dynamic** product: Core is a static library, and a
static product would be archived into it and linked again by the app
(duplicate symbols). Each binary that takes Core links and embeds the
framework (`embed: true`; the checks tool finds it through its rpath). Key checks
and model lists still use Daypost's own requests. The Assistant (`AssistantSecretStore.swift`, which re-exports
the package to the app, and `Sources/LocalJournalApp/Assistant*.swift`) also
uses it.

## What is here

`Sources/OpenMinisProviders/Upstream/` holds 39 upstream files under their
upstream paths: provider types, instances and the config store and database;
model entries, groups and the group router; thinking rules; the models.dev
catalog; the Anthropic, OpenAI (Chat and Responses) and Gemini clients; the
OpenRouter, xAI and Kimi model lists; `LLMError`; `LLMSessionRegistry` and
`LogRedaction`.

## Setup screens (slice 3, written for Daypost)

Daypost's AI settings (`DiaryAISettings`) stay the one source of truth, which
the Assistant also reads; the screens follow upstream's layout on top of it
rather than copying upstream's views, which are tied to its SQLite/iCloud
config store and Keychain helper:

- `Sources/LocalJournalApp/DiaryAIProvidersView.swift` after
  `ProviderInstancesView` / `ProviderInstanceDetailView`: every provider added,
  default first, drag to reorder (the stored order, `diaryAI.order`, is the
  default group's order); per provider: key, address, model, check, Quick
  Test, what it may be sent (drafts and each Trips purpose, asked one by one),
  removal.
- `DiaryAIModelPickerView.swift` after `UnifiedModelPicker`,
  `ModelGroupsView` / `ModelGroupDetailView` and `ModelQuickTestSheet`: all
  models with search, the Default badge, Quick Test per model through the
  bridge, and the default group with a test of every member.
- `DiaryAIVendorSignInView.swift` and Core `DiaryAIVendorOAuth.swift` after
  upstream's sign-in sheets: a browser sign-in with PKCE and a device code,
  token refresh, tokens in this device's Keychain only. Every address, client
  ID and scope comes from the untracked `Config/AIVendors.xcconfig`; none is
  built in and all are off. Using a sign-in's token for requests is not wired
  yet: no vendor has issued Daypost a client.

Copied unchanged apart from the header and `public`:
`Upstream/Views/Providers/ModelSearchScorer.swift`.

## Chat sync (written for Daypost, after upstream's Agent/Sync)

- `Agent/Sync/AssistantChatSync.swift` (package): upstream's rules on
  Daypost's one-file-per-conversation store: dirty marks from every store
  write (`AssistantStoreObserver`), merge by message id with the newer side's
  title, tombstones kept 30 days so a deleted chat cannot come back, no echo
  of remote writes. Tested with a fake two-device cloud.
- `Sources/LocalJournalCloudKit/CloudKitAssistantChatRemote.swift`: the
  CKSyncEngine transport after `CloudSyncEngine.swift` (state saved between
  launches, server system fields reused, `serverRecordChanged` merged and
  resent, zone-deleted guard), in one zone of Daypost's own container.
  Reached only from the official targets (`Sources/LocalJournalOfficial`).

## MCP (ported, `Agent/MCP/`)

- `MCPServerConfig.swift`: upstream's `MCPServerConfig`, `MCPOAuthConfig`
  and the JSON import/export (`mcpServers`, `{name: entry}`, one entry).
  Daypost adds `toolPermissions` (Ask / Allow / Off per tool).
- `MCPHTTPTransport.swift`: the guest CLI's `transport/http.py` in Swift:
  streamable HTTP (JSON or SSE body), one handshake, `Mcp-Session-Id`, one
  fresh handshake on a session error, one OAuth refresh on 401. No `$VAR`
  expansion (no environment on iOS); https, or http only on the local network.
- `MCPOAuth.swift`: `MCPOAuthDiscovery` (RFC 9728 → 8414 → 7591, registered
  as Daypost's own public client) and `MCPOAuthController` (PKCE, RFC 8707
  resource, tokens in this device's Keychain). The browser step is the app's
  `webAuthenticationSession` on `daypost-mcp://`; no loopback server, no
  guest token file.
- `MCPStore.swift`: servers in `Application Support/Assistant-MCP/servers.json`
  (excluded from backups), the tools each server listed, the prompt snippet.
  Not ported yet: per-session overrides and the iCloud MCPServerItem sync.
- `MCPTools.swift` (written for Daypost): upstream's agent runs
  `minis-mcp-cli tools` / `call` in its shell; here those are the tools
  `mcp_list_tools` (a read of the `mcp` scope) and `mcp_call` (shown with its
  arguments and asked each time unless the tool is set to Allow).
- Screens: `Sources/LocalJournalApp/AssistantMCPViews.swift`, after
  `Views/MCP` (list, form, JSON import, tools with a consent choice each).
- STDIO servers import and export unchanged but do not run: Daypost has no
  guest shell.

## Local changes to upstream files

Only the header, `[Daypost]` guards so they build on macOS, and `[Daypost]`
lines in the OpenAI and Gemini clients that make their sessions cache-free and
stubbable (`OpenMinisTransport`):

- `Providers/ProviderConfigStore.swift`: UIKit notifications, application state
  and the tracking run loop mode.
- `Providers/Anthropic/AnthropicAgentProvider.swift`: UIKit image downscaling.
- `Providers/OpenAI/OpenAIProvider.swift`: `os_proc_available_memory`.

To merge a newer upstream, copy the files again, re-add the header and reapply
those guards.

Agent files (`Upstream/Agent/`), copied unchanged apart from the header:

- `Agent/ToolLoopDetector.swift`.
- `Agent/Chat/ToolTitleReminder.swift`: only the `ToolTitleReminder` block
  (upstream lines 14 and 19-72) of `Agent/Chat/AIChatViewModel+ConcurrentTools.swift`.

## The Assistant (`Sources/OpenMinisProviders/Agent/`, written for Daypost)

OpenMinis's chat (`AIChatViewModel`, `ChatStore`, `Views/Chat`) is not copied:
it is one object over 40 files tied to iSH, CloudKit sync and a UIKit list.
`AssistantChat` is a small agent loop on the ported agent providers that keeps
upstream's rules (round cap, `ToolLoopDetector`, `tool_title`, hand-over to the
next connection before any output, no `tool_use` left without a result,
reasoning echoed in memory only). Tools, consent and the plan:
`docs/ai/assistant-port-plan.md`.

`Agent/Tools/` (also written for Daypost, none in upstream): `web_fetch`
(stands in for `browser_use`), email over read-only IMAP, Calendar and
Reminders, Photos with on-device Vision. The app adds the journal, footprint
and trip tools, the chat sheet and the settings (`Sources/LocalJournalApp/Assistant*.swift`).

## Stand-ins (`Sources/OpenMinisProviders/Shims/`, written for Daypost)

- `ExcludedSignIns.swift`: sign-ins that present themselves as another
  company's app (Claude Code, Codex, Gemini CLI, Antigravity, Copilot, and the
  Grok and Kimi command-line tools) are **not ported**. Each reports "not signed
  in". API keys only, plus official sign-in later.
- `ExcludedFeatures.swift`: voice, chat history sync, sub-agents, vision groups.
- `DiagnosticsShims.swift`: logging and request capture do nothing.
- `HTTPClients.swift`: replaces the Anthropic transports from
  `OAuthHTTPClient.swift`, which is not ported.
- `RequestBodyPatcher.swift`: empty. Request patching for key auth is done
  by the gate instead (below).

## Bridge (`Sources/OpenMinisProviders/Bridge`, written for Daypost)

- `OpenMinisBridge.swift`: `send` asks a group of connections in order with
  upstream's fallback rule (`LLMError.isFallbackable || isRetryable`), one call
  at a time, and reports every failed attempt with the status and body the
  provider answered. A 2xx answer the client cannot decode (SwiftAnthropic
  rejects block types it does not know) is returned raw rather than treated as
  a failure. `complete` is the older, simpler form.
- `OpenMinisGate.swift`: a URL protocol every ported session goes through
  (`OpenMinisTransport.prepare`), as upstream routes Anthropic traffic through
  its own. It refuses redirects, moves a Gemini `?key=` into
  `x-goog-api-key`, applies the call's `OpenMinisRequestPatch` (headers, body
  fields, timeout), keeps the raw answer, and drops the blocks before an
  Anthropic server-side `fallback` block. Tests put their stub protocols in
  `OpenMinisTransport.protocolClasses`; the gate hands every request to them.
- `OpenMinisSetup.swift`: providers and the default fallback group in
  upstream's `provider-config.json` format (`ProviderConfig`: instances, model
  entries, one group, `defaultPrimaryGroupId`). No keys: Daypost keeps them in
  its device-only Keychain, while upstream's `ProviderKeychainHelper` writes
  iCloud-synchronizable items, so it is not used for keys.

Daypost writes this config from its existing AI settings at launch and on
every provider change (`DiaryAIBridgeConfig.sync`), at
`Application Support/OpenMinis/provider-config.json`, with ids
`daypost.<provider>`. Fallbacks only go to providers the person has agreed to
send that kind of request to, so the "what is sent" notice still comes before
any provider sees a draft or a guide.

Some upstream client files still contain request paths for the excluded
sign-ins. Nothing can obtain a token for them.

## Known differences from upstream

These come from not porting `OAuthHTTPClient.swift`:

- thinking budget and effort, tool cache control and eager tool streaming are
  not patched into request bodies by upstream's patcher; Daypost's own request
  settings (effort, JSON schema, `store: false`, server-side fallback, API
  version) are applied per call by the gate;
- Anthropic-compatible relays that need the key as a bearer token as well as
  `x-api-key` will refuse it (key auth never needed it; manual tokens do);
- Anthropic error detail comes from the body the gate kept, not upstream's
  capture.

## Vendor sign-ins

Port upstream's OAuth/PKCE and device-code flows, token storage, refresh and
sheets structurally intact, each behind `DiaryAIVendorSignIn` (off by default,
client ID and redirect from `Config/AIVendors.xcconfig`). Do not port upstream's
client IDs, redirect URIs, user agents or identity prompts for other apps. The
flags, config and "coming soon" rows exist; **the flows are not ported yet**.
OpenRouter's documented PKCE sign-in is already in the app, written for Daypost.

## Remaining slices

2. Public bridge and wiring: **done** (see State and Bridge above).
3. Views: **done** as Daypost screens on its own settings (see Setup
   screens above). The add-provider flow, the data notice and the 3-step
   checklist stay Daypost's (`DiaryAISetupView`), which already follow
   upstream's AddProviderView steps. Left: using a vendor sign-in's token for
   requests, once a vendor issues Daypost a client.
4. Refine a draft (and a Trips import) by chatting. OpenMinis's chat screens are
   about 115,000 lines tied to its agent runtime; build a small Daypost chat on
   the ported streaming clients instead.

## Dependency

SwiftAnthropic 2.2.0 (MIT, per its README),
https://github.com/jamesrochabrun/SwiftAnthropic.

swift-cmark 0.9.0 (cmark-gfm, BSD-2-Clause), https://github.com/swiftlang/swift-cmark,
the parser upstream uses for chat Markdown.

SwiftMath 1.7.3 (MIT; its bundled math fonts are under the GUST Font License
and the SIL OFL 1.1), https://github.com/mgriebling/SwiftMath, the typesetter
upstream uses for chat math. Pinned to exactly the version upstream asks for at
least; upstream's CJK workaround depends on 1.7.3's behaviour.

## Chat Markdown

`Upstream/Markdown/MinisMarkdownParser.swift` is upstream's parser, unchanged.
Upstream draws its blocks with a UIKit TextKit stack (`Views/Chat/Markdown`,
iOS only); Daypost draws the same blocks in SwiftUI
(`Agent/AssistantMarkdownView.swift`) so the Mac app shares it. Links open only
for http, https and mailto; remote images are shown as links, not fetched.
Math is parsed but shown as source until SwiftMath is ported.

## Memory and Soul (ported, `Agent/Memory/`)

`AssistantMemory.swift` is upstream's `AIChatViewModel+MemoryTools.swift` on a
folder value (Application Support/Assistant-Memory): GLOBAL.md (the user's),
YYYY-MM-DD.md logs (the agent's, newest entry first), the two prompt fragments,
and memory_get's ranking (half keyword confidence, half recency; 60 entries or
30 KB). `MemoryTools.swift` keeps upstream's tool descriptions; memory_get is a
read of the new `memory` scope, memory_write a Daypost write that shows its
text and asks first unless the user turns that off. The fragments go in the
prompt only while the Memory switch is on, as upstream gates them on its
memory toggle. `AssistantSoul.swift` is upstream's `SoulStore` without the
UIKit icon image and the iCloud hooks; its identity sentence names Daypost,
and the edit hint points at Me › AI › Assistant › Soul. Not ported: the
per-chat /memory switch, the revoke banner (replaced by asking first), sync.

## Compaction (ported, `Agent/Compaction/`)

`AssistantCompaction.swift` carries upstream's `ContextPolicy` tiers and token
estimate, and from `AIChatViewModel+Compaction.swift` the compaction engine's
system prompt and request text, the transcript builder, the
`<context-summary>` envelope (put in front of the first kept user turn, as
upstream's v2 inline form), the last-three-user-turns rule, the
split-in-half retry on anything but cancellation / network / quota / auth /
timeouts, the per-model fallback, the output budget and pre-flight size
check, and the 120 s idle / 900 s overall deadlines. The marker is
`AssistantConversation.compaction` (summary, first kept message, model):
older messages stay on the device and in sync, only the request changes.
Left out: ratio calibration and the offload tier; the window comes from a
model-family table because Daypost does not bundle the models.dev catalog
(a missing catalog asserts in upstream's loader). The helper model
(Me › Assistant) is tried before the chat's own connections.

## Sub agents (ported, `Agent/SubAgents/`)

`SubAgentDefinition.swift` is upstream's roster (limits, built-in, clamp,
name matching, prompt section) with a pinned model id instead of a Model
Group; the store is `SubAgentRosterStore` (upstream's `SubAgentStore` name is
taken by a shim). `AgentCallback.swift` keeps the `<agent_callback>` envelope
without the scheduler and model-identity attributes. `SubAgentRunner.swift`
ports the `subagent_task` tool text and the run: a child `AssistantChat` with
the helper identity, at most 12 rounds (the last asks for the deliverable
without tools), three running per conversation with the rest queued, wait or
background, status / steer / cancel, the minutes budget, model_choice. A child
gets only read tools for scopes the parent conversation was already granted,
and declines any ask, so it never needs the user; nothing it does writes or
sends. Not ported: progress reports, resume after the app is killed, the
per-tier thinking override.

## Skills (ported, `Agent/Skills/`)

`AssistantSkills.swift` copies `SkillStore`'s `parse(skillMD:)` unchanged
(CRLF, BOM, headless files, YAML block scalars), `slugify`, `nameFromURL`,
`githubToRawURL`, the GitHub preflight, per-chat overrides, use counts, the
bundled skill-creator (adapted: skills are saved with `skill_write`, no
bundled resources) and the prompt fragment's selection (20 at most, bundled
first, then up to 10 from the last week, then by use; descriptions cut at 200
characters). Adapted: a JSON index instead of SQLite, no iSH rootfs mirror or
iCloud marking, and since Daypost has no shell the agent reads a skill with
`skill_read` instead of a path, and writes one with `skill_write`, which the
user confirms. Not ported: zip / folder import and sibling files.

## Browser (ported, `Agent/BrowserUse/`)

`BrowserUseActions.swift` and `BrowserUseJavaScript.swift` are upstream's
files unchanged (`UserAgentProfile` made public). `BrowserUseFormatting.swift`
holds `BrowserUseManager`'s result formatters, execute_js wrapper,
stringifier and depth caps unchanged. `AssistantBrowser.swift` re-implements
`BrowserUseManager` / `BrowserTabPool` on iOS and macOS: navigate with the
30 s bound and its timeout report, screenshots (viewport and full page),
bounded page scripts (10 s reads, 45 s execute_js), wait_for_dom_stable, the
post-action DOM summary and URL-change notice, per-tab profiles and
viewports, 4 tabs, JS dialogs answered with a default and reported,
window.open in the same tab. Not ported: minis:// scheme, downloads, print,
history, cookie backup and audit log, the background keep-alive; get_cookies
never returns values. `BrowserUseTool.swift` is the tool definition; Daypost
asks before click, type, execute_js and set_cookies.

## File tools (ported, `Agent/Files/`)

`FileEditMatching.swift` is `FileToolIO`'s file_edit matching unchanged
(exact match, then quotes and spaces normalized, the closest-lines preview).
`FileTools.swift` ports file_read (offset, lines, tail, binary detection, the
80 000-character cap and the truncation header with next_offset),
file_write (append, create_dirs) and file_edit with upstream's descriptions
and result text, on `AssistantWorkspace`, a folder of the Assistant's own on
the device instead of the iSH file system; paths resolve inside it and a
symlink cannot lead out. Added because there is no shell: file_list and
file_delete (asks first). Not ported: iCloud file coordination, offload
placeholders, mounted folders, meta.db bookkeeping.

## Titles and the prompt queue

`Agent/Titles/AssistantTitles.swift` ports `+TitleGeneration`: the helper
model names the chat after the first answer from upstream's summary (first
and latest exchange, 200 characters each), prompt, system prompt and JSON
answer with a category; the title follows the user's language instead of the
interface language, and folders are not offered. `AssistantChat.queue` ports
`+PromptQueue`: a message sent while a turn runs waits, joins after the
current tool round or starts the next turn (also after Stop), several queued
messages sent as one.

## Chat list, folders, search, export

`Agent/Chats/AssistantChatSearch.swift` ports `ChatStore+Search`:
`SearchKeywords` (terms, first hit, hit ranges) and `searchHitLine` are
upstream's code unchanged; matching runs over the JSON chats instead of
SQLite FTS, newest matching message first, tool inputs and outputs marked
with 🔧. `AssistantChatFolders.swift` ports `ChatStore+Folders` (unique names
ignoring case, rename, pin, dissolve keeps the chats) as a JSON file, and a
Markdown-only `ChatExportRenderer`. A chat's `folderID` and `pinnedAt` live
on the conversation and sync with it; organizing bumps `updatedAt`.
`AssistantChatDuplicate.swift` ports `SessionForkManager.duplicateSession`
with `SessionDuplicateTitle` unchanged.

## Scheduled tasks

`Agent/Scheduled/AssistantScheduler.swift` ports `ScheduledJobRunner`:
`nextCronDate`, `parseDuration`, the wall-clock `sleepUntil`, the fire claim,
`roundPrefix` and the scheduled `<agent_callback>` envelope are upstream's.
`ScheduledTaskTool.swift` is the `minis-scheduled` CLI's create parsing and
messages as one native tool. Jobs are kept in a JSON file and re-armed at
launch (upstream keeps them in its job registry); the insurance notification
is the app's `AssistantScheduledReminder`.

## MCP config sync

`Agent/MCP/MCPConfigSync.swift` stands in for upstream's `MCPServerItem`
records: the server list without secret values travels as one extra record
of the chat zone's existing type (`ljas1_mcp-servers`), merged per server by
`updatedAt` with tombstones. Secret values (headers, OAuth tokens, client
secrets) moved from a device-only Keychain to synchronizable iCloud Keychain
items in `MCPOAuthStore`.

## Slash commands

`Agent/Chats/AssistantSlashCommands.swift` follows
`AIChatViewModel+SlashCommands`: the same four built-ins, the ordering
(built-ins, then skills, then MCP servers by last use, 100 rows), the
30-character one-line trigger and the 200-entry use record. /memory sets
`AssistantConversation.memoryWritesOff`, which hides memory tools that write
from that chat; /thinking switches between off and high.

## File mentions

`Agent/Chats/AssistantFileMentions.swift` follows `FileMentionIndex` and
`AIChatViewModel+MentionMenu`: upstream's name tiers and recency nudge, the
depth-3 scan cached 10 minutes, the "@" that must start the text or follow
whitespace, and the "@<path> " insertion. One scope (the workspace).

## Voice

`Upstream/Voice/VoiceTextSanitizer.swift` is upstream's file, public, with the
caller giving the words for a link (upstream's are Chinese only).
`Agent/Voice/AssistantVoice.swift` keeps `AIChatViewModel+Speech`'s sentence
enders, speed steps and voice-language choice; the app's
`AssistantVoiceViews.swift` follows `SpeechRecognitionManager` (always
on-device) and `SpeechPlayerControl`.

`Upstream/Voice/VoiceInputModels.swift`, `VoiceProvider.swift` and
`VoiceProvider+Vendors.swift` are upstream's files, unchanged.
`Agent/Voice/AssistantVoiceVendors.swift` keeps `VoiceProviderTemplate`'s
vendors, base URLs, voices and notes and `VoiceProviderFactory.make`'s
routing, keyed by vendor instead of a chat provider's base URL; keys live in
a synchronizable Keychain item per vendor.

`Upstream/Speech/` holds upstream's `PhoneticNormalizer`, `VoiceCorrectionDiff`,
`CorrectionAdmission`, `CorrectionContextBuilder`, `ConversationContextTruncator`,
`VocabularyFilter` and `SentenceSplitter` unchanged; `TextSegmenter` without
CppJieba (Chinese goes through NLTokenizer, no part-of-speech tags);
`CorrectionStrategy` without `correct` and `CorrectionModelResolver` (they
call upstream's provider stack), plus `CorrectionCandidate` and
`VoiceCorrectionConfig` from `CorrectionSignalSource`. The
`zh_background_wordfreq.txt` list is not bundled. `Agent/Voice/AssistantVoiceCorrection.swift`
follows `VoiceCorrectionEngine.correct` on the helper connections.

## Storage

`Agent/Files/AssistantStorage.swift` follows `StorageManagementView`'s model
over Daypost's folders: sizes by kind, each chat with its offload folder,
orphaned offload folders, and upstream's model-list caches in Caches.

## Deep links and quick actions

`Agent/Chats/AssistantDeepLink.swift` follows `DeepLinkRouter`'s route table
under `daypost://assistant`, with upstream's aliases for the settings pages
Daypost has and its rule that an unknown page opens the settings home. The
app's `AssistantDeepLinks.swift` follows `QuickActionRouter` (New Chat and
Chat with Voice, registered while the Assistant is on) and upstream's
AppDelegate/scene delegate hand-off.

## Localisation

`Sources/LocalJournalApp/Localizable.xcstrings` copies upstream's
`Localizable.xcstrings` entries (all 17 languages) for every Assistant string
whose English key is the same as upstream's. Two keys that differ only in
capitals are marked `needs_review`. The shim `AppLocalized` now looks strings
up in the app's catalog rather than returning the key. Upstream's
`AppShortcuts.strings` and `InfoPlist.strings` are not used: Daypost's phrases
and permission texts are its own.

## Backup and restore

`Upstream/Backup` holds upstream's `BackupZipWriter`, `BackupZipExtractor` and
`BackupCrypto` unchanged, and `BackupPackageReader` with one change: entries are
matched by exact name, so a user file called `manifest.json` in a folder is
never read as the package manifest. `BackupFormat.swift` keeps upstream's
`BackupManifest` and `BackupError`; the format is `daypostbak/1` with the
`.daypostbak` extension, because the members are Daypost's folders rather than
upstream's JSONL records. Upstream's category enum, file index, record types,
blob store, rclone remotes and iCloud backup manager are not ported.
`Agent/Backup/AssistantBackup.swift` is Daypost's exporter and importer. It
applies upstream's Merge mode per file, and joins the stores' list files by id,
with the local item winning. The stores gained `reload()` so a restore is
seen without a relaunch.

## Share extension

`Upstream/Share/PendingShare.swift` is upstream's file; `SharedContainerStore.swift`
uses Daypost's app group. Both are also compiled straight into the
`DaypostShare-iOS` extension and the iOS apps (the extension doesn't link the
package). `Sources/DaypostShare` holds upstream's `ShareViewController`
(opens `daypost://assistant/share`, Daypost's error domain) and
`ShareViewModel`, unchanged; the app's `AssistantShareInbox.swift` follows
`ShareCoordinator.checkForPendingShare`.

## Shortcuts

`Agent/Chats/AssistantShortcuts.swift` keeps `ListSessionsIntent`'s line
format and `SendPromptIntent`'s waited-for reply (the Assistant's messages
after the prompt); the app's `AssistantAppIntents.swift` follows
`AskMinisIntent`, `SendPromptIntent`, `ListSessionsIntent`,
`OpenSessionIntent` and `SessionEntity`, added to Daypost's own
`AppShortcutsProvider`.

## Face ID lock

`Agent/Chats/AssistantLockRules.swift` keeps `SessionLockStore`'s choices and
decisions (lock on exit with the 15 s grace, timed, never; chat unlock
window); the app's `AppLock.swift` follows `AppLockOverlay` and
`FaceIDProtectionSettingsView` with `.deviceOwnerAuthentication`.

## Always On

`Agent/Chats/AssistantAlwaysOn.swift` holds `AlwaysOnController`'s rules
(global switch, per-chat override, screen-saver-now with its 30 s fallback,
idle choices, the 500-override cap, `isArmed`) and `AlwaysOnDrift` verbatim;
the app's `AssistantAlwaysOnViews.swift` draws upstream's overlay in a full
screen cover rather than its own window.

## Context offload

`Agent/Compaction/AssistantOffload.swift` ports `AIChatViewModel+Offloading`:
the tiers, the candidate rules and order, the 500-character floor, the stub
and `<system-reminder>` notice texts and the stub detector, verbatim in
substance. The stored conversation keeps the original part and records the
move in `offloads`; `agentMessages` sends the stub.

## Provider quota

`Upstream/Providers/Quota` holds `QuotaModels`, `QuotaRules`,
`QuotaPersistence` and `QuotaAdapters` verbatim, with one change marked
`[Daypost]`: `QuotaAdapterRegistry` returns the unsupported adapter for
`.claudeSubscription` and `.codexSubscription`, so no subscription usage
endpoint is ever queried (their parsers stay; Kimi Code's reuses them).
Upstream's `QuotaStore` (and the CLI request fingerprint it adds for those
queries) is not ported; `Agent/Quota/AssistantQuota.swift` drives the
adapters for Daypost's single connection, never marked OAuth.

## Thinking levels and rules

`Agent/Thinking/AssistantThinking.swift` puts the ported resolver to use: a
chat's level (or the default) rides `OpenMinisConnection.thinkingLevel` into
`streamAgentMessage(thinkingLevel:)`, and the user's rules become upstream
`.custom` `ThinkingRule`s in `ThinkingRuleCache` under one instance id that
Daypost's OpenAI-compatible requests carry.

## Live Activity

`DaypostShared/AssistantActivityAttributes.swift` follows
`AgentActivityAttributes` (sessions, rotation index, all-completed state);
`DaypostWidgets/AssistantLiveActivityWidget.swift` follows
`AgentLiveActivityWidget` in Daypost's colours; the app's
`AssistantLiveActivity.swift` follows `AgentLiveActivityManager`'s rotation and
5-minute "all done" dismissal. [Daypost] Titles of locked chats (or all, under
App Lock) are hidden, and no message text is shown. `BackgroundKeepAliveManager`'s
silent audio and location are not ported; only `beginBackgroundTask` is used.

## Device tools (group 2)

`Agent/Tools/Device/DeviceTools.swift` ports the `apple-weather`,
`apple-homekit`, `apple-nfc` and `apple-alarm` commands as Assistant tools:
same subcommands, arguments and JSON field names. `DeviceKits.swift` follows
`WeatherOffloadBridge`, `HomeKitOffload.m` (category and characteristic maps,
the iOS 26 lock UUIDs, exact-then-substring match, read-before-get),
`NFCOffload.m` and `AlarmOffloadBridge` (presentation, schedules, list
fields). [Daypost] async/await instead of semaphores; NFC reads and writes
NDEF only (APDU, FeliCa, tag-info and EMV not ported); alarm labels in
UserDefaults instead of `AlarmLabelStore`'s SQLite table; Apple Weather
attribution added to every weather result.

## Device tools (group 1)

`Agent/Tools/Device/PersonalTools.swift` ports `apple-location`,
`apple-maps`, `apple-clipboard`, `apple-media`, `apple-notification`;
`LanguageTools.swift` ports `apple-nlp` and `apple-speak`, with
`AVSpeechSynthesizer` and NaturalLanguage used directly;
`PersonalKits.swift` holds the iPhone frameworks. Field names, defaults and
limits follow upstream (15 s location wait, rate mapping, sentiment
labels). [Daypost] Notifications are limited to identifiers starting
`assistant.note.`; system volume is read only; the clipboard image goes to
the model as a 1024 px JPEG instead of a file path; `analyze` covers
language, sentiment and entities; `embed` stops at 50 words; notification
action buttons are not ported.

## Health

`Agent/Tools/Device/HealthTools.swift` ports `apple-healthkit`'s read
commands as `health_read` (metric names, daily buckets, newest samples,
`batch` with its aliases and per-type limit of 20, date options, `range`,
`_warning`); `HealthKitReader.swift` follows the handlers (sleep stage
names, workout fields). [Daypost] Read only: `log`, `log-blood-pressure` and
`delete` are not ported; each call requests read access for only its types;
ECG, audiogram, vision prescriptions, assessments, state of mind and
characteristics are not offered; cumulative days use `value` rather than a
per-metric key.

## Mounted folders

`Agent/Files/AssistantMounts.swift` ports `MountedFoldersManager`'s entry
(name, source name, bookmark, `isWritable`, `userAllowWrite`), name rules,
ten-folder limit, coordinated write probe, stale-bookmark refresh and iCloud
source names. [Daypost] No iSH kernel, symlinks or File Provider extension:
`AssistantWorkspace` maps `/mounts/<name>` (and `/var/minis/mounts/<name>`)
onto the bookmarked folder with the same containment checks as the
workspace; reads there use file coordination; `file_read` / `file_list` of a
mounted path ask for the `folders` scope once per conversation; writes,
edits and deletes there always ask; read-only folders return upstream's
permission error. No rclone remotes.

## Concurrent tool calls

`AssistantChat.runTools` follows `AIChatViewModel+ConcurrentTools` and the
agent loop's dispatch: a task group with upstream's in-flight cap of 10,
reader-after-writer waits from `BatchToolOrder` (ported at the end of
`AssistantChat.swift`), results stitched back in call order. [Daypost]
Consent is asked first, in order, for every call of the batch, since only
one question can be on screen; the writers are file_write, file_edit and
file_delete and the readers file_read and file_list (no shell or
read_image).

## File attachments

`Agent/Files/AssistantAttachments.swift` ports `addFileAttachment` /
`processAttachments`: picked files are copied into the uploads folder with
`uniqueFileName`, and the message carries the `<user-attached-files>`
block (path, size, modified). [Daypost] The folder is
`/attachments/uploads` in the workspace, there is no minis:// URL, pictures
picked in Files join the inline photos, and since there is no shell
`file_read` extracts PDF text with PDFKit and `audio_transcribe`
(`AssistantDocumentText.swift`) uses on-device SFSpeechRecognizer. An edit
keeps the message's files.

## Context usage, usage stats and request image budget

`AssistantUsage` / `AssistantContextUsage` / `TokenCount` follow
`TokenUsage`, `ContextUsage` (70% / 80% tiers) and `TokenCountFormatter`;
`AssistantChat.contextUsage` follows `publishContextUsage` (newest report,
measured again when it predates the latest compaction).
`AssistantUsageStats` ports `UsageStatsViewModel`'s per-model sums and
averages from the saved chats. `sentImageKeys` ports `planRequestBudget`:
newest first, 20 images (`kImageContextKeepCount`), 25 MB of base64
(`kRequestImageMaxBytes`), each clamped to 5 MB (`kPerImageMaxBytes`).
[Daypost] No image re-encoding gate, no spillover files (the note says the
image is no longer sent), no composer carousel or quota page in the line.

## Ask cards (`user_ask`)

- `Upstream/Agent/UserAskCore.swift` is upstream's `UserAskCore.swift` unchanged except `public` on the types the app uses: the parser, `PendingAsk`, answers, the result JSON and the timeout suggestion.
- `Agent/Tools/UserAskTool.swift` declares the tool with upstream's schema and description. `AssistantChat` handles the call itself (`runAsk`): it shows `pendingAsk`, waits for `submitAsk` / `dismissAsk`, a stop, or the timeout, and returns upstream's result JSON.
- Not offered when the chat is unattended (Shortcuts, scheduled runs) or to sub agents, as upstream.
- App: `AssistantAskCard` is a SwiftUI port of `UserAskCardView` (wizard, Recommended first option, Other, note, You decide, confirm Cancel / Allow tinted by risk, countdown). Settings › Ask on Cards (on by default) and Wait for an answer (1–60 min or until answered, default 5).
- Not ported: notification actions and dictation in the card.
- Nothing leaves the device beyond the answer, which goes to the user's AI provider as the tool result.

## Logs and crash diagnostics

- `Upstream/Diagnostics/CrashDiagnosticsExport.swift` is upstream's file unchanged except `public` and a public `Source` init. `Upstream/Shared/LogRedaction.swift` gains `public` on its three sanitising functions.
- `Agent/Diagnostics/AssistantLog.swift` follows `LoggingManager`: daily files, crash reports beside them, upstream's entry format, 15-day pruning, a per-file cap, list / read tail / delete. It writes only lines the Assistant sends it (request model and counts, usage, stop reason, failures, tool name, result and duration), never message or tool text, each through `LogRedaction.scrubTokens`; it does not capture stderr.
- App: `AssistantCrashReports` subscribes to MetricKit and saves payloads with crashes or hangs as `crash-*.log`; no signal handlers, breadcrumbs or launch markers. `AssistantLogsView` ports the Logs and Crash Diagnostics screens for iOS and macOS; sharing a file or the zip always goes through `LogRedaction` first.
- Logging is off by default, as upstream. Files live in Application Support/Assistant-Logs, outside the Assistant backup. Nothing is sent anywhere unless the user shares it.
- Config Changes tab not ported: it audits `minis-config`, a shell command Daypost does not have yet.

## Provider setup sharing

- `Sources/LocalJournalCore/DiaryAIProviderShare.swift` is laid out after `ProviderConfigStore.exportInstanceJSON` / `importInstanceJSON` and upstream's provider-file test, with the same top-level keys so files move both ways. It is written for Daypost's one-connection-per-provider settings, not copied.
- Differs from upstream on purpose: it never writes `apiKey`, `manualOAuthToken`, `oauthToken`, `oauthEmail` or `oauthGcpProject`, and ignores them on import (the user is told the key was left out). Upstream types for vendor-account sign-ins (Antigravity, GitHub Copilot) are refused.
- App: Share Provider Setup on a provider's screen; Import Provider Setup in AI Providers opens the usual setup flow prefilled, so the key, the check and the consent steps are unchanged.

## Media player

- `Agent/Tools/MediaPlayerTool.swift` follows `PlayerOffload.m` / `PlayerOffloadBridge.swift` (`apple-player`): the same six actions, extension lists, usage messages and result keys, as a tool. Reading a file in a mounted folder asks once per chat, like `file_read`.
- App: `AssistantMediaPlayback` keeps sessions by id with one AVPlayer each (upstream uses its global audio player for audio), reads duration, codec and size from the asset, and shows AVKit's player in a sheet; closing it ends the session. Files plays media in place.
- Not ported: the silent-audio keep-alive handover, Live Activity, save to Photos. Nothing leaves the device.

## Web apps

- `Agent/Files/AssistantWebApps.swift` follows `WebAppShortcut` (one row per HTML file) and `WebAppHtmlMetadata`'s title reading. Rows keep a workspace path (mounted folders included) in Application Support/Assistant-WebApps.json, so upstream's scope classifier and path resolver are not needed.
- App: `AssistantWebAppViews.swift` ports the web view's rules from `WebAppWebViewController` (loadFileURL with read access to the page's folder, navigations limited to file: inside it and about:, a website data store per web app, no message handlers) and a simplified add sheet. `OpenWebAppIntent` with a web-app entity is the Home Screen route.
- Differs from upstream on purpose: upstream opens https://openminis.app/launch.html with the chat id and file path in the query so Safari can pin a tile. Daypost sends nothing anywhere: the person adds the Open Web App shortcut to the Home Screen from Shortcuts (upstream used an intent this way before its launcher page). No icon picker or launcher categories.

## ChatGPT plan in the Assistant (macOS Local build)

- Not from upstream: upstream signs in to ChatGPT as Codex's own client, which Daypost does not port. Daypost's `DiaryChatGPTPlan` (OpenAI's official ChatGPT plan authorization for eligible local installations) is reused.
- `AssistantChat.refreshConnections` is asked before every request for the connections to use; `AssistantHub.refreshedConnections` puts the ChatGPT plan first (OpenAI Responses at api.openai.com with the plan's bearer, refreshed through `DiaryChatGPTAccounts.ready`), then the API-key providers.
- Only with `os(macOS) && LOCALJOURNAL_LOCAL_BUILD`, only when the plan is chosen for drafts and its consent was given, as for drafts.

## Math typesetting

- `Agent/Markdown/AssistantMathRenderer.swift` follows `SwiftMathRenderer.swift`: SwiftMath's `MTMathUILabel` typesets the formula, upstream's preprocessing (`\dfrac`, `align`, `gather`, …) and its CJK guard (issue #117-2) run first, and the baseline is read as upstream does (issue #117-4). Upstream's Unicode fallback (`latexToUnicode`, `markScripts`, the script maps) is kept for formulas SwiftMath cannot draw, as text instead of a bitmap.
- Differs from upstream: one path for iOS and macOS that draws the display list into a template `CGImage`, so SwiftUI colours it like the text around it (upstream resolves a colour per appearance; its dark-mode bug cannot happen here). `AssistantMarkdownView` puts inline formulas in the line on the text baseline and centres display formulas, scrolling sideways when wider than the line (upstream wraps at top-level relations or scales down). Long-press or right-click a display formula to copy its LaTeX.
- Not ported: the KaTeX WebView renderer (`KaTeXRenderer.swift`, `Resources/KaTeX`) upstream keeps for formulas SwiftMath rejects, and the off-main render scheduler. Nothing leaves the device.

## Distributing builds

This code is GPLv3: whoever receives a build that contains it must be offered the
complete corresponding source. The OpenMinis authors have granted no additional
permission for distribution through app stores.
