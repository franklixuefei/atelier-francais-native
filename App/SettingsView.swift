import SwiftUI
import AtelierSpeech

struct SettingsView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @State private var resetting = false
    @State private var exporting = false
    var body: some View {
        Form {
            Section(store.t("Preferences", "偏好设置")) {
                Picker(store.t("Interface language", "界面语言"), selection: binding("pref/language", store.languagePreference)) {
                    Text("System / 跟随设备").tag("system")
                    Text("English").tag("en"); Text("简体中文").tag("zh")
                }
                Picker(store.t("Appearance", "外观"), selection: binding("pref/theme", store.theme)) {
                    Text(store.t("Device", "设备")).tag("system")
                    Text(store.t("Light", "浅色")).tag("light")
                    Text(store.t("Dark", "深色")).tag("dark")
                }
                Stepper(value: binding("pref/vocabGoal", store.vocabGoal), in: 1...20) { Text(store.t("Daily vocabulary", "每日单词") + ": \(store.vocabGoal)") }
                Stepper(value: binding("pref/verbGoal", store.verbGoal), in: 1...20) { Text(store.t("Daily conjugation", "每日动词变位") + ": \(store.verbGoal)") }
                Picker(store.t("Next study day's path", "下个学习日的路径"), selection: binding("pref/path", store.pathID)) {
                    ForEach(store.availablePaths) { path in Text(path.label.text(store.language)).tag(path.id) }
                }
                Text(store.t("Today's lesson and queues stay unchanged.", "今日课程和练习队列保持不变。")).font(.footnote).foregroundStyle(.secondary)
            }
            Section(store.t("Native French pronunciation", "原生法语发音")) {
                HStack {
                    Text(store.t("Requested playback speed", "请求的朗读速度"))
                    Spacer()
                    SpeechSpeedPicker()
                }
                Text(store.t("Applies to the next Listen or Replay. Timing varies by voice; changing this does not restart current speech.", "应用于下一次朗读或重播。实际时长因声音而异；更改速度不会重新开始当前朗读。")).font(.footnote).foregroundStyle(.secondary)
                Picker(store.t("Installed voice", "已安装语音"), selection: Binding(get: {
                    store.localVoiceID
                }, set: { identifier in
                    store.setVoicePreference(identifier)
                    speech.selectVoice(identifier: identifier.isEmpty ? nil : identifier)
                })) {
                    Text(store.t("Automatic", "自动")).tag("")
                    ForEach(speech.availableVoices) { voice in
                        Text("\(voice.name) · \(voice.language) · \(String(describing: voice.quality))").tag(voice.id)
                    }
                }
                Button(store.t("Refresh installed voices", "刷新已安装语音")) { speech.refreshVoices() }
                SpeechButtons(text: "Bonjour ! Je suis prêt à apprendre le français.")
                Text(store.t("Listen and Slow appear beside words, examples, passages, model answers, dictation and verb forms. No microphone or web voice service is used.",
                             "单词、例句、文章、参考答案、听写和变位旁都有正常及慢速播放。不使用麦克风或网络语音服务。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Text(store.t("Voice identifiers are device-specific and stay local to this profile. Other preferences sync.", "语音标识因设备而异，仅在此设备的档案中保存。其他偏好可同步。")).font(.footnote).foregroundStyle(.secondary)
            }
            AccountSettingsView()
            Section(store.t("Your data", "你的数据")) {
                Button(store.t("Export this profile's study backup", "导出此档案的学习备份")) { exporting = true }
                Button(store.t("Reset study progress", "重置学习进度"), role: .destructive) { resetting = true }
                Text(store.t("Reset removes the active study history, drills, mistakes and readings from view; saved words, lookups, imported courses, companion records, grammar references and preferences remain. An epoch prevents old offline work from returning after sync.",
                             "重置会清除当前可见的学习历史、练习、错误和阅读；保留收藏、查词、课程包、伴学记录、语法参考和偏好设置。新的进度纪元会防止旧离线进度在同步后恢复。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section(store.t("Native-port limits", "原生版本限制")) {
                Text(store.t("New text-only JSON packs are supported. ZIP/audio imports, course revision replacement, browser-state migration and erase-all-data are not implemented. Companion JSON uses the native schema, not the web export schema.",
                             "支持新纯文本 JSON 课程包。尚未实现 ZIP/音频导入、课程修订替换、浏览器数据迁移及全部数据删除。伴学 JSON 使用原生格式，并非网页导出格式。"))
                    .font(.footnote)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(store.t("Settings", "设置"))
        .confirmationDialog(store.t("Reset this profile's progress? Saved words and preferences stay.", "重置此档案的进度？保留收藏词汇和偏好。"), isPresented: $resetting) {
            Button(store.t("Reset progress", "重置进度"), role: .destructive) { store.resetProgress() }
        }
        .fileExporter(isPresented: $exporting, document: backup, contentType: .json, defaultFilename: "atelier-study-backup") { result in
            if case .failure(let error) = result { store.error = error.localizedDescription }
        }
    }
    var backup: JSONDocument<Replica> { JSONDocument(value: store.replica) }
    func binding<T: Codable>(_ key: String, _ value: T) -> Binding<T> {
        Binding(get: { store.read(key, fallback: value) }, set: { store.set(key, $0) })
    }
}
