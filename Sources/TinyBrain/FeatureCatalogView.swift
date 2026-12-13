import SwiftUI

struct FeatureCatalogView: View {
    @EnvironmentObject private var model:BrainModel
    @ObservedObject var controller:AutocompleteController
    @ObservedObject var screenMemory:ScreenMemoryController
    @State private var showMissing = false
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Можливості та походження").font(.title3.weight(.semibold))
            Text("Перенесено окремі компоненти шести проєктів. Тут видно їхню фактичну доступність у tinyBrain.")
                .font(.callout).foregroundStyle(.secondary)
            feature("Прийняття по словах",donor:"KeyType · MIT",state:"Доступно",active:true,
                    detail:"У «Письмі» — «Прийняти слово». У системному режимі — Tab для слова, Shift-Tab для всього залишку.")
            feature("Пам’ять фраз",donor:"TabType · MIT",state:"Підключено",active:true,
                    detail:"Вчиться на імпортованих диктовках. Повторена щонайменше двічі фраза дає підказку з джерелом «Мої повторювані фрази».")
            feature("Орфографія та доповнення слів",donor:"Sombra · MIT",state:"Підключено",active:true,
                    detail:"«Письмо» → «Продовжити думку». Для підтримуваної мови результат позначений «Системний словник».")
            feature("Курсор і системна вставка",donor:"Pretype · MIT",state:controller.enabled ? "Увімкнено" : "Вимкнено",active:controller.enabled,
                    detail:"Разовий Fn або автоматичний локальний preview у дозволеному полі; окремий перемикач дозволяє онлайн-покращення. Tab вставляє лише після перевірки поля й фокуса.")
            feature("Очищення відповіді моделі",donor:"Inkling · MIT",state:"Автоматично",active:true,
                    detail:"Забирає зайві обгортки та перевіряє продовження неповного слова. Окремої кнопки немає; діє на модельні підказки.")
            feature("Захист від повторення тексту",donor:"Cotabby · AGPL-3.0",state:"Автоматично",active:true,
                    detail:"Підказка, що дублює текст після курсора, відкидається. Цей блок помітний при редагуванні всередині речення.")
            feature("Опрацьована пам’ять та обговорення",donor:"tinyBrain + дані tinyVoice",state:model.smartChoice == nil ? "Модель недоступна" : "Через розумний мозок",active:model.smartChoice != nil,
                    detail:"Відкрий запис: «Огляд» показує суть й окремі пункти, «Обговорити» розвиває ідеї, «Повний текст» відкриває джерело.")
            feature("Знання як контекст письма",donor:"Власна інтеграція",state:model.includeKnowledgeInWriting ? "Увімкнено" : "За вибором",active:model.includeKnowledgeInWriting,
                    detail:"У «Письмі» є окремий перемикач. Додає знайдені уривки до підказок; це не OCR екрана.")
            feature("Верхня панель",donor:"Власний SwiftUI + AppKit",state:"Доступно",active:true,
                    detail:"Іконка tinyBrain у рядку меню або ⌘⇧P у застосунку: пошук, швидкі розділи, автоімпорт і посилання на моделі в «Помічнику». Бібліотеку можна закрити окремо.")
            feature("Знання tinyVoice",donor:"Читання KnowledgeStore v4",state:model.externalKnowledge == nil ? "Джерело недоступне" : "Лише читання",active:model.externalKnowledge != nil,
                    detail:"Люди, проєкти, твердження й задачі зі статусами, цитатами та зв’язками. Дані tinyVoice не переписуються; це ще не двостороння синхронізація.")
            feature("Контекст розмови та відповіді",donor:"OnDemandScreenContext",state:"Доступно",active:true,
                    detail:"Fn×2 зчитує видиме активне вікно локально; браузер без надійно підтвердженого звичайного режиму, паролі й захищені поля відхиляються.")
            feature("Зашифрована екранна пам’ять",donor:"ScreenMemoryController + CryptoKit",state:screenMemory.isCapturing ? "Збирає" : screenMemory.enabled ? "Пауза" : "Вимкнено",active:screenMemory.isCapturing,
                    detail:"Окреме явне ввімкнення; лише дозволене активне вікно, сирий текст 24 год, перевірені буквальні спостереження — в окремому довгому AES-GCM-сховищі. Обидва можна переглянути й видалити.")
            feature("Атомарні чернетки",donor:"DraftStore",state:"Увімкнено",active:true,
                    detail:"Чернетки письма, помічника, обговорень та словника зберігаються атомарно (0o600) й переживають перезапуск.")
            feature("Локальний координатор моделей",donor:"LocalModelCoordinator",state:"Стан у Помічнику",active:true,
                    detail:"Встановлені Ollama-моделі з перевіркою локальних ваг і OLLAMA_NO_CLOUD=1. Стан і діагностика — в «Помічнику» → «Розширені налаштування».")
            feature("Моделі Claude і Codex",donor:"Принцип виявлення Variator · власна інтеграція",state:"Стан у Помічнику",active:true,
                    detail:"У «Помічнику» є два маршрути: швидке письмо й розумний мозок. Увімкнений автоматичний preview починається локально; швидка онлайн-модель може його замінити в дозволеній програмі.")
            feature("Локальний міст tinyVoice",donor:"KnowledgeExchange & LiveSpeech",state:model.tinyVoiceExchangeEnabled ? "Увімкнено" : "Вимкнено",active:model.tinyVoiceExchangeEnabled,
                    detail:"Живий ASR-контекст і непрозорі підтверджені envelopes йдуть лише через локальний socket. Увімкніть міст тут і в tinyVoice → Meeting; жодна база іншого застосунку напряму не відкривається.")
            feature("Резервна копія та відновлення",donor:"SQLite backup API + SHA-256",state:"Доступно",active:true,
                    detail:"Асинхронний експорт/відновлення в ізольовану нову папку з перевіркою SHA-256. Включає налаштування й чернетки tinyBrain.")
            HStack {
                Button("Відкрити письмо") { model.selectedSection = .writing }
                Button("Відкрити словник") { model.selectedSection = .dictionary }
            }
            DisclosureGroup("Що з попереднього списку ще не перенесено",isExpanded:$showMissing) {
                VStack(alignment:.leading,spacing:9) {
                    Text("• Автоматичне підвищення екранних спостережень до довготривалих затверджених знань: ще не ввімкнено.")
                    Text("• Окремі рушії MLX, Apple Intelligence і вбудований llama.cpp; зараз використовується перевірена локальна Ollama.")
                    Text("• Каталог emoji, /макроси, обчислення й конвертації.")
                    Text("• Векторний пошук, MCP та автоматичне оновлення Sparkle.")
                }.font(.callout).foregroundStyle(.secondary).padding(.top,8)
            }
        }
    }
    private func feature(_ title:String,donor:String,state:String,active:Bool,detail:String) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(alignment:.firstTextBaseline) {
                Text(title).font(.headline)
                Spacer(minLength:10)
                Label(state,systemImage:active ? "checkmark.circle" : "circle.dashed")
                    .font(.caption).foregroundStyle(active ? Color.green : Color.secondary)
            }
            Text(donor).font(.caption).foregroundStyle(.secondary)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }.padding(.bottom,7)
    }
}
