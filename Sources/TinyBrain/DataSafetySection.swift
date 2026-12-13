import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI
import TinyBrainCore

struct DataSafetySection: View {
    enum PermissionSetupStep: Equatable {
        case accessibility, screen, complete
    }

    static func nextPermissionStep(accessibility: Bool, screen: Bool) -> PermissionSetupStep {
        if !accessibility { return .accessibility }
        if !screen { return .screen }
        return .complete
    }

    @EnvironmentObject private var model: BrainModel
    @State private var observationStats: ObservationStoreStats?
    @State private var observationStatsError: String?
    @State private var showingLegacyClearConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Дані та відновлення", systemImage: "externaldrive.badge.checkmark")
                .font(.title3.weight(.semibold))

            Text("Резервна копія tinyBrain містить робочу базу, власні нотатки, словник, підсумки, налаштування й чернетки. Зовнішні аудіофайли, база tinyVoice, системні дозволи macOS і окреме зашифроване сховище екранних спостережень не копіюються.")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Label("Безпечне відновлення: завжди створюється окрема цільова папка; активна база не перезаписується.", systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("Контроль цілісності: пошкоджені або модифіковані архіви відхиляються до запису даних.", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button("Створити копію…", systemImage: "archivebox") {
                    model.chooseArchiveDestination()
                }
                Button("Відновити окрему копію…", systemImage: "arrow.counterclockwise") {
                    model.chooseArchiveToRestore()
                }
            }
            .disabled(model.isArchiving)

            if model.isArchiving {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Обробка архіву триває у фоновому потоці без блокування інтерфейсу…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(model.archiveStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if let url = model.lastArchiveURL {
                Button("Показати папку", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }

            if let obsError = model.observationStoreError {
                Divider().padding(.vertical, 4)
                Label(obsError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if model.observationStore != nil {
                Divider().padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 4) {
                    Label("Старе сховище спостережень (observations.sqlite): нові записи сюди більше не додаються", systemImage: "internaldrive")
                        .font(.caption.weight(.semibold))
                    if let stats = observationStats {
                        Text("Збережено спостережень: \(stats.totalObservations) · Забутих записів: \(stats.forgottenObservations)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if stats.totalObservations > 0 {
                            Button("Видалити старі незашифровані спостереження…", role: .destructive) {
                                showingLegacyClearConfirmation = true
                            }
                        }
                    } else if let statsErr = observationStatsError {
                        Text("Помилка зчитування статистики: \(statsErr)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text("Це сховище з попередніх версій не переноситься й не видаляється автоматично. Нові екранні записи — в окремому зашифрованому сховищі; зображення не зберігаються.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let status = model.legacyObservationCleanupStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .task {
                    refreshObservationStats()
                }
            }
        }
        .confirmationDialog("Видалити старі незашифровані спостереження?", isPresented: $showingLegacyClearConfirmation) {
            Button("Видалити старі записи", role: .destructive) {
                Task { await model.clearLegacyObservations(); refreshObservationStats() }
            }
        } message: {
            Text("Буде логічно видалено старі спостереження та їхні похідні записи. Це не гарантує фізичного перезапису блоків SSD. Нова зашифрована пам’ять і нотатки tinyVoice не зачіпаються.")
        }
    }

    private func refreshObservationStats() {
        guard let obsStore = model.observationStore else { return }
        do {
            self.observationStats = try obsStore.stats()
            self.observationStatsError = nil
        } catch {
            self.observationStats = nil
            self.observationStatsError = error.localizedDescription
        }
    }
}

/// One permission flow, reused by suggestions and screen memory. Reading status never prompts.
struct AssistantPermissionsView: View {
    @EnvironmentObject private var model: BrainModel
    @State private var accessibilityGranted = false
    @State private var screenGranted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                permission("Доступ до текстового поля", granted: accessibilityGranted)
                Spacer()
                permission("Запис екрана / OCR", granted: screenGranted)
            }
            .font(.caption)
            HStack {
                Button(accessibilityGranted && screenGranted ? "Перевірити доступи" : "Надати відсутній доступ…", systemImage: "lock.shield") {
                    refresh()
                    switch DataSafetySection.nextPermissionStep(accessibility: accessibilityGranted, screen: screenGranted) {
                    case .accessibility: model.autocomplete.requestPermission()
                    case .screen: model.screenMemory.requestScreenPermission()
                    case .complete: break
                    }
                }
                if !accessibilityGranted {
                    Button("tinyBrain у Finder", systemImage: "folder") {
                        model.autocomplete.revealAppForPermission()
                    }
                }
            }
            if !accessibilityGranted || !screenGranted {
                Text("macOS підтверджує ці доступи окремо. Якщо tinyBrain немає у списку, додайте саме застосунок із Finder через «+». Після повернення стан оновиться; для наступного дозволу натисніть ще раз.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func permission(_ title: String, granted: Bool) -> some View {
        Label("\(title): \(granted ? "надано" : "немає")", systemImage: granted ? "checkmark.circle" : "lock")
            .foregroundStyle(granted ? Color.secondary : Color.orange)
    }

    private func refresh() {
        accessibilityGranted = AXIsProcessTrusted()
        screenGranted = CGPreflightScreenCaptureAccess()
    }
}
