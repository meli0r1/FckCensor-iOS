import SwiftUI

@MainActor
private enum ReplacementReports {
    private static let client = ModerationClient()
    private static let receiptsKey = "moderationReportReceipts"
    static func wasSubmitted(_ proposal: ReplacementProposal) -> Bool {
        UserDefaults.standard.dictionary(forKey: receiptsKey)?[proposal.receiptKey] as? String == proposal.receiptValue
    }
    static func submit(_ proposal: ReplacementProposal, comment: String, source: String) async throws -> ProposalDelivery {
        if wasSubmitted(proposal) { return .alreadyReceived }
        let defaults = UserDefaults.standard
        let clientKey = "moderationClientID"
        let clientID = defaults.string(forKey: clientKey) ?? UUID().uuidString.lowercased()
        defaults.set(clientID, forKey: clientKey)
        let report = try proposal.payload(comment: comment, source: source, clientID: clientID)
        let result = try await client.send(report)
        var receipts = defaults.dictionary(forKey: receiptsKey) as? [String: String] ?? [:]
        receipts[proposal.receiptKey] = proposal.receiptValue
        defaults.set(receipts, forKey: receiptsKey)
        return result
    }
}

@MainActor
struct ReplacementReportView: View {
    let proposal: ReplacementProposal
    @Environment(\.dismiss) private var dismiss
    @State private var comment = ""
    @State private var source = ""
    @State private var sending = false
    @State private var previouslySent = false
    @State private var delivery: ProposalDelivery?
    @State private var error: String?
    private var complete: Bool { previouslySent || delivery != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(proposal.title).font(.headline)
                    Text(proposal.artist).foregroundStyle(.secondary)
                    if proposal.replacementURL != nil {
                        Label("Для трека уже есть замена", systemImage: "sparkles").font(.footnote).foregroundStyle(.red)
                    }
                }
                if complete {
                    Section {
                        Label(previouslySent || delivery == .alreadyReceived ? "Уже отправлено" : "Предложение отправлено", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(previouslySent || delivery == .alreadyReceived
                            ? "Об этом треке уже сообщали с этого устройства."
                            : "Модераторы проверят предложение. Если замену добавят в базу, плеер получит её при обновлении.")
                    }
                } else {
                    Section {
                        TextEditor(text: $comment).frame(minHeight: 110)
                        Text("\(comment.count)/500").font(.caption).foregroundStyle(.secondary)
                    } header: { Text("Где цензура? Необязательно") } footer: {
                        Text(proposal.replacementURL == nil
                            ? "Например: 0:45 запикано слово, 1:30 вырезан куплет."
                            : "Если в текущей замене тоже есть цензура или нужна другая версия, укажи момент и причину.")
                    }
                    Section {
                        TextField("https://…", text: $source).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } header: { Text("Версия без цензуры — ссылка") } footer: {
                        Text("Необязательно. Подойдёт страница с треком или прямая ссылка на аудио, например YouTube или VK.")
                    }
                    if let error = error { Section { Text(error).foregroundStyle(.red) } }
                    Section {
                        Button {
                            sending = true; error = nil
                            Task {
                                defer { sending = false }
                                do { delivery = try await ReplacementReports.submit(proposal, comment: comment, source: source) }
                                catch { self.error = error.localizedDescription }
                            }
                        } label: {
                            HStack { if sending { ProgressView() }; Text(sending ? "Отправляем…" : "Отправить модераторам") }
                        }.disabled(sending)
                    } footer: {
                        Text("Будут отправлены название трека, исполнитель, комментарий и ссылка. Токен Яндекса не передаётся.")
                    }
                }
            }.disabled(sending)
                .navigationTitle("Предложить замену").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(complete ? "Готово" : "Отмена") { dismiss() }.disabled(sending) } }
        }.interactiveDismissDisabled(sending)
            .onAppear { previouslySent = ReplacementReports.wasSubmitted(proposal) }
            .onChange(of: comment) { value in if value.count > 500 { comment = String(value.prefix(500)) } }
    }
}
