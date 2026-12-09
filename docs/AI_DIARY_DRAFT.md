# AI diary draft

"Draft with AI" (Today, a Footprint day, an entry's More menu) writes a first
draft of one logical day (04:00 to 04:00) with the user's own AI account. It is
off until the user sets it up. No Daypost server is involved.

## Setup flow

1. **Data notice**, once, before the first provider. Removing the last key asks
   again.
2. **Provider**: Anthropic, OpenAI, Google Gemini, OpenRouter, xAI, Kimi
   (Moonshot platform), or another OpenAI-compatible server. OpenRouter also
   offers its own sign-in (OAuth PKCE, copy-and-paste code). Account sign-ins
   are described below. Anthropic and OpenAI accept an optional custom API base
   (relays), with "Add /v1 automatically". OpenAI-style addresses can use
   Chat Completions or Responses.
3. **Key**: checked with the provider on Continue and saved only if accepted.
   Quota and connection failures may "Continue anyway"; a refused key never can.
4. **Model**: searchable list with a default, Refresh, Quick Test per model, or
   a typed ID.
5. **Connected**.

The same three steps (add a provider, select a model, draft the first day) show
as a checklist on Today and on the last welcome page. Me › AI Diary Draft is one
summary row; it opens provider, model, key, tone, Check connection, Quick Test
and Remove key and consent.

## Account sign-ins

On the `LocalJournal-macOS-Local` build, open **Me › AI Diary Draft › ChatGPT
Plan**, choose **Continue with ChatGPT**, and authorize Daypost in your browser.
Choose a model, then select **Use for Diary Drafts**. Daypost uses OpenAI's
[ChatGPT plan authorization](https://developers.openai.com/siwc/token-sharing-open-source)
for eligible local installations. The authorization returns to a temporary
loopback listener. Accounts are stored in the local Keychain. The app lists
models with the selected account and requires consent before sending a diary
draft to OpenAI. This connection is available for diary drafts in the local
macOS build.

Anthropic supports [Linked billing](https://platform.claude.com/docs/en/manage-claude/oauth-apps/overview)
for eligible Claude Console organizations. It requires a registered OAuth app
and an authenticated back end. Claude subscriptions cannot be linked, so the
Claude provider in Daypost uses the user's Anthropic API key.

Other vendor sign-in rows use browser PKCE or device authorization when the
build's `Config/AIVendors.xcconfig` provides a client issued to Daypost. They
default to "Sign-in coming soon" and show the API key flow where available.

## Model lists

The provider's own list first. If it fails or is empty: the public catalog at
`https://models.dev/api.json`, then the built-in list for a provider's own
address. A third-party server that cannot be reached keeps its previous list.
The catalog request carries no key, identifier or journal data.

## What is sent

On a draft request, after a preview of the exact text before the first draft
with each provider:

- the date, device language and chosen tone;
- footprint stays: place name, arrival, departure;
- trips: times, travel mode (only when confident), distance;
- photos and videos: times and place names, grouped;
- the title and text in the editor (cut at 12,000 characters).

Never sent: image or video data, coordinates, file names, identifiers, other
days, Apple Health routes. With "Show map and location labels" off, the
footprint and all place names are left out. `DiaryDraftContext` has no field for
the excluded data.

Checking a key lists models and sends nothing from the journal. Quick Test sends
one fixed sentence and may cost a few tokens.

Trips' guide import uses the same connection and has its own preview and consent
(see the Trips code); it sends the guide text, city and language.

## Storage

- Keys: Keychain only, `WhenUnlockedThisDeviceOnly`, not synchronised. A key
  typed for a custom address is stored under that address and is never sent to
  another one.
- Provider, model, address, tone, consent, last model list: UserDefaults.
- Drafts: in memory. The editor autosaves, so the draft is previewed first and
  reaches the entry only through "Add to Entry", appended below existing text.
- Requests use an ephemeral URLSession, refuse redirects and are not logged.
  Provider error text is shown with the key removed.

## Code

- Core: `DiaryDraftModels` (providers, context, errors), `DiaryDraftPrompt`
  (pure), `DiaryDraftService` (Anthropic Messages, OpenAI Responses with
  `store: false`, Gemini, Chat Completions; key check, Quick Test, retry),
  `DiaryAIModels` (list fallback, search), `DiaryAISetup` (flow and checklist),
  `DiaryAIKeyStore`.
- App: `DiaryDraftSettings`, `DiaryAISetupView`, `DiaryAIChecklistView`,
  `DiaryDraftView`.
- A provider that answers 5xx is retried after 2, 4 and 8 seconds.
- Anthropic requests for Sonnet 5.5 and Opus 5.5 to Anthropic's own address opt
  into its server-side refusal fallback (`fallbacks: "default"`).
- macOS builds need `com.apple.security.network.client`.
- No SDKs. Requests go through the ported package in `ThirdParty/OpenMinis/`
  (GPL-3.0; see `UPSTREAM.md` there).

## Test builds

Debug and UI-test builds launched with `LOCALJOURNAL_AI_STUB=1` answer from a
script, with keys in memory (see `DiaryAISetupChecker`).

## What a privacy policy needs to say

- The feature is optional and off until the user configures a provider or enables an eligible ChatGPT plan connection.
- The list under "What is sent", including that place names can be street
  addresses and that entry text may be sensitive or mention other people.
- Data goes directly from the device to the chosen provider (Anthropic, OpenAI,
  Google, OpenRouter, xAI, Moonshot, or a server the user enters), under the user's own
  account; Daypost receives and stores none of it.
- The provider's terms and privacy policy govern retention and use; link them.
  OpenRouter passes requests on to model vendors. `store: false` does not by
  itself mean zero retention.
- The app may download the public model catalog from models.dev, which sees the
  device's IP address.
- Keys stay in the device Keychain; removing the key stops all sending.
- How to turn it off, and that location labels off keeps places out.
- Drafts are AI-generated and may be wrong.
