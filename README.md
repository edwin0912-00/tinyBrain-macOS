# tinyBrain

Find a phrase from a meeting, turn it into a note and preview a reply before inserting it. The library indexes its records locally with SQLite FTS5.

<p align="center"><img src="demo/native-panel.png" width="390" alt="The native tinyBrain menu with note search, shortcuts and recent entries"></p>

The SwiftUI menu was rendered with sample records and background services disabled. [View the empty library](demo/menubar-panel.png).

## Find a promise from a call

You remember the project name, but you’ve forgotten the delivery date. In tinyBrain, choose **Синхронізувати tinyVoice** and search Meetings for **Caravela**. Open the match and read the next turn.

> **00:12 · You** &nbsp; When can we share the Caravela prototype?
>
> **00:17 · Speaker 1** &nbsp; Friday. I’ll send the build before lunch.

[View the sample meeting transcript](https://github.com/edwin0912-00/tinyVoice-macOS/blob/main/demo/meeting.png) · [Run the cross-app test](https://github.com/edwin0912-00/tinyVoice-macOS/blob/main/docs/Measurements.md#check-the-meeting-handoff)

The example uses a synthetic call. [TinyVoiceBridge](Sources/TinyBrainCore/TinyVoiceBridge.swift) reads the files that tinyVoice already saves on your Mac. It prefers the current tinyVoice directory and supports the older layout. Synchronization imports dictations, meeting transcripts and glossary entries. The importer skips partial turns, prefers edited text and keeps speaker labels and timestamps. You can also import Markdown notes from a folder, including notes from an Obsidian vault.

[BrainStore](Sources/TinyBrainCore/BrainStore.swift) indexes the text with SQLite FTS5, expands dictionary aliases and ranks matches with BM25. Searching for `Friday` finds the same meeting. Searching for `Monday` returns no match in the fixture.

## Agent access and semantic search

**Proposed design.** Imagine asking an MCP-compatible agent “What did we agree to ship before the weekend?” An optional local MCP server would let the agent search only the notes and meeting excerpts you chose to share, much as you might give it access to a selected folder in Obsidian.

Local text embeddings would help match “before the weekend” to “Friday” without requiring identical wording. Full-text search would still handle project names. A result would include the original quote, meeting and timestamp so you could check the answer. You would be able to revoke access to a source. An external agent could still send retrieved text to its provider.

The [current feature list](Sources/TinyBrain/FeatureCatalogView.swift) marks both MCP and vector search as pending. Syncing tinyVoice does not give agents access to your library.

## When to use it

- **Search local notes, meetings, and dictations**: index transcripts and plain-text notes in SQLite FTS5 (`BrainStore.swift`) and verify literal evidence quotes before displaying answers (`EvidenceQuotes.swift`).
- **Inline writing preview before insertion**: preview a single word or phrase continuation under the cursor (`AutocompleteController.swift`, `CompletionBlocks.swift`) and filter duplicate trailing text before pasting.
- **Explicit external-review gate**: require source selection and reject detected secret patterns before any payload can leave local storage (`MenuPanelTests.swift`, `PrivacyPolicy.swift`).

## What ships

The macOS app includes the search library, completion controls, a command palette and a menu bar panel. The screenshot above is from the earlier menu layout with sample data. The signed bundle script requires a local Apple Development identity.

Swift reported 303 core tests and 245 app tests, with 17 skipped and no failures. The tests use isolated fixtures. They do not prove that macOS has granted access to a particular desktop.

## Source and licenses

- Included: `Package.swift`, `Sources/TinyBrainCore/`, `Sources/TinyBrain/`, `Tests/`, `Resources/`, [`COMPONENTS.md`](COMPONENTS.md), and donor notices in [`Licenses/`](Licenses/).
- License note: includes an AGPL-3.0 component derived from Cotabby (`CompletionBlocks.duplicatesTrailingText`) alongside MIT donor components; see [`COMPONENTS.md`](COMPONENTS.md) and the [upstream notices](Licenses).

## Build and test locally

```sh
swift build
swift test
```

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect. See the [component record](COMPONENTS.md) for the Cotabby-derived AGPL-3.0 code and MIT contributions.
