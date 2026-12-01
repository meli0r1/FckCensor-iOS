import SwiftUI

@MainActor
struct EqualizerView: View {
    var trackID: String? = nil
    var trackTitle: String? = nil
    @EnvironmentObject private var equalizer: EqualizerModel
    @EnvironmentObject private var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var selectedBand: UUID?
    @State private var frequencyText = ""
    @State private var frequencyDraftBand: UUID?
    @FocusState private var frequencyFocused: Bool

    private var profile: EQTrackProfile { trackID.map { equalizer.profile(for: $0) } ?? EQTrackProfile() }
    private var selected: EQBand? { profile.bands.first { $0.id == selectedBand } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if trackID != nil {
                        Text(trackTitle ?? "Текущий трек").font(.headline).lineLimit(2)
                        Picker("Эквалайзер", selection: $mode) {
                            Text("Общий").tag(0)
                            Text("Этот трек").tag(1)
                        }.pickerStyle(.segmented)
                    }
                    if let notice = player.equalizerNotice {
                        Label(notice, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
                    }
                    if mode == 0 { globalControls }
                    else if let trackID = trackID { trackControls(trackID) }
                }.padding(20)
            }.background(Color.black)
                .navigationTitle("Эквалайзер").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { applyFrequency(); dismiss() } }
                    ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Готово") { frequencyFocused = false } }
                }
        }.tint(.red)
            .task(id: trackID) { mode = trackID == nil ? 0 : 1; selectedBand = profile.bands.first?.id; syncFrequency() }
            .onChange(of: profile.bands.map(\.id)) { ids in
                if let selectedBand = selectedBand, ids.contains(selectedBand) { return }
                selectedBand = ids.first
            }
            .onChange(of: selectedBand) { _ in applyFrequency(); frequencyFocused = false; syncFrequency() }
            .onChange(of: selected?.frequency) { _ in if !frequencyFocused { syncFrequency() } }
            .onChange(of: frequencyFocused) { focused in
                if focused { frequencyDraftBand = selectedBand; syncFrequency() }
                else { applyFrequency(); syncFrequency() }
            }
            .onChange(of: mode) { _ in applyFrequency(); frequencyFocused = false }
            .onDisappear { applyFrequency() }
    }

    private var globalControls: some View {
        VStack(alignment: .leading, spacing: 20) {
            Toggle("Общий эквалайзер", isOn: Binding(get: { equalizer.settings.globalEnabled }, set: { equalizer.setGlobalEnabled($0) }))
                .font(.headline)
            Text("Эти настройки действуют на все песни. Изменения слышны во время воспроизведения.")
                .font(.footnote).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(EQPreset.allCases) { preset in
                        Button(preset.title) { AppFeedback.tap(); equalizer.setPreset(preset) }.buttonStyle(.bordered)
                    }
                }
            }
            HStack(spacing: 0) {
                ForEach(Array(EqualizerSettings.frequencies.enumerated()), id: \.offset) { index, frequency in
                    VStack(spacing: 10) {
                        Text(String(format: "%+.1f", equalizer.settings.globalGains[index])).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.65)
                        Slider(value: Binding(get: { equalizer.settings.globalGains[index] }, set: { equalizer.setGlobalGain($0, at: index) }), in: -12...12)
                            .frame(width: 170, height: 28).rotationEffect(.degrees(-90)).frame(width: 28, height: 170)
                            .accessibilityLabel("\(EQText.frequency(frequency)), усиление")
                            .accessibilityValue("\(String(format: "%.1f", equalizer.settings.globalGains[index])) децибел")
                        Text(EQText.shortFrequency(frequency)).font(.caption.monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }.frame(maxWidth: .infinity)
                }
            }.padding(.horizontal, 4).padding(.vertical, 12)
                .padding(10).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
            HStack {
                Text("−12 дБ … +12 дБ").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Сбросить") { equalizer.resetGlobal() }.buttonStyle(.bordered)
            }
            Text("При усилении частот плеер автоматически оставляет запас громкости, чтобы уменьшить перегрузку звука.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func trackControls(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Toggle("Настройки этого трека", isOn: Binding(get: { profile.enabled }, set: { equalizer.setTrackEnabled($0, trackID: id) })).font(.headline)
            Text("Сохраняются только для этой песни и добавляются к общему эквалайзеру. Версии оригинала и замены используют один профиль.")
                .font(.footnote).foregroundStyle(.secondary)
            ParametricEQGraph(bands: profile.bands, enabled: profile.enabled, selected: selectedBand,
                select: { selectedBand = $0 },
                edit: { bandID, frequency, gain in equalizer.updateBand(bandID, trackID: id) { $0.frequency = frequency; $0.gain = gain } },
                add: { frequency, gain in selectedBand = equalizer.addBand(trackID: id, frequency: frequency, gain: gain) })
                .frame(height: 270)
            HStack {
                Text("\(profile.bands.count) из 8 полос").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { AppFeedback.tap(); selectedBand = equalizer.addBand(trackID: id) } label: { Label("Полоса", systemImage: "plus") }
                    .buttonStyle(.bordered).disabled(profile.bands.count >= 8)
            }
            Text("Перетаскивай точки: влево и вправо — частота, вверх и вниз — усиление. Два касания графика добавляют полосу.")
                .font(.caption).foregroundStyle(.secondary)
            if !profile.bands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 9) {
                        ForEach(Array(profile.bands.enumerated()), id: \.element.id) { index, band in
                            Button { selectedBand = band.id } label: {
                                Text("\(index + 1)").font(.subheadline.bold()).frame(width: 36, height: 36)
                                    .background(EQText.color(index).opacity(selectedBand == band.id ? 0.9 : 0.22), in: Circle())
                            }.buttonStyle(.plain).accessibilityLabel("Выбрать полосу \(index + 1)")
                        }
                    }
                }
            }
            if let band = selected { bandControls(band, trackID: id) }
            Button("Сбросить настройки этой песни", role: .destructive) { equalizer.resetTrack(id); selectedBand = nil }
                .buttonStyle(.bordered).disabled(profile.bands.isEmpty && !profile.enabled)
        }
    }

    private func bandControls(_ band: EQBand, trackID: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Фильтр", selection: Binding(get: { band.type }, set: { value in equalizer.updateBand(band.id, trackID: trackID) { $0.type = value } })) {
                    ForEach(EQFilterType.allCases) { type in Text(type.title).tag(type) }
                }.pickerStyle(.menu)
                Spacer()
                Button(role: .destructive) { equalizer.removeBand(band.id, trackID: trackID) } label: { Image(systemName: "trash").padding(8) }
                    .accessibilityLabel("Удалить выбранную полосу")
            }
            VStack(spacing: 8) {
                HStack {
                    Text("Частота"); Spacer()
                    TextField("Гц", text: $frequencyText)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 110).focused($frequencyFocused)
                        .accessibilityLabel("Частота выбранной полосы, герц")
                        .onSubmit { applyFrequency(); frequencyFocused = false }
                    Text("Гц").foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { log10(band.frequency) }, set: { newValue in equalizer.updateBand(band.id, trackID: trackID) { $0.frequency = pow(10, newValue) } }), in: log10(20)...log10(20000))
                    .accessibilityLabel("Частота выбранной полосы")
            }
            if band.type.usesGain { parameter("Усиление", value: value(band.id, trackID, \.gain), range: -12...12, unit: "дБ") }
            parameter("Ширина Q", value: value(band.id, trackID, \.q), range: 0.1...12, unit: "", decimals: 2)
            if band.type == .bell {
                Toggle("Динамическое подавление", isOn: Binding(get: { band.dynamic }, set: { flag in equalizer.updateBand(band.id, trackID: trackID) { $0.dynamic = flag } }))
                if band.dynamic {
                    Text("Ослабляет выбранную область, когда её уровень выше порога. Тихие фрагменты сохраняют обычную эквализацию.")
                        .font(.caption).foregroundStyle(.secondary)
                    parameter("Порог", value: value(band.id, trackID, \.threshold), range: -60...0, unit: "дБ")
                    parameter("Соотношение", value: value(band.id, trackID, \.ratio), range: 1...12, unit: ": 1")
                    parameter("Атака", value: value(band.id, trackID, \.attack), range: 1...200, unit: "мс", decimals: 0)
                    parameter("Восстановление", value: value(band.id, trackID, \.release), range: 20...2000, unit: "мс", decimals: 0)
                }
            }
        }.padding(16).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
    }

    private func value(_ bandID: UUID, _ trackID: String, _ keyPath: WritableKeyPath<EQBand, Double>) -> Binding<Double> {
        Binding(get: { equalizer.profile(for: trackID).bands.first { $0.id == bandID }?[keyPath: keyPath] ?? EQBand()[keyPath: keyPath] },
                set: { value in equalizer.updateBand(bandID, trackID: trackID) { $0[keyPath: keyPath] = value } })
    }
    private func syncFrequency() {
        if let frequency = selected?.frequency {
            frequencyText = frequency.rounded() == frequency ? String(format: "%.0f", frequency) : String(format: "%.1f", frequency)
        } else { frequencyText = "" }
    }
    private func applyFrequency() {
        guard let id = trackID, let band = frequencyDraftBand else { return }
        frequencyDraftBand = nil
        let value = Double(frequencyText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
        if let value = value, value.isFinite { equalizer.updateBand(band, trackID: id) { $0.frequency = value } }
    }
    private func parameter(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String, decimals: Int = 1) -> some View {
        VStack(spacing: 8) {
            HStack { Text(title); Spacer(); Text(String(format: "%.*f", decimals, value.wrappedValue) + " " + unit).foregroundStyle(.secondary).monospacedDigit() }
            Slider(value: value, in: range).accessibilityLabel(title)
        }
    }
}

private enum EQText {
    static let colors: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink]
    static func color(_ index: Int) -> Color { colors[index % colors.count] }
    static func shortFrequency(_ hz: Double) -> String { hz >= 1000 ? String(format: "%gк", hz / 1000) : String(format: "%g", hz) }
    static func frequency(_ hz: Double) -> String { hz >= 1000 ? String(format: "%g килогерц", hz / 1000) : String(format: "%g герц", hz) }
}

@MainActor
private struct ParametricEQGraph: View {
    let bands: [EQBand]
    let enabled: Bool
    let selected: UUID?
    let select: (UUID) -> Void
    let edit: (UUID, Double, Double) -> Void
    let add: (Double, Double) -> Void
    private struct DragOrigin { let id: UUID; let frequency: Double; let gain: Double }
    @State private var origin: DragOrigin?
    private let inset: CGFloat = 15

    var body: some View {
        GeometryReader { geometry in
            let size = CGSize(width: max(1, geometry.size.width - 2 * inset), height: max(1, geometry.size.height - 30))
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 18).fill(.white.opacity(0.045))
                Canvas { context, canvasSize in
                    for gain in [-12.0, -6, 0, 6, 12] {
                        let y = point(frequency: 20, gain: gain, size: size).y
                        var line = Path(); line.move(to: CGPoint(x: inset, y: y)); line.addLine(to: CGPoint(x: size.width + inset, y: y))
                        context.stroke(line, with: .color(.white.opacity(gain == 0 ? 0.25 : 0.07)), lineWidth: 1)
                    }
                    for frequency in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
                        let x = point(frequency: frequency, gain: 0, size: size).x
                        var line = Path(); line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(.white.opacity(0.07)), lineWidth: 1)
                    }
                    let frequencies = ((0...180).map { 20 * pow(1000, Double($0) / 180) } + bands.map(\.frequency)).sorted()
                    for (index, band) in bands.enumerated() {
                        let path = responsePath(frequencies: frequencies, bands: [band], size: size)
                        context.stroke(path, with: .color(EQText.color(index).opacity(selected == band.id ? 0.7 : 0.3)), lineWidth: 1)
                    }
                    let combined = responsePath(frequencies: frequencies, bands: bands, size: size)
                    context.stroke(combined, with: .color(.white.opacity(enabled ? 0.95 : 0.4)), lineWidth: 2)
                    _ = canvasSize
                }.allowsHitTesting(false)
                ForEach(Array(bands.enumerated()), id: \.element.id) { index, band in
                    Text("\(index + 1)").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 18, height: 18).background(EQText.color(index), in: Circle())
                        .overlay(Circle().strokeBorder(.white, lineWidth: selected == band.id ? 2 : 0))
                        .frame(width: 44, height: 44).contentShape(Circle())
                        .position(point(frequency: band.frequency, gain: band.gain, size: size))
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            if origin?.id != band.id { origin = DragOrigin(id: band.id, frequency: band.frequency, gain: band.gain); select(band.id) }
                            guard let origin = origin else { return }
                            let initial = point(frequency: origin.frequency, gain: origin.gain, size: size)
                            let values = values(at: CGPoint(x: initial.x + drag.translation.width, y: initial.y + drag.translation.height), size: size)
                            edit(band.id, values.frequency, band.type.usesGain ? values.gain : 0)
                        }.onEnded { _ in origin = nil })
                        .accessibilityLabel("Полоса \(index + 1), \(EQText.frequency(band.frequency)), \(String(format: "%.1f", band.gain)) децибел")
                        .accessibilityAddTraits(.isButton).accessibilityAction { select(band.id) }
                }
                HStack {
                    Text("20 Гц"); Spacer(); Text("200"); Spacer(); Text("2к"); Spacer(); Text("20к")
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 12).offset(y: size.height + 8)
            }.clipShape(RoundedRectangle(cornerRadius: 18))
                .contentShape(Rectangle())
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                    guard bands.count < 8, tap.location.y <= size.height else { return }
                    let position = values(at: tap.location, size: size); add(position.frequency, position.gain)
                })
        }
    }
    private func point(frequency: Double, gain: Double, size: CGSize) -> CGPoint {
        CGPoint(x: inset + CGFloat(log10(max(20, min(20000, frequency)) / 20) / 3) * size.width,
                y: CGFloat((18 - max(-18, min(18, gain))) / 36) * size.height)
    }
    private func values(at point: CGPoint, size: CGSize) -> (frequency: Double, gain: Double) {
        let fraction = Double(max(0, min(1, (point.x - inset) / size.width)))
        return (20 * pow(1000, fraction), max(-12, min(12, 18 - Double(point.y / size.height) * 36)))
    }
    private func responsePath(frequencies: [Double], bands: [EQBand], size: CGSize) -> Path {
        var path = Path()
        for (index, frequency) in frequencies.enumerated() {
            let position = point(frequency: frequency, gain: EQResponse.decibels(at: frequency, bands: bands), size: size)
            if index == 0 { path.move(to: position) } else { path.addLine(to: position) }
        }
        return path
    }
}
