# Походження компонентів tinyBrain

Перевірено код, LICENSE і commit кожного донора 2026-09-04. Це реєстр фактичного використання у локальному прототипі, а не перелік обіцяних функцій.

| Джерело | Що використано | Де у tinyBrain | Ліцензія / commit | Статус підключення |
|---|---|---|---|---|
| [KeyType](https://github.com/johnbean393/KeyType) | Адаптовано `Packages/AutocompleteCore/Sources/AutocompleteCore/Text/NextWordSplitter.swift`: приймання одного слова через ICU, розділові знаки окремо | `CompletionBlocks.nextWord` | MIT, `21df2cc1f5271d3712d567e3c2491ac09174caf3` | Підключено (UI: `WritingInlineEditor`, `AssistantLab`, `AutocompleteController`, `TargetSelectionHelper`) |
| [TabType](https://github.com/nilava/TabType) | Адаптовано `Sources/TabType/Core/PhraseMemory.swift`: повторювані фрази за трислівним контекстом | `CompletionBlocks.rebuild`, phrase continuation | MIT, `ad29c6e6f45f1e3cb65ca35a34f4a7525b05f860` | Підключено (UI: `AppModel.completion`, джерело «Мої повторювані фрази») |
| [Sombra](https://github.com/andlsac/Sombra) | Адаптовано `Sources/Sombra/SpellCorrector.swift`: визначення мови й системна перевірка/доповнення слова | `CompletionBlocks` spelling helpers | MIT, `97c19c0cdb04209358f5cc36e692f6bce0fe827a` | Підключено (UI: `AppModel.suggestWriting`, джерело «Системний словник») |
| [Pretype](https://github.com/nikiomori/Pretype) | Адаптовано `TextInjector.swift`: UTF-16 без розриву emoji, позначені клавіатурні події; використано підхід `AXText.swift` до доступу й позиції курсора | `AutocompleteController`, `CompletionBlocks.utf16Chunks`, `TargetSelectionHelper` | MIT, `a2db5f8cd2706911e84e51a4e2b4f058c60c0dbc` | Підключено (динамічний перемикач `controller.enabled`, доступність AX) |
| [Inkling](https://github.com/dafuct/Inkling-macOS) | Адаптовано правила `CompletionPrompt.swift` і `MidWordCompletion.swift`: очищення відповіді, узгодження незакінченого слова | `CompletionBlocks.normalizeModelOutput` | MIT, `5f5763e703967b169c17aaac0cef0767c4c866da` | Підключено (UI: фільтр відповідей у `AppModel.completion`, `LocalModelCoordinator`) |
| [Cotabby](https://github.com/FuJacob/cotabby) | **AGPL:** адаптовано `Cotabby/Support/Suggestion/Output/TrailingDuplicationFilter.swift`, щоб не вставляти повтор тексту після курсора | `CompletionBlocks.duplicatesTrailingText` | **AGPL-3.0**, `d73a18582ae657dea23c742bf7ca46d87f3a05b8` | Підключено (фільтр у `CompletionBlocks.suggest` та `normalizeModelOutput`) |
| [apple-silicon-accelerometer](https://github.com/olvvier/apple-silicon-accelerometer) | Адаптовано відомості про AppleSPU HID usage, 22-байтовий звіт і масштаб прискорення; власна Swift-реалізація без Python чи привілеїв | `ChassisTapController` | MIT, `203685640287449eaecf521c24d1f5e52486ecb7`, див. `Licenses/apple-silicon-accelerometer-MIT.txt` | Підключено лише на сумісних MacBook; працює після явного ввімкнення |
| tinyVoice — наявний локальний застосунок | Прочитано контракти `TranscriptLog`, `MeetingStore`, `MeetingSegment`, `TermFixer`, `TextCorrector`; окремо написано сумісний адаптер. tinyVoice володіє записом і транскрибуванням | `TinyVoiceBridge`, `TinyVoiceActivity`, `LocalModel` | Власні дані користувача; код tinyVoice не скопійовано | Підключено (імпорт/синхронізація, стан запису мікрофона) |
| SQLite FTS5, AppKit, SwiftUI, NaturalLanguage | Локальний повнотекстовий пошук, персистентність, UI та мовні можливості системи | `BrainStore`, `Views`, core | Системні компоненти macOS | Підключено |
| [LokalBot](https://github.com/stevyhacker/lokalbot) | Досліджено сценарій «запис → пам’ять → підтверджене джерело». Код не запозичено | Дизайн бібліотеки та цитат | Лише посилання на дослідження | Не запозичено / notconnected |
| KnowledgeExchange & LiveSpeech | Двостороння схема версіонування з журналом і стримінговим ASR-контекстом | `Sources/TinyBrainCore/KnowledgeExchange.swift`, `LiveSpeechContext.swift` | Власна реалізація (TinyBrainCore) | **notconnected** (реалізовано в ядрі, не підключено до UI та зовнішнього IPC) |
| MLX / Apple Intelligence / llama.cpp | Вбудовані сторонні рушії інференсу донорів | Відсутні | Різні ліцензії донорів | **notconnected** (використовується виключно локальний Ollama loopback) |
| Prosper | Командний launcher | Відсутній | MIT | **notconnected** (не включено) |

Повні тексти ліцензій донорів лежать у `Licenses/` (`Cotabby-AGPL-3.0.txt`, `Inkling-MIT.txt`, `KeyType-MIT.txt`, `Pretype-MIT.txt`, `Sombra-MIT.txt`, `TabType-MIT.txt`, `apple-silicon-accelerometer-MIT.txt`) і входять у `.app`.

Прототип включає AGPL-компонент ([Cotabby](https://github.com/FuJacob/cotabby), функція `duplicatesTrailingText`) і **не позначається як суто MIT**. Його вихідний код постачається поруч. Позначення ліцензії зберігає походження; воно не змінює умов донорського коду.

## Що написано для цього конструктора

- Інкрементальний імпорт tinyVoice, старих і нових форматів зустрічей, довільних текстових транскриптів.
- Локальна база з явним джерелом і стабільним ID кожного запису; зміни тексту оновлюють існуючий запис.
- Спільний каталог термінів/аліасів та сумісний обмін словником tinyVoice.
- Перевірка AI-цитат: допускаються лише буквальні уривки з реально знайдених джерел.
- Native SwiftUI бібліотека, словник, лабораторія письма та керування підключеннями.
- Клієнт спільного локального Ollama. Оригінальні MLX/llama.cpp рушії донорів у цей `.app` не переносились.
- 0.3: власні `NSStatusItem`/`NSPopover` + SwiftUI, read-only адаптер KnowledgeStore v4, переносний SQLite архів і privacy policy. Нових сторонніх залежностей немає.

## Дизайн верхньої панелі 0.3

Структурні референси: [CleanMyMac Menu](https://macpaw.com/support/cleanmymac-x/knowledgebase/cleanmymac-x-menu) — огляд і швидкі дії; [iStat Menus](https://bjango.com/mac/istatmenus/) — деталізація на вимогу; [Raycast](https://www.raycast.com/) — пошук і клавіатура. Їхній код, графічні активи та брендовий дизайн не скопійовано. Панель використовує власну палітру tinyBrain, SF Symbols і матеріали macOS; анімація розкриття 160 мс поважає Reduce Motion.

Окремий командний launcher з Prosper, записувач зустрічей із LokalBot та новий рушій диктовки не включені (notconnected): ці компоненти не потрібні для зв’язку з наявним tinyVoice.
