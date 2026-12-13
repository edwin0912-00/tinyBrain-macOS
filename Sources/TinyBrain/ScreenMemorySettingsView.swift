import SwiftUI
import TinyBrainCore

struct ScreenMemorySettingsView: View {
    @EnvironmentObject private var model: BrainModel
    @ObservedObject var controller: ScreenMemoryController
    @State private var recent: [ScreenObservation] = []
    @State private var promoted: [ScreenObservation] = []
    @State private var showingRecent = false
    @State private var showingKnowledge = false
    @State private var showingClearConfirmation = false
    @State private var showingClearKnowledgeConfirmation = false

    var body: some View {
        ConnectionSection(title: "Екранна пам’ять", symbol: "eye") {
            Toggle("Автоматично збирати контекст активного вікна", isOn: Binding(
                get: { controller.enabled },
                set: { model.setContinuousCaptureEnabled($0) }
            ))
            HStack(spacing: 14) {
                Label("Локально й зашифровано", systemImage: "lock.shield")
                Label("24 год", systemImage: "clock")
                Label("До 100 МіБ", systemImage: "internaldrive")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            Text("Лише дозволене активне вікно. Зображення не зберігаються; вимкнення збору не видаляє вже збережені дані.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Label(controller.status, systemImage: controller.isCapturing ? "circle.fill" : "pause.circle")
                .font(.callout.weight(.medium))
                .foregroundStyle(controller.isCapturing ? Color.green : controller.enabled ? Color.orange : Color.secondary)
                .accessibilityLabel("Стан екранної пам’яті: \(controller.status)")

            if let error = model.encryptedVaultError {
                Label(error, systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let stats = model.encryptedVaultStats {
                HStack(spacing: 16) {
                    Label("\(stats.count) спостережень", systemImage: "text.alignleft")
                    Label(ByteCountFormatter.string(fromByteCount: Int64(stats.bytes), countStyle: .file), systemImage: "internaldrive")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let stats = model.encryptedKnowledgeStats {
                Label("\(stats.count) спостережень у довгій зашифрованій пам’яті", systemImage: "brain")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.encryptedKnowledgeError {
                Label(error, systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption).foregroundStyle(.red)
            }
            if let last = controller.lastObservation {
                Text("Останнє: \(last.appName) · \(last.observedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            AssistantPermissionsView()
            HStack {
                Button("Оновити стан") {
                    _ = model.openEncryptedVault()
                    controller.refreshPermissionStatus()
                }
                if let last = controller.lastObservation {
                    Button("Виключити \(last.appName)") {
                        if !controller.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(last.bundleID) == .orderedSame }) {
                            controller.excludedBundleIDs.append(last.bundleID)
                        }
                    }
                }
            }
            HStack {
                Button("Сирі записи…") {
                    recent = model.recentEncryptedObservations()
                    showingRecent = true
                }
                Button("Знання з екрана…") {
                    promoted = model.recentEncryptedKnowledge()
                    showingKnowledge = true
                }
            }
            DisclosureGroup("Видалення екранних даних") {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Видалити сирі записи…", role: .destructive) {
                        showingClearConfirmation = true
                    }
                    .disabled((model.encryptedVaultStats?.count ?? 0) == 0)
                    Button("Видалити довгу екранну пам’ять…", role: .destructive) {
                        showingClearKnowledgeConfirmation = true
                    }
                    .disabled((model.encryptedKnowledgeStats?.count ?? 0) == 0)
                }
                .padding(.top, 8)
            }
            Text("Той самий список дозволених програм, що й для підказок. OCR використовується, коли Accessibility не дає тексту. Буквальні спостереження автоматично переходять в окрему зашифровану пам’ять із позначкою «не затверджене рішення»; це не модельні висновки. Вимкнення збору не видаляє збережені дані.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear {
            _ = model.openEncryptedVault()
            _ = model.openEncryptedKnowledgeVault()
        }
        .confirmationDialog("Видалити сирі спостереження за 24 години?", isPresented: $showingClearConfirmation) {
            Button("Видалити всі", role: .destructive) {
                model.clearEncryptedObservations()
                recent = []
            }
        } message: {
            Text("Збір буде призупинено. Довга зашифрована пам’ять, старе сховище та нотатки tinyVoice залишаться; для довгої пам’яті є окрема дія.")
        }
        .confirmationDialog("Видалити всю довгу екранну пам’ять?", isPresented: $showingClearKnowledgeConfirmation) {
            Button("Видалити довгу пам’ять", role: .destructive) {
                model.clearEncryptedKnowledge()
                promoted = []
            }
        } message: {
            Text("Автоматичний збір буде вимкнено. Сирі спостереження за 24 години, інші нотатки tinyBrain і tinyVoice не видаляються.")
        }
        .sheet(isPresented: $showingRecent) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Екранна пам’ять").font(.title2.bold())
                Text("Локальні спостереження. Сирий текст автоматично зникає за строком зберігання або після видалення.")
                    .font(.caption).foregroundStyle(.secondary)
                List {
                    ForEach(recent, id: \.id) { observation in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(observation.appName).font(.headline)
                                Spacer()
                                Text(observation.observedAt.formatted()).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(observation.windowTitle).font(.caption).foregroundStyle(.secondary)
                            Text(observation.text).lineLimit(5).textSelection(.enabled)
                            Button("Забути й призупинити збір", role: .destructive) {
                                model.forgetEncryptedObservation(id: observation.id)
                                recent.removeAll { $0.id == observation.id }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 5)
                    }
                }
                Button("Готово") { showingRecent = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(width: 660, height: 500)
        }
        .sheet(isPresented: $showingKnowledge) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Знання з екрана").font(.title2.bold())
                Text("Зашифровано на диску. Це буквальні спостереження, не схвалені рішення; джерело й спосіб зчитування збережено в кожному записі.")
                    .font(.caption).foregroundStyle(.secondary)
                List {
                    ForEach(promoted, id: \.id) { observation in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(observation.windowTitle).font(.headline)
                            Text("\(observation.appName) · \(observation.observedAt.formatted()) · \(observation.method.rawValue.uppercased())")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(observation.text).lineLimit(6).textSelection(.enabled)
                            HStack {
                                Button("Видалити це джерело", role: .destructive) {
                                    model.forgetEncryptedKnowledge(id: observation.id)
                                    promoted.removeAll { $0.id == observation.id }
                                }
                                Button("Видалити й виключити \(observation.appName)", role: .destructive) {
                                    model.forgetEncryptedKnowledge(bundleID: observation.bundleID)
                                    promoted.removeAll { $0.bundleID == observation.bundleID }
                                }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 5)
                    }
                }
                Button("Готово") { showingKnowledge = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(width: 660, height: 500)
        }
    }
}
