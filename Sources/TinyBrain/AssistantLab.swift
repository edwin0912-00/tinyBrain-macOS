import AppKit
import ApplicationServices
import SwiftUI
import TinyBrainCore

enum AssistantContextFailure:LocalizedError {
    case providerUnavailable
    case emptyProviderResult
    case insufficientContext

    var errorDescription:String? {
        switch self {
        case .providerUnavailable: return "Немає дозволеного джерела контексту розмови."
        case .emptyProviderResult: return "Джерело не повернуло контекст розмови."
        case .insufficientContext: return "Потрібен контекст: відкрийте повідомлення або додайте кілька слів про ситуацію."
        }
    }
}

struct CachedVisibleContext: Equatable, Sendable {
    let text: String
    let sourceID: String
    let contentHash: String
    let bundleID: String
    let windowID: UInt32
    let windowTitle: String
    let browserURL: URL?
    let method: ScreenCaptureMethod
    let observedAt: Date
}

@MainActor final class AssistantSession:ObservableObject {
    typealias ReplyContextProvider = @MainActor () async throws -> String
    typealias CompletionContextProvider = @MainActor () -> CachedVisibleContext?
    typealias LiveReplyContextProvider = @MainActor () async -> LiveSpeechReplyContext?
    typealias LiveReplyContextValidator = @MainActor (LiveSpeechReplyContext) async -> Bool

    struct ContextRequestResult {
        let text: String
        let cachedContext: CachedVisibleContext?
        let cachedContextProvider: CompletionContextProvider?
        let liveContext: LiveSpeechReplyContext?
        let liveContextValidator: LiveReplyContextValidator?

        func isCurrent() async -> Bool {
            if let cachedContext {
                guard await cachedContextProvider?() == cachedContext else { return false }
            }
            if let liveContext {
                return await liveContextValidator?(liveContext) ?? false
            }
            return true
        }
    }

    /// AppModel supplies `@MainActor () async throws -> String`, enforcing its permission, allowlist, and freshness policy and returning only conversation text. Throw when no safe context is available; errors appear in status. Invoked only for explicit replies with an empty context field.
    var replyContextProvider: ReplyContextProvider?
    /// Prior-window raw context is local-only; knowledge excerpt consent is a separate boundary.
    var cachedReplyContextProvider: CompletionContextProvider?
    /// A nonblocking, cached-only source for inline completion. Never triggers screen capture.
    var completionContextProvider: CompletionContextProvider?
    /// Finalized local meeting context; request assembly gates invocation to local replies with exchange enabled.
    var liveReplyContextProvider: LiveReplyContextProvider?
    /// Confirms the selected live packet still describes the current active meeting after awaits.
    var liveReplyContextValidator: LiveReplyContextValidator?
    /// Read dynamically so disabling the exchange invalidates an in-flight live-context reply.
    var liveReplyContextEnabled: @MainActor () -> Bool = { false }
    var encryptedKnowledgeSearch: ((String, Int) -> [SearchHit])?
    @Published var text="" {
        didSet { draftStore?.saveAssistantDraft(context: context, text: text) }
    }
    @Published var context="" {
        didSet {
            draftStore?.saveAssistantDraft(context: context, text: text)
            if oldValue != context { cancel() }
        }
    }
    weak var draftStore: DraftStore?
    @Published var suggestion=""
    @Published var status="Поставте курсор у редактор. Fn — доповнення; Fn×2 — відповідь."
    @Published var sources:[SearchHit]=[]
    @Published var style:ReplyStyle {
        didSet { preferences.set(style.rawValue,forKey:"assistant.style"); if oldValue != style { cancel() } }
    }
    @Published var useKnowledge:Bool {
        didSet { preferences.set(useKnowledge,forKey:"assistant.knowledge"); if oldValue != useKnowledge { cancel() } }
    }
    @Published var shortRoute:String {
        didSet { preferences.set(shortRoute,forKey:"assistant.shortRoute"); if oldValue != shortRoute { cancel() } }
    }
    @Published var replyRoute:String {
        didSet { preferences.set(replyRoute,forKey:"assistant.replyRoute"); if oldValue != replyRoute { cancel() } }
    }
    @Published var codexRoute:String { didSet { preferences.set(codexRoute,forKey:"assistant.codexRoute") } }
    @Published var shortEffort:String {
        didSet { preferences.set(shortEffort,forKey:"assistant.shortEffort"); if oldValue != shortEffort { cancel() } }
    }
    @Published var replyEffort:String {
        didSet { preferences.set(replyEffort,forKey:"assistant.replyEffort"); if oldValue != replyEffort { cancel() } }
    }
    @Published var codexEffort:String { didSet { preferences.set(codexEffort,forKey:"assistant.codexEffort") } }
    @Published var shortFast:Bool {
        didSet { preferences.set(shortFast,forKey:"assistant.shortFast"); if oldValue != shortFast { cancel() } }
    }
    @Published var replyFast:Bool {
        didSet { preferences.set(replyFast,forKey:"assistant.replyFast"); if oldValue != replyFast { cancel() } }
    }
    @Published var codexFast:Bool { didSet { preferences.set(codexFast,forKey:"assistant.codexFast") } }
    @Published var externalKnowledgeAllowed=false {
        didSet { if oldValue != externalKnowledgeAllowed { cancel() } }
    }
    var availableReplyModels:[ModelChoice]=[] {
        didSet { if oldValue != availableReplyModels { cancel() } }
    }
    @Published var busy=false
    @Published var armed=false
    @Published var action:AssistantAction = .complete
    weak var editor:AssistantTextView?
    private var task:Task<Void,Never>?
    private var revision=UUID()
    private var snapshot=""
    private var selection=NSRange(location:0,length:0)
    var store:BrainStore?
    private var runtime:Process?
    private let preferences:UserDefaults
    init(preferences:UserDefaults = .standard) {
        self.preferences=preferences
        style=preferences.string(forKey:"assistant.style").flatMap(ReplyStyle.init(rawValue:)) ?? .natural
        useKnowledge=preferences.object(forKey:"assistant.knowledge") as? Bool ?? true
        shortRoute=preferences.string(forKey:"assistant.shortRoute") ?? ""
        replyRoute=preferences.string(forKey:"assistant.replyRoute") ?? ""
        codexRoute=preferences.string(forKey:"assistant.codexRoute") ?? ""
        shortEffort=preferences.string(forKey:"assistant.shortEffort") ?? "auto"
        replyEffort=preferences.string(forKey:"assistant.replyEffort") ?? "auto"
        codexEffort=preferences.string(forKey:"assistant.codexEffort") ?? "auto"
        shortFast=preferences.bool(forKey:"assistant.shortFast")
        replyFast=preferences.bool(forKey:"assistant.replyFast")
        codexFast=preferences.bool(forKey:"assistant.codexFast")
    }

    func startRuntime() {
        guard runtime?.isRunning != true else { status="Локальний процес уже працює"; return }
        let process=Process(); process.executableURL=URL(fileURLWithPath:"/Applications/Ollama.app/Contents/Resources/ollama")
        process.arguments=["serve"]
        var env=ProcessInfo.processInfo.environment
        env["OLLAMA_HOST"]="127.0.0.1:11435"; env["OLLAMA_NO_CLOUD"]="1"
        env["OLLAMA_KEEP_ALIVE"]="2m"; env["OLLAMA_DEBUG_LOG_REQUESTS"]="false"
        for key in ["HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","http_proxy","https_proxy","all_proxy"] { env.removeValue(forKey:key) }
        process.environment=env; process.standardOutput=FileHandle.nullDevice; process.standardError=FileHandle.nullDevice
        do { try process.run(); runtime=process; status="Запуск локального Ollama :11435. Перед кожним запитом перевіряється cloud.disabled." }
        catch { status="Не вдалося запустити наявний Ollama: \(error.localizedDescription)" }
    }
    func cancel() {
        revision=UUID(); task?.cancel(); task=nil; busy=false; suggestion=""; editor?.needsDisplay=true
    }
    func edited() {
        cancel()
        if armed { request(.complete,delay:true) }
    }
    func stop() { armed=false; cancel(); status="Скасовано" }
    func request(_ action:AssistantAction,delay:Bool=false) {
        guard let editor, !editor.hasMarkedText() else { return }
        cancel(); self.action=action
        let raw=editor.string as NSString, range=editor.selectedRange()
        guard range.length == 0, range.location <= raw.length else { status="Зніміть виділення й поставте курсор у місце вставлення"; return }
        snapshot=editor.string; selection=range
        let before=raw.substring(to:range.location), after=raw.substring(from:range.location)
        let needsBoundary = action == .complete && before.last?.isWhitespace != true
        let promptBefore = needsBoundary ? before + " " : before
        let context=self.context, contextProvider=replyContextProvider
        let completionContextProvider = self.completionContextProvider
        let liveReplyContextProvider = self.liveReplyContextProvider
        let liveReplyContextValidator = self.liveReplyContextValidator
        let liveReplyContextEnabled = self.liveReplyContextEnabled
        let style=self.style, token=revision
        let encryptedKnowledgeSearch = self.encryptedKnowledgeSearch
        let dictionary = (try? store?.dictionary()) ?? []
        let route = action == .reply ? replyRoute : shortRoute
        let choice = availableReplyModels.first(where: { $0.id == route })
        let effort = action == .reply ? replyEffort : shortEffort
        let fast = action == .reply ? replyFast : shortFast
        guard let choice else {
            status="Обрана модель відповіді недоступна. Оновіть канали або виберіть іншу."; armed=false; return
        }
        armed = action == .complete && choice.channel == .ollama
        let canUseLocalLiveReplyContext = action == .reply
            && choice.channel == .ollama
            && liveReplyContextEnabled()
            && liveReplyContextProvider != nil
            && liveReplyContextValidator != nil
        if action == .reply, context.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
           contextProvider == nil, !canUseLocalLiveReplyContext {
            status=AssistantContextFailure.providerUnavailable.localizedDescription; armed=false; return
        }
        if action == .reply, !context.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
           !LocalAssistant.replyContextReady(context) {
            status=AssistantContextFailure.insufficientContext.localizedDescription; armed=false; return
        }
        guard !(before+context).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                (action == .reply && (contextProvider != nil || canUseLocalLiveReplyContext)) else {
            status="Додайте текст або контекст розмови"; armed=false; return
        }
        let canUseKnowledge = Self.shouldUseKnowledge(
            useKnowledge, replyChoice: choice,
            externalAllowed: externalKnowledgeAllowed
        )
        sources=[]
        busy=true; status="Готую \(action == .complete ? "коротку підказку" : "відповідь") через \(choice.title)…"
        task=Task { [weak self] in
            do {
                if delay { try await Task.sleep(for:.milliseconds(400)) }
                try Task.checkCancellation()
                let contextRequest: ContextRequestResult
                do {
                    contextRequest = try await Self.contextRequest(
                        context, action: action, provider: contextProvider,
                        completionProvider: completionContextProvider,
                        cachedReplyProvider: self?.cachedReplyContextProvider,
                        allowCachedReplyContext: Self.mayUseCachedInternalVisibleContext(
                            replyChoice: choice, externalAllowed: self?.externalKnowledgeAllowed ?? false
                        ),
                        allowCachedCompletionContext: Self.mayUseCachedInternalVisibleContext(
                            replyChoice: choice, externalAllowed: self?.externalKnowledgeAllowed ?? false
                        ),
                        choice: choice,
                        liveReplyContextProvider: liveReplyContextProvider,
                        liveReplyContextValidator: liveReplyContextValidator,
                        allowLiveReplyContext: action == .reply && choice.channel == .ollama && liveReplyContextEnabled()
                    )
                } catch {
                    guard let self, !Task.isCancelled, token == self.revision else { return }
                    self.busy=false; self.status="Не вдалося отримати контекст розмови: \(error.localizedDescription)"; return
                }
                let requestContext = contextRequest.text
                guard let self, !Task.isCancelled, token == self.revision, self.editor?.string == snapshot,
                      self.editor?.selectedRange() == range else { return }
                guard !(before+requestContext).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                    self.busy=false; self.armed=false; self.status="Додайте текст або контекст розмови"; return
                }
                let contextSource: String?
                if action != .reply {
                    contextSource = nil
                } else if let liveContext = contextRequest.liveContext {
                    contextSource = "tinyVoice · finalized live observation (not an approved decision) · meeting \(liveContext.sessionID)"
                } else if !context.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    contextSource = "ручне поле"
                } else if !requestContext.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && contextProvider != nil {
                    contextSource = "провайдер"
                } else {
                    contextSource = "текст редактора"
                }
                let query = Self.knowledgeQuery(context:requestContext,before:before)
                let sources = canUseKnowledge
                    ? BrainModel.selectKnowledgeHits(
                        ordinary: (try? self.store?.search(query, limit: 3)) ?? [],
                        encrypted: encryptedKnowledgeSearch?(query, 3) ?? [],
                        limit: 3
                    ) : []
                self.sources=sources
                let cachedCompletionContextUsed = action == .complete
                    && context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && contextRequest.cachedContext != nil
                guard choice.channel == .ollama
                    || ((!cachedCompletionContextUsed && sources.isEmpty) || self.externalKnowledgeAllowed) else {
                    self.busy=false; self.status="Онлайн-передача контексту вимагає окремої згоди"; return
                }
                guard await contextRequest.isCurrent() else {
                    self.busy=false
                    self.status = contextRequest.liveContext == nil
                        ? "Кешований контекст змінився. Запустіть запит знову."
                        : "Живий контекст tinyVoice змінився. Запустіть відповідь знову."
                    return
                }
                let result=try await ModelChannels.generate(
                    action: action, using: choice, before: promptBefore, after: after,
                    context: requestContext, sources: sources, style: style,
                    effort: effort == "auto" ? nil : effort, fast: fast,
                    requireTrustedProcess: delay, dictionary: dictionary
                )
                guard await contextRequest.isCurrent() else {
                    self.busy=false
                    self.status = contextRequest.liveContext == nil
                        ? "Кешований контекст змінився. Підказку скасовано."
                        : "Живий контекст tinyVoice змінився. Відповідь скасовано."
                    return
                }
                let insertion: String
                if action == .complete {
                    guard let normalized = CompletionBlocks.normalizeModelOutput(result, prefix: promptBefore, after: after) else {
                        throw ModelChannelError.invalidResponse("Модель не повернула безпечне продовження тексту.")
                    }
                    insertion = needsBoundary ? " " + normalized : normalized
                } else {
                    insertion = result
                }
                guard !Task.isCancelled, token == self.revision, self.editor?.string == self.snapshot,
                      self.editor?.selectedRange() == self.selection else { return }
                let current=(try? self.store?.records()) ?? []
                let currentEncrypted = encryptedKnowledgeSearch?(query, 3) ?? []
                guard sources.allSatisfy({ source in
                    current.contains(where: { $0 == source.record }) ||
                        currentEncrypted.contains(where: { $0.record == source.record })
                }) else {
                    self.busy=false; self.status="Джерела змінились. Запустіть запит знову."; return
                }
                self.suggestion=insertion; self.busy=false
                self.status="\(choice.title)\(contextSource.map { " · контекст: \($0)" } ?? "") · \(sources.count) джерел · Tab — \(action == .reply ? "вставити відповідь" : "слово") · ⇧Tab — усе · Esc — скасувати"
                self.editor?.needsDisplay=true
            } catch {
                guard let self, !Task.isCancelled, token == self.revision else { return }
                self.busy=false; self.status=error.localizedDescription
            }
        }
    }

    static func mayUseCachedInternalVisibleContext(replyChoice: ModelChoice, externalAllowed _: Bool) -> Bool {
        replyChoice.channel == .ollama
    }

    static func contextForRequest(
        _ context: String,
        action: AssistantAction,
        provider: ReplyContextProvider?,
        completionProvider: CompletionContextProvider? = nil,
        cachedReplyProvider: CompletionContextProvider? = nil,
        allowCachedReplyContext: Bool = false,
        allowCachedCompletionContext: Bool = false
    ) async throws -> String {
        try await contextRequest(
            context, action: action, provider: provider,
            completionProvider: completionProvider,
            cachedReplyProvider: cachedReplyProvider,
            allowCachedReplyContext: allowCachedReplyContext,
            allowCachedCompletionContext: allowCachedCompletionContext
        ).text
    }

    static func contextRequest(
        _ context: String,
        action: AssistantAction,
        provider: ReplyContextProvider?,
        completionProvider: CompletionContextProvider? = nil,
        cachedReplyProvider: CompletionContextProvider? = nil,
        allowCachedReplyContext: Bool = false,
        allowCachedCompletionContext: Bool = false,
        choice: ModelChoice? = nil,
        liveReplyContextProvider: LiveReplyContextProvider? = nil,
        liveReplyContextValidator: LiveReplyContextValidator? = nil,
        allowLiveReplyContext: Bool = false
    ) async throws -> ContextRequestResult {
        if action == .complete {
            if !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ContextRequestResult(text: context, cachedContext: nil, cachedContextProvider: nil,
                                            liveContext: nil, liveContextValidator: nil)
            }
            guard allowCachedCompletionContext, let cached = completionProvider?() else {
                return ContextRequestResult(text: context, cachedContext: nil, cachedContextProvider: nil,
                                            liveContext: nil, liveContextValidator: nil)
            }
            return ContextRequestResult(text: cached.text, cachedContext: cached, cachedContextProvider: completionProvider,
                                        liveContext: nil, liveContextValidator: nil)
        }
        if !context.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            guard LocalAssistant.replyContextReady(context) else { throw AssistantContextFailure.insufficientContext }
            return ContextRequestResult(text: context, cachedContext: nil, cachedContextProvider: nil,
                                        liveContext: nil, liveContextValidator: nil)
        }
        if allowLiveReplyContext, choice?.channel == .ollama,
           let liveReplyContextProvider, let liveReplyContextValidator,
           let liveContext = await liveReplyContextProvider(),
           LocalAssistant.replyContextReady(liveContext.text) {
            return ContextRequestResult(
                text: liveContext.text, cachedContext: nil, cachedContextProvider: nil,
                liveContext: liveContext, liveContextValidator: liveReplyContextValidator
            )
        }
        if allowCachedReplyContext, let cached = cachedReplyProvider?(),
           !cached.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard LocalAssistant.replyContextReady(cached.text) else { throw AssistantContextFailure.insufficientContext }
            return ContextRequestResult(text: cached.text, cachedContext: cached, cachedContextProvider: cachedReplyProvider,
                                        liveContext: nil, liveContextValidator: nil)
        }
        guard let provider else { throw AssistantContextFailure.providerUnavailable }
        let supplied = try await provider()
        guard !supplied.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw AssistantContextFailure.emptyProviderResult
        }
        guard LocalAssistant.replyContextReady(supplied) else { throw AssistantContextFailure.insufficientContext }
        return ContextRequestResult(text: supplied, cachedContext: nil, cachedContextProvider: nil,
                                    liveContext: nil, liveContextValidator: nil)
    }

    static func knowledgeQuery(context: String, before: String) -> String {
        String((context+" "+before).suffix(1000))
    }

    func accept(all:Bool) {
        guard let editor, !suggestion.isEmpty, !editor.hasMarkedText(), editor.string == snapshot,
              editor.selectedRange() == selection else { cancel(); return }
        let split = all || action == .reply ? (head:suggestion,rest:"") : CompletionBlocks.nextWord(suggestion)
        let rest=split.rest; armed=false
        editor.insertText(split.head,replacementRange:selection)
        text=editor.string; snapshot=text; selection=editor.selectedRange(); suggestion=rest
        status=rest.isEmpty ? "Вставлено в редактор. Нічого не надіслано." : "Tab — наступне слово · ⇧Tab — решта"
        editor.needsDisplay=true
    }

    static func shouldUseKnowledge(_ enabled:Bool, replyChoice:ModelChoice?, externalAllowed:Bool) -> Bool {
        enabled && (replyChoice == nil || replyChoice?.channel == .ollama || externalAllowed)
    }
}

struct AssistantLab:View {
    @EnvironmentObject private var model:BrainModel
    @ObservedObject var session:AssistantSession
    @ObservedObject var controller:AutocompleteController
    private var primaryChoices:[ModelChoice] { Self.visiblePrimaryChoices(from:model.channelInventory.choices) }

    static func visiblePrimaryChoices(from choices:[ModelChoice]) -> [ModelChoice] {
        ModelRoutePolicy.visibleChoices(choices)
    }

    static func unavailableRouteLabel(selectedID:String, choices:[ModelChoice]) -> String? {
        guard !selectedID.isEmpty else { return nil }
        guard !ModelRoutePolicy.visibleChoices(choices).contains(where:{$0.id == selectedID}) else { return nil }
        guard let choice = choices.first(where:{$0.id == selectedID}) else { return "\(selectedID) · недоступна" }
        return "\(choice.channel.rawValue.capitalized) · \(choice.title) — локальний fallback прихований, поки доступна онлайн-модель"
    }

    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                Text("Помічник · моделі").font(.title.bold())
                Text("Два маршрути покривають письмо й роботу з контекстом. Онлайн-моделі мають пріоритет; локальний варіант з’являється лише коли онлайн-канали недоступні.")
                    .font(.callout).foregroundStyle(.secondary)
                if !AXIsProcessTrusted() {
                    VStack(alignment:.leading,spacing:6) {
                        Label("Fn і Tab в інших програмах зараз не працюють: tinyBrain не має Accessibility", systemImage:"exclamationmark.triangle.fill")
                            .font(.callout.bold())
                        Text("Внутрішній редактор нижче працює окремо. Після дозволу macOS збережений системний перемикач відновиться при поверненні в tinyBrain.")
                            .font(.caption)
                        Button("Відкрити Accessibility") { controller.requestPermission() }
                    }
                    .padding(12)
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .background(.orange.opacity(0.14),in:RoundedRectangle(cornerRadius:10))
                } else if !controller.enabled {
                    HStack {
                        Label("Системні Fn і Tab вимкнені",systemImage:"keyboard")
                        Button("Увімкнути") { controller.setEnabled(true) }
                    }
                    .font(.callout)
                } else if controller.shortcut.conflictsWithTinyVoice() {
                    Label("\(controller.shortcut.label) зайнята tinyVoice; оберіть іншу клавішу",systemImage:"exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                } else {
                    Label("Системні Fn і Tab: \(controller.status)",systemImage:"keyboard")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Клавіша й автоматичні підказки…", systemImage: "keyboard") { model.selectedSection = .connections }
                HStack {
                    Picker("Стиль",selection:$session.style) { ForEach(ReplyStyle.allCases,id:\.self) { Text($0.rawValue).tag($0) } }
                    Toggle("Знання",isOn:$session.useKnowledge)
                }.onChange(of:session.style) { _,_ in session.stop(); model.autocomplete.invalidateContext() }
                    .onChange(of:session.useKnowledge) { _,_ in session.stop(); model.autocomplete.invalidateContext() }
                VStack(alignment:.leading,spacing:12) {
                    Text("Основні маршрути").font(.title3.bold())
                    modelRole("Швидке письмо · Fn", symbol:"bolt.fill", detail:"Продовження, коротке доповнення й окрема перевірка тексту.",
                              selection:Binding(get:{session.shortRoute},set:{model.selectFastRoute($0)}))
                        .onChange(of:session.shortRoute) { _,_ in
                            session.stop(); session.shortEffort="auto"; session.shortFast=false
                            model.autocomplete.invalidateContext(); model.clearWritingSuggestion()
                            model.updateShortRouteRepeatPolicy()
                        }
                    if let fastChoice = model.fastChoice, fastChoice.channel != .ollama {
                        Text("Ручний запит передає текст біля курсора до \(fastChoice.title). Фонова передача онлайн вмикається окремо в «Налаштуваннях».")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    modelRole("Розумний мозок · Fn×2", symbol:"brain.head.profile", detail:"Відповіді, пам’ять, аналіз зустрічей та обговорення.",
                              selection:Binding(get:{session.replyRoute},set:{model.selectSmartRoute($0)}))
                        .onChange(of:session.replyRoute) { _,_ in
                            session.stop(); session.replyEffort="auto"; session.replyFast=false
                            session.externalKnowledgeAllowed=false
                            model.autocomplete.invalidateContext(); model.clearWritingSuggestion()
                        }
                    if let smartChoice = model.smartChoice, smartChoice.channel != .ollama {
                        Toggle("Дозволити зовнішній моделі уривки з моєї бази знань", isOn:$session.externalKnowledgeAllowed)
                            .font(.caption)
                            .onChange(of:session.externalKnowledgeAllowed) { _,_ in
                                session.stop(); model.autocomplete.invalidateContext(); model.clearWritingSuggestion()
                            }
                        Text("Дозвіл на уривки діє лише до закриття tinyBrain. Коли він увімкнений, уривки можуть використовувати Fn, Fn×2 та фонові онлайн-підказки. Саме сканування екрана й відбір знань лишаються локальними.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Контекст розмови / запит, на який відповідаємо").font(.headline)
                TextEditor(text:$session.context).font(.body).frame(height:85).padding(8)
                    .background(.quaternary,in:RoundedRectangle(cornerRadius:8))
                    .onChange(of:session.context) { _,_ in
                        session.armed = false
                        session.cancel()
                        session.status = "Контекст оновлено. Перевірте його перед Fn×2."
                    }
                Button("Взяти останній контекст з екрана", systemImage: "text.viewfinder") {
                    model.useRecentScreenContextInAssistant()
                }
                Button("Контекст поточної зустрічі", systemImage: "waveform") {
                    Task { await model.useLiveSpeechContextInAssistant() }
                }
                Text("Копіює лише обмежені finalized-фрагменти tinyVoice у видиме поле як звичайну чернетку. Перевірте текст перед явною відповіддю; частковий ASR не використовується.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Контекст з іншої програми спершу з’являється в полі вище для перегляду. Порожнє поле не запускає відповідь без контексту.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Твій текст — підказка з’являється біля курсора").font(.headline)
                AssistantEditor(session:session).frame(height:170)
                    .overlay(RoundedRectangle(cornerRadius:8).stroke(.secondary.opacity(0.3)))
                HStack {
                    Button("Доповнити · \(controller.shortcut.label)") { session.editor?.window?.makeFirstResponder(session.editor); session.request(.complete) }
                    Button("Відповісти · \(controller.shortcut.label)×2") { session.editor?.window?.makeFirstResponder(session.editor); session.request(.reply) }
                        .disabled(model.smartChoice == nil)
                    Button("Скасувати") { session.stop() }.disabled(!session.busy && session.suggestion.isEmpty && !session.armed)
                    if session.busy { ProgressView().controlSize(.small) }
                }
                Text(session.status).font(.caption).textSelection(.enabled)
                if !session.suggestion.isEmpty {
                    Text("Повна пропозиція (ще не вставлена)").font(.caption.bold())
                    Text(session.suggestion).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Прийняти все") { session.accept(all:true) }
                }
                if !session.sources.isEmpty {
                    DisclosureGroup("Використаний контекст: \(session.sources.count) джерел") {
                        ForEach(session.sources) { hit in VStack(alignment:.leading) {
                            Text(hit.record.title).font(.caption.bold())
                            Text(hit.excerpt).font(.caption).textSelection(.enabled)
                        }.padding(.vertical,4) }
                    }
                }
                Divider()
                Text("Автоматичні підказки налаштовуються у «Налаштуваннях». Подвійне натискання читає видиме вікно на запит; постійна екранна пам’ять вмикається окремо. Нічого не вставляється без Tab.")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Розширені налаштування") {
                    VStack(alignment:.leading,spacing:10) {
                        if let choice = model.fastChoice {
                            Text("Швидке письмо · \(choice.title)").font(.subheadline.weight(.semibold))
                            routeOptions(choice,effort:$session.shortEffort,fast:$session.shortFast)
                        }
                        if let choice = model.smartChoice {
                            Text("Розумний мозок · \(choice.title)").font(.subheadline.weight(.semibold))
                            routeOptions(choice,effort:$session.replyEffort,fast:$session.replyFast)
                        }
                        if model.isRefreshingChannels {
                            ProgressView("Шукаю й перевіряю моделі…").controlSize(.small)
                        }
                        Text("Стан каналів").font(.subheadline.weight(.semibold))
                        LabeledContent("Claude",value:model.channelInventory.claudeStatus)
                        LabeledContent("Codex",value:model.channelInventory.codexStatus)
                        if !model.channelInventory.choices.contains(where:{$0.channel != .ollama}) {
                            LabeledContent("Локальний fallback",value:model.previewModel ?? "недоступний")
                            Text(model.modelStatus).font(.caption).foregroundStyle(.secondary)
                            Text("Фоновий preview використовує локальний Ollama з перевіркою cloud.disabled.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Запустити локальний runtime") { session.startRuntime() }
                        }
                        Button(model.isRefreshingChannels ? "Перевіряю моделі…" : "Оновити моделі та канали") {
                            Task { await model.refreshModels(forceClaudeProbe:true) }
                        }.disabled(model.isRefreshingChannels)
                    }
                    .padding(.top,8)
                }
            }.padding(26)
        }.onAppear {
            syncAvailableRoutes()
            normalizeRouteOptions()
            model.updateShortRouteRepeatPolicy()
        }
        .onChange(of:model.channelInventory.choices) { _,_ in syncAvailableRoutes(); normalizeRouteOptions() }
        .onDisappear { session.stop() }
    }

    private func syncAvailableRoutes() {
        session.availableReplyModels = model.channelInventory.choices
    }

    private func normalizeRouteOptions() {
        if let quick = model.channelInventory.choices.first(where: { $0.id == session.shortRoute }) {
            if !quick.capabilities.reasoningEfforts.contains(session.shortEffort) { session.shortEffort="auto" }
            if !quick.capabilities.supportsFast { session.shortFast=false }
        }
        if let full = model.channelInventory.choices.first(where: { $0.id == session.replyRoute }) {
            if !full.capabilities.reasoningEfforts.contains(session.replyEffort) { session.replyEffort="auto" }
            if !full.capabilities.supportsFast { session.replyFast=false }
        }
    }

    @ViewBuilder private func modelRole(_ title:String, symbol:String, detail:String,selection:Binding<String>) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Label(title,systemImage:symbol).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
            Picker(title,selection:selection) {
                if let unavailableLabel = Self.unavailableRouteLabel(
                    selectedID:selection.wrappedValue,choices:model.channelInventory.choices
                ) {
                    Text(unavailableLabel).tag(selection.wrappedValue).disabled(true)
                }
                if selection.wrappedValue.isEmpty {
                    Text("Не вибрано — потрібен вибір моделі").tag("")
                }
                ForEach(primaryChoices) { choice in
                    Text("\(choice.channel.rawValue.capitalized) · \(choice.title)").tag(choice.id)
                }
            }
            .labelsHidden()
            .disabled(primaryChoices.isEmpty)
            .accessibilityIdentifier(title == "Швидке письмо · Fn" ? "assistant.fastRoutePicker" : "assistant.smartRoutePicker")
            if let choice = model.channelInventory.choices.first(where:{$0.id == selection.wrappedValue}) {
                Label(choice.channel == .ollama ? "Локальний варіант" : "Онлайн · \(choice.channel.rawValue.capitalized)",
                      systemImage:choice.channel == .ollama ? "internaldrive" : "network")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !selection.wrappedValue.isEmpty {
                Text("Модель недоступна; запит не буде тихо перенаправлено.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(14)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(.quaternary,in:RoundedRectangle(cornerRadius:12,style:.continuous))
    }

    @ViewBuilder private func routeOptions(_ choice: ModelChoice, effort: Binding<String>, fast: Binding<Bool>) -> some View {
        if choice.channel == .ollama {
            Label("Локально · без витрат кредитів", systemImage:"internaldrive")
                .font(.caption).foregroundStyle(.secondary)
        } else if choice.capabilities.reasoningEfforts.isEmpty {
            Text("Reasoning: модель ще не підтверджена")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Picker("Reasoning", selection:effort) {
                Text("Авто").tag("auto")
                ForEach(choice.capabilities.reasoningEfforts, id:\.self) { Text($0.capitalized).tag($0) }
            }
        }
        if choice.capabilities.supportsFast {
            Toggle("Fast · підвищене використання кредитів", isOn:fast)
                .font(.caption)
        } else if choice.channel != .ollama {
            Text("Fast: недоступний або не підтверджений для цієї моделі")
                .font(.caption).foregroundStyle(.secondary)
        }
        if choice.channel == .claude, choice.effectiveModel == nil {
            Button(model.isProbingClaude ? "Перевіряю Claude…" : "Перевірити можливості Claude") {
                Task { await model.probeClaude(alias: choice.model) }
            }
            .disabled(model.isProbingClaude)
            Text("Перевірка робить один синтетичний запит у стандартному режимі; Fast не вмикається.")
                .font(.caption2).foregroundStyle(.secondary)
            if let status = model.claudeProbeStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

struct AssistantEditor:NSViewRepresentable {
    @ObservedObject var session:AssistantSession
    func makeNSView(context:Context)->NSScrollView {
        let scroll=NSScrollView(); scroll.hasVerticalScroller=true; scroll.borderType = .noBorder
        let editor=AssistantTextView(); editor.session=session; editor.delegate=editor
        editor.isRichText=false; editor.isAutomaticQuoteSubstitutionEnabled=false
        editor.font = .systemFont(ofSize:15); editor.textColor = .labelColor
        editor.backgroundColor = .textBackgroundColor; editor.textContainerInset=NSSize(width:12,height:12)
        editor.minSize=NSSize(width:0,height:170); editor.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable=true; editor.isHorizontallyResizable=false; editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView=true; editor.string=session.text
        editor.setAccessibilityLabel("Редактор локального помічника")
        scroll.documentView=editor; session.editor=editor; return scroll
    }
    func updateNSView(_ view:NSScrollView,context:Context) { (view.documentView as? AssistantTextView)?.needsDisplay=true }
}

final class AssistantTextView:NSTextView,NSTextViewDelegate {
    weak var session:AssistantSession?
    private var gesture=AssistantShortcutGesture()
    var shortcutBinding: () -> AssistantShortcut = { AssistantShortcut.load() }
    var recordingBusy: () -> Bool = { TinyVoiceActivity.isRecording() }
    private var timer:Task<Void,Never>?
    public private(set) var isGesturePending:Bool = false {
        didSet { if oldValue != isGesturePending { needsDisplay = true } }
    }
    func textDidChange(_ notification:Notification) { session?.text=string; session?.edited() }
    func textViewDidChangeSelection(_ notification:Notification) { cancelGesture(); session?.cancel() }
    override func resignFirstResponder()->Bool { cancelGesture(); session?.stop(); return super.resignFirstResponder() }
    override func keyDown(with event:NSEvent) {
        if handleShortcut(with:event) { return }
        cancelGesture()
        if !hasMarkedText(), event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            if event.keyCode == 53 { session?.stop(); return }
            if event.keyCode == 48, session?.suggestion.isEmpty == false { session?.accept(all:event.modifierFlags.contains(.shift)); return }
        }
        super.keyDown(with:event)
    }
    func cancelGesture() {
        gesture.cancel()
        timer?.cancel()
        timer = nil
        if isGesturePending { isGesturePending = false }
    }
    override func flagsChanged(with event:NSEvent) {
        if !handleShortcut(with:event) { super.flagsChanged(with:event) }
    }
    override func keyUp(with event:NSEvent) {
        if !handleShortcut(with:event) { super.keyUp(with:event) }
    }
    func handleShortcut(with event:NSEvent) -> Bool {
        let binding = shortcutBinding()
        guard Int64(event.keyCode) == binding.keyCode else { return false }
        guard !hasMarkedText(), !binding.conflictsWithTinyVoice(), !recordingBusy() else { cancelGesture(); return false }
        let type:CGEventType = event.type == .flagsChanged ? .flagsChanged : (event.type == .keyUp ? .keyUp : .keyDown)
        guard let observed = gesture.observe(type:type,keyCode:Int64(event.keyCode),flags:CGEventFlags(rawValue:UInt64(event.modifierFlags.rawValue)),at:event.timestamp,binding:binding) else { return false }
        switch observed {
        case .rejected: cancelGesture()
        case .pressed: isGesturePending = true
        case .released(let action):
            if let action {
                cancelGesture()
                session?.request(action)
            } else {
                timer?.cancel()
                timer=Task { @MainActor [weak self] in
                    try? await Task.sleep(for:.milliseconds(360))
                    guard !Task.isCancelled, let self else { return }
                    if let action=self.gesture.flush(at:ProcessInfo.processInfo.systemUptime) {
                        self.isGesturePending = false
                        self.session?.request(action)
                    } else {
                        self.isGesturePending = false
                    }
                }
            }
        }
        return true
    }
    override func draw(_ dirtyRect:NSRect) {
        super.draw(dirtyRect)
        guard let window, selectedRange().length == 0, !hasMarkedText() else { return }

        // 1. Draw inline ghost suggestion
        if let session, !session.suggestion.isEmpty {
            let screen=firstRect(forCharacterRange:selectedRange(),actualRange:nil)
            if screen.width > 0 || screen.height > 0 {
                let rect=convert(window.convertFromScreen(screen),from:nil)
                let remaining=(string as NSString).substring(from:min(selectedRange().location,(string as NSString).length))
                let y=remaining.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? rect.minY : rect.maxY+3
                let area=NSRect(x:rect.minX+2,y:y,width:max(30,bounds.width-rect.minX-16),height:max(20,bounds.height-y-8))
                let attributes:[NSAttributedString.Key:Any]=[.font:font ?? NSFont.systemFont(ofSize:15),.foregroundColor:NSColor.secondaryLabelColor]
                (session.suggestion as NSString).draw(with:area,options:[.usesLineFragmentOrigin,.truncatesLastVisibleLine],attributes:attributes)
            }
        }

        // 2. Draw gesture feedback indicator when Fn is pending
        if isGesturePending {
            let screen=firstRect(forCharacterRange:selectedRange(),actualRange:nil)
            if screen.width > 0 || screen.height > 0 {
                let rect=convert(window.convertFromScreen(screen),from:nil)
                let badgeText = " [Fn…]"
                let badgeFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
                let badgeAttributes: [NSAttributedString.Key: Any] = [
                    .font: badgeFont,
                    .foregroundColor: NSColor.systemBlue
                ]
                let badgeArea = NSRect(
                    x: rect.minX + 2,
                    y: rect.minY - 2,
                    width: 60,
                    height: 16
                )
                (badgeText as NSString).draw(
                    with: badgeArea,
                    options: [.usesLineFragmentOrigin],
                    attributes: badgeAttributes
                )
            }
        }
    }
}
