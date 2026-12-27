import SwiftUI
import UIKit

@MainActor
struct Artwork: View {
    let url: URL?
    let size: CGFloat
    @State private var image: UIImage?
    @State private var imageURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            LinearGradient(colors: [.red.opacity(0.3), .indigo.opacity(0.5)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "waveform").foregroundStyle(.white.opacity(0.7))
            if let image = image, imageURL == url { Image(uiImage: image).resizable().scaledToFill().transition(.opacity) }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.18)).accessibilityHidden(true)
            .task(id: url) {
                guard let url = url else { image = nil; imageURL = nil; return }
                if let cached = ArtworkImages.cached(url) { image = cached; imageURL = url; return }
                let loaded = await ArtworkImages.load(url)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { image = loaded; imageURL = url }
            }
    }
}

@MainActor
struct AccountView: View {
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var preferences: AudioPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var checking = false
    @State private var diagnostics: String?
    @State private var showEqualizer = false
    @State private var copiedPlaybackReport = false
    @AppStorage("hapticFeedback") private var haptics = true
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(library.connected ? "Аккаунт подключён" : "Подключи «Мне нравится»")
                    SecureField("Токен доступа", text: $token).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(library.syncing ? "Загружаем коллекцию…" : "Подключить и загрузить") {
                        Task { await library.sync(token: token); if library.connected { token = "" } }
                    }.disabled(library.syncing || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Link("Как получить токен", destination: URL(string: "https://github.com/MarshalX/yandex-music-api/blob/main/docs/source/token.md")!)
                    if library.connected { Button("Отключить аккаунт", role: .destructive) { player.stop(); library.disconnect() } }
                } header: {
                    Text("Яндекс Музыка")
                } footer: {
                    Text("Токен хранится в Связке ключей этого iPhone и передаётся только API Яндекс Музыки. Для оригинальных треков нужна действующая подписка. Пароль вводится только у Яндекса.")
                }
                Section("Воспроизведение") {
                    Button { showEqualizer = true } label: { Label("Эквалайзер", systemImage: "slider.vertical.3") }
                    Toggle("Продолжать музыку волной", isOn: $player.autoContinue)
                    LabeledContent("Плавный переход", value: player.crossfadeSeconds == 0 ? "Выключен" : "\(Int(player.crossfadeSeconds)) сек.")
                    Slider(value: $player.crossfadeSeconds, in: 0...8, step: 1).accessibilityLabel("Длительность плавного перехода")
                    Text("Начало следующего трека загружается заранее. Переход начнётся, когда второй плеер готов; при медленной сети может потребоваться загрузка.").font(.footnote).foregroundStyle(.secondary)
                    Toggle("Тактильный отклик", isOn: $haptics)
                }
                Section {
                    Picker("Прослушивание", selection: $preferences.streaming) { ForEach(AudioQualityMode.allCases) { mode in Text(mode.title).tag(mode) } }
                        .onChange(of: preferences.streaming) { _ in player.qualityChanged(reloadCurrent: true) }
                    Picker("Новые загрузки", selection: $preferences.downloads) { ForEach(AudioQualityMode.allCases) { mode in Text(mode.title).tag(mode) } }
                    Text("Запрашиваемое качество: \(preferences.effectiveStreaming.title)").font(.footnote).foregroundStyle(.secondary)
                } header: { Text("Качество звука") } footer: {
                    Text("Авто выбирает экономию в мобильной сети и при ограничении трафика, высокое — в обычной Wi-Fi сети. Сохранённые треки остаются в качестве загрузки; для смены скачай их заново. Файлы замен играют в исходном качестве. Доступные варианты определяет Яндекс.")
                }
                Section("База замен") {
                    LabeledContent("Аудиозамен", value: "\(library.catalog.count)")
                    if let date = library.updated { LabeledContent("Обновлена") { Text(date, style: .relative) } }
                    Button("Обновить сейчас") { Task { await library.refresh() } }.disabled(library.loading)
                    Text("Проверка каждые 10 минут, пока приложение открыто, и после возвращения в него. Сохраняется последняя успешная база; для аудио нужен интернет.").font(.footnote).foregroundStyle(.secondary)
                    if let notice = library.catalogNotice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Button(checking ? "Проверяем подключение…" : "Проверить подключение и аудио") {
                        checking = true
                        Task { diagnostics = await ConnectionDiagnostics.run(preferences: preferences); checking = false }
                    }.disabled(checking || !library.connected)
                    if let diagnostics = diagnostics {
                        Text(diagnostics).font(.caption.monospaced()).textSelection(.enabled)
                        Button("Скопировать результат") { UIPasteboard.general.string = diagnostics }
                    }
                } header: { Text("Проверка подключения") } footer: {
                    Text("Проверяет API и доступность одного аудиофайла без воспроизведения. Результат не содержит токен, адрес аккаунта или подписанные ссылки.")
                }
                Section {
                    Button(copiedPlaybackReport ? "Журнал звука скопирован" : "Скопировать журнал звука") {
                        UIPasteboard.general.string = player.playbackDiagnostics()
                        copiedPlaybackReport = true
                    }
                } header: { Text("Проверка воспроизведения") } footer: {
                    Text("Если звук прервался, скопируй журнал сразу после сбоя. Он содержит только события воспроизведения и тип подключения наушников, без токена и названий песен. Журнал хранится в памяти до закрытия приложения.")
                }
                Section { Text("F_ckCensor iOS \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") · предварительная версия\nПерсональная волна и каталог Яндекс Музыки с автоматическим выбором аудиозамен.").font(.footnote).foregroundStyle(.secondary) }
            }.navigationTitle("Подключение").toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
                .sheet(isPresented: $showEqualizer) { EqualizerView() }
        }
    }
}
