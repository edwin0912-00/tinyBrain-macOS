# tinyBrain

Find a phrase from a meeting, turn it into a note and preview a reply before inserting it. The library indexes its records locally with SQLite FTS5.

<p align="center"><img src="demo/native-panel.png" width="390" alt="The native tinyBrain menu with note search, shortcuts and recent entries"></p>

The SwiftUI menu was rendered with sample records and background services disabled. [View the empty library](demo/menubar-panel.png).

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
