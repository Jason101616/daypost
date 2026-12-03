# OpenMinis, ported

- Upstream: https://github.com/OpenMinis/OpenMinis
- Commit: `1a71df0`
- Licence: GNU GPL version 3 (`LICENSE` here and at the repository root).
  Upstream files carry no header of their own, so each ported file starts with
  one naming the project, licence and upstream path. Keep it.

## State

**Slice 1: the provider layer.** It builds and its tests pass on iOS and macOS.
**The app does not depend on this package yet**, so no ported code is in a
Daypost binary. AI drafts and Trips still run on `Sources/LocalJournalCore`.

## What is here

`Sources/OpenMinisProviders/Upstream/` holds 39 upstream files under their
upstream paths: provider types, instances and the config store and database;
model entries, groups and the group router; thinking rules; the models.dev
catalog; the Anthropic, OpenAI (Chat and Responses) and Gemini clients; the
OpenRouter, xAI and Kimi model lists; `LLMError`; `LLMSessionRegistry` and
`LogRedaction`.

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

## Stand-ins (`Sources/OpenMinisProviders/Shims/`, written for Daypost)

- `ExcludedSignIns.swift`: sign-ins that present themselves as another
  company's app (Claude Code, Codex, Gemini CLI, Antigravity, Copilot, and the
  Grok and Kimi command-line tools) are **not ported**. Each reports "not signed
  in". API keys only, plus official sign-in later.
- `ExcludedFeatures.swift`: voice, chat history sync, sub-agents, vision groups.
- `DiagnosticsShims.swift`: logging and request capture do nothing.
- `HTTPClients.swift`: replaces the Anthropic transports from
  `OAuthHTTPClient.swift`, which is not ported.
- `RequestBodyPatcher.swift`: empty.

Some upstream client files still contain request paths for the excluded
sign-ins. Nothing can obtain a token for them.

## Known differences from upstream

These come from not porting `OAuthHTTPClient.swift`:

- thinking budget and effort, tool cache control and eager tool streaming are
  not patched into request bodies;
- Anthropic-compatible relays that need the key as a bearer token as well as
  `x-api-key` will refuse it;
- Anthropic error detail comes from the SDK's description.

Fix these in slice 2 by porting the key-auth parts of the patcher.

## Vendor sign-ins

Port upstream's OAuth/PKCE and device-code flows, token storage, refresh and
sheets structurally intact, each behind `DiaryAIVendorSignIn` (off by default,
client ID and redirect from `Config/AIVendors.xcconfig`). Do not port upstream's
client IDs, redirect URIs, user agents or identity prompts for other apps. The
flags, config and "coming soon" rows exist; **the flows are not ported yet**.
OpenRouter's documented PKCE sign-in is already in the app, written for Daypost.

## Remaining slices

2. Public bridge: **done** (`Sources/OpenMinisProviders/Bridge`: one prompt to
   a group of connections with upstream's fallback rule, tested against a
   stubbed network). Still to do: make the app depend on the package, point
   `DiaryDraftService` and the Trips extraction (structured output) at the
   bridge keeping their public API, refuse redirects, port the key-auth request
   patches, add the About line. `verify-architecture-boundaries` pins the app
   target's dependencies and needs updating with it.
3. Views: AddProviderView, ProviderInstanceDetailView, ProviderInstancesView,
   OnboardingModelSelectionView, UnifiedModelPicker, ModelGroupsView,
   ModelQuickTestSheet, ModelSearchScorer, the 3-step checklist, and
   OpenRouter's own sign-in. Then delete the Daypost setup code they replace.
4. Refine a draft (and a Trips import) by chatting. OpenMinis's chat screens are
   about 115,000 lines tied to its agent runtime; build a small Daypost chat on
   the ported streaming clients instead.

## Dependency

SwiftAnthropic 2.2.0 (MIT, per its README),
https://github.com/jamesrochabrun/SwiftAnthropic.

## Distributing builds

This code is GPLv3: whoever receives a build that contains it must be offered the
complete corresponding source. The OpenMinis authors have granted no additional
permission for distribution through app stores.
