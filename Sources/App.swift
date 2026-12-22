// Heimdall Toolbox — Heimdall(Odin 프로토콜) + ADB 올인원 macOS 앱
// 빌드: ./build.sh  (Contents/Resources/bin 안의 adb, fastboot, heimdall, lz4 를 사용)

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import UserNotifications

// MARK: - App

@main
struct HeimdallToolboxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var runner = Runner()

    var body: some Scene {
        WindowGroup("Heimdall Toolbox") {
            ContentView()
                .environmentObject(runner)
                .frame(minWidth: 1040, minHeight: 680)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let r = Runner.shared, r.critical else { return .terminateNow }
        return confirmDanger("플래시가 진행 중입니다",
                             "지금 종료하면 기기가 부팅되지 않을 수 있습니다. 그래도 종료할까요?",
                             ok: "강제 종료") ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        Runner.shared?.shutdown()
        // 번들 안의 adb 서버를 정리
        guard let res = Bundle.main.resourceURL else { return }
        let p = Process()
        p.executableURL = res.appendingPathComponent("bin/adb")
        p.arguments = ["kill-server"]
        try? p.run()
        p.waitUntilExit()
    }
}

// MARK: - Process runner

final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func add(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

func shq(_ s: String) -> String {
    (s.isEmpty || s.contains(" ")) ? "'\(s)'" : s
}

struct DeviceInfo: Identifiable, Hashable {
    let serial: String
    let label: String
    var id: String { serial }
}

/// `adb devices -l` / `fastboot devices` 출력에서 기기 목록을 읽음
func parseDevices(_ text: String) -> [DeviceInfo] {
    var out: [DeviceInfo] = []
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("*") || line.hasPrefix("List of") { continue }
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard f.count >= 2,
              ["device", "recovery", "sideload", "unauthorized", "offline", "rescue", "fastboot", "fastbootd"].contains(f[1])
        else { continue }
        var label = f[0]
        if let m = f.first(where: { $0.hasPrefix("model:") }) {
            label = String(m.dropFirst("model:".count)) + " — " + f[0]
        }
        if f[1] != "device" { label += " (\(f[1]))" }
        out.append(DeviceInfo(serial: f[0], label: label))
    }
    return out
}

enum MD5Check: Sendable {
    case ok, mismatch, noTrailer, cancelled
    case unreadable(String)
}

/// .tar.md5 = tar 본문 + "<md5 32자리>  <파일명>\n". 본문의 MD5를 계산해 끝에 적힌 값과 비교
func checkTarMD5(_ url: URL, progress: @Sendable (Int) -> Void) -> MD5Check {
    do {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let size = try fh.seekToEnd()
        let tailLen = min(size, 1024)
        try fh.seek(toOffset: size - tailLen)
        let tail = [UInt8](try fh.read(upToCount: Int(tailLen)) ?? Data())
        // tar 본문은 0으로 채워진 블록으로 끝나므로 마지막 0 뒤가 MD5 줄
        let start = (tail.lastIndex(of: 0) ?? -1) + 1
        let trailer = tail[start...]
        let expected = String(decoding: trailer.prefix(32), as: UTF8.self).lowercased()
        guard trailer.count > 32, expected.count == 32,
              expected.allSatisfy({ "0123456789abcdef".contains($0) }),
              trailer[start + 32] == 0x20 || trailer[start + 32] == 0x09
        else { return .noTrailer }

        let total = size - UInt64(trailer.count)
        try fh.seek(toOffset: 0)
        var md5 = Insecure.MD5()
        var done: UInt64 = 0
        var lastPct = -1
        while done < total {
            if Task.isCancelled { return .cancelled }
            let want = Int(min(total - done, 8 * 1024 * 1024))
            let got: Int = try autoreleasepool {
                guard let d = try fh.read(upToCount: want), !d.isEmpty else { return 0 }
                md5.update(data: d)
                return d.count
            }
            if got == 0 { return .unreadable("파일을 끝까지 읽지 못했습니다") }
            done += UInt64(got)
            let pct = Int(done * 100 / total)
            if pct != lastPct { lastPct = pct; progress(pct) }
        }
        let actual = md5.finalize().map { String(format: "%02x", $0) }.joined()
        return actual == expected ? .ok : .mismatch
    } catch {
        return .unreadable(error.localizedDescription)
    }
}

struct FlashStatus {
    var partition = ""
    var index = 0
    var count = 0
    var percent = 0
    var fraction = 0.0   // 파일 크기를 반영한 전체 진행률 (0~1)

    var text: String {
        if partition.isEmpty { return "기기와 연결 중… (파티션 \(count)개)" }
        let all = Int(fraction * 100)
        return "\(index)/\(count)  \(partition) \(percent)%  ·  전체 \(all)%"
    }
}

/// heimdall flash 출력("Uploading BOOT" / "57%" / "BOOT upload successful")으로 진행률을 계산
struct FlashMeter {
    private var sizes: [String: Double] = [:]
    private var total = 0.0
    private var finished = Set<String>()
    private var current: String?
    private var pending = ""
    private(set) var status = FlashStatus()

    init(_ items: [(partition: String, size: Int64)]) {
        for i in items {
            sizes[partitionKey(i.partition)] = Double(i.size)
            total += Double(i.size)
        }
        status.count = items.count
    }

    mutating func feed(_ text: String) {
        // 출력이 단어 중간에서 끊겨 들어올 수 있어 구분자가 나올 때까지 모아 둠
        pending += text
        var parts = pending.components(separatedBy: CharacterSet(charactersIn: "\n\r\u{8}"))
        pending = parts.removeLast()
        for p in parts { handle(p.trimmingCharacters(in: .whitespaces)) }
        if pending.hasSuffix("%") { handle(pending) }
    }

    private mutating func handle(_ line: String) {
        if line.hasPrefix("Uploading ") {
            let name = String(line.dropFirst("Uploading ".count))
            let key = partitionKey(name)
            guard sizes[key] != nil else { current = nil; return }   // PIT 전송 등
            current = key
            status.partition = name
            status.index = min(finished.count + 1, status.count)
            status.percent = 0
        } else if line.hasSuffix(" upload successful") {
            let key = partitionKey(String(line.dropLast(" upload successful".count)))
            guard sizes[key] != nil else { return }
            finished.insert(key)
            status.percent = 100
            current = nil
        } else if line.hasSuffix("%"), current != nil, let p = Int(line.dropLast()), (0...100).contains(p) {
            status.percent = p
        } else {
            return
        }
        var done = finished.reduce(0.0) { $0 + (sizes[$1] ?? 0) }
        if let c = current { done += (sizes[c] ?? 0) * Double(status.percent) / 100 }
        status.fraction = total > 0 ? min(done / total, 1) : 0
    }
}

final class NotifyDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotifyDelegate()

    // 앱이 앞에 있어도 배너를 표시
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

enum Notifier {
    static func prepare() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let c = UNUserNotificationCenter.current()
        c.delegate = NotifyDelegate.shared
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

@MainActor
final class Runner: ObservableObject {
    static weak var shared: Runner?

    @Published private(set) var log = ""
    @Published var progress = ""
    @Published private(set) var busy = false

    /// adb/fastboot 명령을 보낼 기기 (빈 값 = 자동)
    @Published var serial = ""
    @Published private(set) var devices: [DeviceInfo] = []

    /// 중지를 누르면 켜지고, 진행 중이던 작업 전체가 끝나면 다음 작업 시작 때 초기화됨
    private(set) var stopRequested = false

    /// 플래시처럼 중간에 끊기면 위험한 작업 중 — 창 닫기를 막고 중지/종료 시 확인을 받음
    var critical = false {
        didSet {
            guard critical != oldValue else { return }
            if critical {
                lockedWindows = NSApp.windows.filter { $0.styleMask.contains(.closable) }
                lockedWindows.forEach { $0.styleMask.remove(.closable) }
            } else {
                lockedWindows.forEach { $0.styleMask.insert(.closable) }
                lockedWindows = []
            }
        }
    }
    private var lockedWindows: [NSWindow] = []

    /// 앱 종료 때 지울 압축 해제 폴더
    var tempDirs: [URL] = []

    /// 플래시 진행 상황 (플래시 중이 아니면 nil)
    @Published private(set) var flashStatus: FlashStatus?
    private var meter: FlashMeter?

    func startFlash(_ items: [(partition: String, size: Int64)]) {
        let m = FlashMeter(items)
        meter = m
        flashStatus = m.status
    }

    func finishFlash() {
        meter = nil
        flashStatus = nil
    }

    func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
        tempDirs.removeAll { $0 == dir }
    }

    private var active = 0 { didSet { busy = active > 0 } }
    private var current: Process?
    private var cancelWork: (() -> Void)?

    init() { Runner.shared = self }

    /// 여러 명령으로 된 작업을 하나로 묶음. 반드시 end()와 짝을 맞출 것
    func begin() {
        if active == 0 { stopRequested = false }
        active += 1
    }

    func end() { active -= 1 }

    let binDir: URL = (Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")).appendingPathComponent("bin")

    func path(_ tool: String) -> String {
        tool.hasPrefix("/") ? tool : binDir.appendingPathComponent(tool).path
    }

    func append(_ s: String) {
        log += s
        if log.utf8.count > 300_000 {
            log = "…(이전 로그 생략)…\n" + String(log.suffix(200_000))
        }
    }

    func clear() { log = ""; progress = "" }

    func stop() {
        guard busy else { return }
        if critical {
            guard confirmDanger("플래시를 중지할까요?",
                                "쓰는 도중에 끊으면 기기가 부팅되지 않을 수 있습니다. 가능하면 끝날 때까지 기다리세요.",
                                ok: "강제 중지"),
                  critical else { return }   // 확인 창이 떠 있는 동안 플래시가 끝난 경우
        }
        if !stopRequested {
            stopRequested = true
            append("\n[중지 요청됨]\n")
        }
        cancelWork?()
        if let p = current, p.isRunning { p.terminate() }
    }

    /// 앱 종료 직전: 실행 중인 명령을 멈추고 압축 해제 폴더를 삭제
    func shutdown() {
        cancelWork?()
        if let p = current, p.isRunning {
            p.terminate()
            let limit = Date().addingTimeInterval(3)
            while p.isRunning && Date() < limit { usleep(50_000) }
        }
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs = []
    }

    func refreshDevices() async {
        begin()
        defer { end() }
        let a = await run("adb", ["devices", "-l"])
        let f = await run("fastboot", ["devices"])
        guard !stopRequested else { return }
        var seen = Set<String>()
        devices = (parseDevices(a.output) + parseDevices(f.output)).filter { seen.insert($0.serial).inserted }
    }

    func verifyMD5(_ url: URL) async -> MD5Check {
        begin()
        defer {
            cancelWork = nil
            progress = ""
            end()
        }
        if stopRequested { return .cancelled }
        let name = url.lastPathComponent
        let work: Task<MD5Check, Never> = Task.detached(priority: .userInitiated) {
            checkTarMD5(url) { pct in
                Task { @MainActor in
                    if self.cancelWork != nil { self.progress = "MD5 확인 중 \(pct)% — \(name)" }
                }
            }
        }
        cancelWork = { work.cancel() }
        return await work.value
    }

    /// 특정 기기를 골랐을 때 -s 옵션을 붙임 (기기와 무관한 명령은 제외)
    private func targeted(_ tool: String, _ args: [String]) -> [String] {
        guard !serial.isEmpty, let first = args.first else { return args }
        let global = ["version", "devices", "start-server", "kill-server", "pair", "connect", "disconnect", "mdns"]
        guard tool == "adb" || tool == "fastboot", !global.contains(first) else { return args }
        return ["-s", serial] + args
    }

    /// \r, \b 로 갱신되는 진행률 출력은 상태줄에, 나머지는 로그에
    private func handleChunk(_ text: String) {
        if meter != nil {
            meter?.feed(text)
            flashStatus = meter?.status
        }
        if text.contains("\r") || text.contains("\u{8}") {
            let segs = text.components(separatedBy: CharacterSet(charactersIn: "\r\u{8}"))
            for s in segs where s.contains("\n") { append(s) }
            if let last = segs.last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                progress = last.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            append(text)
        }
    }

    @discardableResult
    func run(_ tool: String, _ rawArgs: [String], captureOnly: Bool = false) async -> (code: Int32, output: String) {
        begin()
        defer { end() }
        // 묶음 작업 중 중지를 눌렀다면 남은 명령은 실행하지 않음
        if stopRequested { return (-1, "") }
        let args = targeted(tool, rawArgs)
        append("\n$ \((tool as NSString).lastPathComponent) \(args.map(shq).joined(separator: " "))\n")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: path(tool))
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = binDir.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        // Finder에서 실행하면 로캘이 없어 tar가 한글 파일 이름을 읽지 못함
        if env["LC_ALL"] == nil && env["LC_CTYPE"] == nil && env["LANG"] == nil { env["LC_CTYPE"] = "en_US.UTF-8" }
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let box = OutputBox()
        let h = pipe.fileHandleForReading

        h.readabilityHandler = { fh in
            let d = fh.availableData
            guard !d.isEmpty else { return }
            box.add(d)
            if !captureOnly {
                let s = String(decoding: d, as: UTF8.self)
                Task { @MainActor in self.handleChunk(s) }
            }
        }

        current = p
        defer {
            current = nil
            progress = ""
        }

        let code: Int32 = await withCheckedContinuation { cont in
            p.terminationHandler = { proc in
                h.readabilityHandler = nil
                if let rest = try? h.readToEnd(), !rest.isEmpty {
                    box.add(rest)
                    if !captureOnly {
                        let s = String(decoding: rest, as: UTF8.self)
                        Task { @MainActor in self.handleChunk(s) }
                    }
                }
                cont.resume(returning: proc.terminationStatus)
            }
            do {
                try p.run()
            } catch {
                h.readabilityHandler = nil
                let msg = error.localizedDescription
                Task { @MainActor in self.append("실행 실패: \(msg)\n") }
                cont.resume(returning: -1)
            }
        }

        let out = box.string
        if code != 0 {
            if captureOnly { append(out) }
            append("[종료 코드 \(code)]\n")
        }
        return (code, out)
    }
}

// MARK: - View-local state
// 최신 SDK의 @State는 매크로라 명령줄 swiftc에서 플러그인을 못 찾는 경우가 있어
// @StateObject 기반의 동일한 래퍼를 사용합니다.

final class StateBox<T>: ObservableObject {
    @Published var value: T
    init(_ v: T) { value = v }
}

@propertyWrapper
struct Local<T>: DynamicProperty {
    @StateObject private var box: StateBox<T>

    init(wrappedValue: T) {
        _box = StateObject(wrappedValue: StateBox(wrappedValue))
    }

    var wrappedValue: T {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<T> { $box.value }
}

// MARK: - Helpers

@MainActor
func pickFiles(multiple: Bool, exts: [String]) -> [URL] {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = multiple
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    if !exts.isEmpty {
        panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
    }
    return panel.runModal() == .OK ? panel.urls : []
}

@MainActor
func pickFolder(_ prompt: String) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = prompt
    return panel.runModal() == .OK ? panel.url : nil
}

/// 기기 셸에 넘길 문자열을 안전하게 따옴표로 감쌈
func deviceQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// 확인 창에 넣을 목록 (너무 길면 줄임)
func shortList(_ names: [String]) -> String {
    let head = names.prefix(15).joined(separator: "\n")
    return names.count > 15 ? head + "\n… 외 \(names.count - 15)개" : head
}

/// 같은 이름이 있으면 "이름 2.apk"처럼 겹치지 않는 경로를 만듦
func uniqueURL(_ dir: URL, _ base: String, _ ext: String) -> URL {
    func make(_ n: Int) -> URL {
        dir.appendingPathComponent((n == 1 ? base : "\(base) \(n)") + (ext.isEmpty ? "" : ".\(ext)"))
    }
    var n = 1
    while FileManager.default.fileExists(atPath: make(n).path) { n += 1 }
    return make(n)
}

@MainActor
func confirm(_ title: String, _ message: String) -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.alertStyle = .warning
    a.addButton(withTitle: "진행")
    a.addButton(withTitle: "취소")
    return a.runModal() == .alertFirstButtonReturn
}

/// 위험한 동작용 확인 창: Return 키가 '취소'에 연결됨
@MainActor
func confirmDanger(_ title: String, _ message: String, ok: String) -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.alertStyle = .critical
    a.addButton(withTitle: "취소")
    a.addButton(withTitle: ok)
    return a.runModal() == .alertSecondButtonReturn
}

final class URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    func add(_ u: URL) { lock.lock(); items.append(u); lock.unlock() }
    var all: [URL] { lock.lock(); defer { lock.unlock() }; return items }
}

@MainActor
func loadDropped(_ providers: [NSItemProvider], _ done: @escaping @MainActor ([URL]) -> Void) {
    let box = URLBox()
    let group = DispatchGroup()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let u = item as? URL {
                box.add(u)
            } else if let d = item as? Data, let u = URL(dataRepresentation: d, relativeTo: nil) {
                box.add(u)
            }
            group.leave()
        }
    }
    group.notify(queue: .main) {
        let urls = box.all
        Task { @MainActor in done(urls) }
    }
}

func sizeString(_ u: URL) -> String {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: u.path),
          let n = attrs[.size] as? NSNumber else { return "" }
    return ByteCountFormatter.string(fromByteCount: n.int64Value, countStyle: .file)
}

func allFiles(_ dir: URL) -> [URL] {
    guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
    var out: [URL] = []
    for case let u as URL in e {
        if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(u) }
    }
    return out.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

// MARK: - Root

enum MainTab: String, CaseIterable, Identifiable {
    case device = "기기"
    case apk = "APK 설치"
    case sideload = "ADB 사이드로드"
    case push = "파일 전송"
    case apps = "앱 관리"
    case flash = "Odin 플래시 (Heimdall)"
    var id: Self { self }
}

struct ContentView: View {
    @EnvironmentObject var r: Runner
    @Local private var tab: MainTab = .device

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                // macOS 기본 TabView는 최신 버전에서 탭 바가 내용 위에 떠서 겹치므로 직접 구성
                Picker("", selection: $tab) {
                    ForEach(MainTab.allCases) { t in Text(t.rawValue).tag(t) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)

                DevicePicker()
                Divider()

                // 모든 탭을 유지해 탭을 바꿔도 선택한 파일 등이 사라지지 않게 함
                ZStack {
                    page(.device) { DeviceView() }
                    page(.apk) { ApkView() }
                    page(.sideload) { SideloadView() }
                    page(.push) { TransferView() }
                    page(.apps) { AppsView() }
                    page(.flash) { FlashView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .frame(minHeight: 460)

            LogPane().frame(minHeight: 140)
        }
        .task {
            await r.run("adb", ["version"])
            await r.run("heimdall", ["version"])
            await r.refreshDevices()
        }
    }

    private func page<V: View>(_ t: MainTab, @ViewBuilder _ content: () -> V) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .opacity(tab == t ? 1 : 0)
            .allowsHitTesting(tab == t)
            .disabled(tab != t)   // 숨은 탭의 기본 버튼이 Return 키에 반응하지 않게 함
            .accessibilityHidden(tab != t)
    }
}

struct DevicePicker: View {
    @EnvironmentObject var r: Runner

    var body: some View {
        HStack(spacing: 8) {
            Picker("대상 기기", selection: $r.serial) {
                Text("자동 (1대만 연결했을 때)").tag("")
                ForEach(r.devices) { d in Text(d.label).tag(d.serial) }
                // 재부팅 등으로 목록에서 사라져도 다른 기기로 바뀌지 않게 선택을 유지
                if !r.serial.isEmpty && !r.devices.contains(where: { $0.serial == r.serial }) {
                    Text("\(r.serial) (연결 안 됨)").tag(r.serial)
                }
            }
            .frame(maxWidth: 420)
            Button("새로고침") { Task { await r.refreshDevices() } }
            Text("ADB·Fastboot에만 적용됩니다. Heimdall은 기기를 한 대만 연결하세요.")
                .font(.caption).foregroundColor(.secondary).lineLimit(1)
            Spacer()
        }
        .disabled(r.busy)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

struct LogPane: View {
    @EnvironmentObject var r: Runner

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if r.busy { ProgressView().controlSize(.small) }
                Text(r.progress.isEmpty ? (r.busy ? "작업 중…" : "대기 중") : r.progress)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("중지") { r.stop() }.disabled(!r.busy)
                Button("로그 지우기") { r.clear() }
            }
            .padding(6)
            if let f = r.flashStatus {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: f.fraction)
                    Text(f.text)
                        .font(.system(.body, design: .monospaced))
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            LogTextView(text: r.log)
        }
    }
}

struct LogTextView: NSViewRepresentable {
    let text: String
    private let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSTextView.scrollableTextView()
        if let tv = sv.documentView as? NSTextView {
            tv.isEditable = false
            tv.isRichText = false
            tv.font = font
            tv.textContainerInset = NSSize(width: 6, height: 6)
        }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let tv = sv.documentView as? NSTextView else { return }
        let cur = tv.string
        guard cur != text else { return }
        if !cur.isEmpty, text.hasPrefix(cur) {
            let add = String(text.dropFirst(cur.count))
            tv.textStorage?.append(NSAttributedString(string: add, attributes: [.font: font, .foregroundColor: NSColor.textColor]))
        } else {
            tv.string = text
            tv.font = font
        }
        tv.scrollToEndOfDocument(nil)
    }
}

struct FileDropList: View {
    @Binding var files: [URL]
    var exts: [String] = []
    var hint: String
    var multiple = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5]))
                    .foregroundColor(.secondary)
                if files.isEmpty {
                    Text(hint).foregroundColor(.secondary)
                } else {
                    List {
                        ForEach(files, id: \.self) { u in
                            HStack {
                                Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(sizeString(u)).foregroundColor(.secondary)
                                Button {
                                    files.removeAll { $0 == u }
                                } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(4)
                }
            }
            .frame(minHeight: 140)
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                loadDropped(providers) { urls in add(urls) }
                return true
            }
            HStack {
                Button("파일 선택…") { add(pickFiles(multiple: multiple, exts: exts)) }
                Button("비우기") { files.removeAll() }.disabled(files.isEmpty)
            }
        }
    }

    private func add(_ urls: [URL]) {
        let ok = urls.filter { exts.isEmpty || exts.contains($0.pathExtension.lowercased()) }
        if multiple {
            files.append(contentsOf: ok.filter { !files.contains($0) })
        } else if let f = ok.first {
            files = [f]
        }
    }
}

// MARK: - 기기

struct DeviceView: View {
    @EnvironmentObject var r: Runner
    @Local private var shellCmd = "getprop ro.product.model"

    var body: some View {
        Form {
            Section("연결 확인") {
                HStack {
                    Button("ADB 기기 목록") { Task { await r.refreshDevices() } }
                    Button("Fastboot 기기 목록") { Task { await r.run("fastboot", ["devices"]) } }
                    Button("Download 모드 감지 (Heimdall)") { Task { await r.run("heimdall", ["detect"]) } }
                    Button("ADB 서버 재시작") {
                        Task {
                            await r.run("adb", ["kill-server"])
                            await r.run("adb", ["start-server"])
                        }
                    }
                }
                Text("처음 연결하면 휴대폰에 'USB 디버깅 허용' 창이 뜹니다. 허용해야 목록에 'device'로 표시됩니다.")
                    .font(.caption).foregroundColor(.secondary)
            }
            WirelessSection()
            Section("재부팅 (ADB)") {
                HStack {
                    Button("시스템") { Task { await r.run("adb", ["reboot"]) } }
                    Button("리커버리") { Task { await r.run("adb", ["reboot", "recovery"]) } }
                    Button("Download 모드") { Task { await r.run("adb", ["reboot", "download"]) } }
                    Button("부트로더/Fastboot") { Task { await r.run("adb", ["reboot", "bootloader"]) } }
                    Button("사이드로드 모드") { Task { await r.run("adb", ["reboot", "sideload"]) } }
                }
            }
            Section("재부팅 (Fastboot)") {
                HStack {
                    Button("fastboot reboot") { Task { await r.run("fastboot", ["reboot"]) } }
                    Button("fastboot reboot recovery") { Task { await r.run("fastboot", ["reboot", "recovery"]) } }
                }
            }
            Section("ADB 셸 명령") {
                HStack {
                    TextField("예: pm list packages", text: $shellCmd)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { runShell() }
                    Button("실행") { runShell() }.disabled(shellCmd.isEmpty || r.busy)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(r.busy)
    }

    private func runShell() {
        let cmd = shellCmd
        Task { await r.run("adb", ["shell", cmd]) }
    }
}

// MARK: - 무선 ADB

func isHostPort(_ s: String) -> Bool {
    s.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]*:[0-9]{1,5}$", options: .regularExpression) != nil
}

/// `adb mdns services` 출력에서 해당 종류의 주소만 읽음
func parseMdns(_ text: String, kind: String) -> [String] {
    var out: [String] = []
    for line in text.split(whereSeparator: \.isNewline) where line.contains(kind) {
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if let a = f.last, isHostPort(a), !out.contains(a) { out.append(a) }
    }
    return out
}

struct WirelessSection: View {
    @EnvironmentObject var r: Runner
    @Local private var pairAddr = ""
    @Local private var code = ""
    @Local private var addr = ""

    private var pairReady: Bool {
        isHostPort(trim(pairAddr)) && trim(code).range(of: "^[0-9]{6}$", options: .regularExpression) != nil
    }

    var body: some View {
        Section("무선 ADB (Android 11 이상)") {
            Text("휴대폰과 맥을 같은 Wi-Fi에 연결하고, 개발자 옵션 → 무선 디버깅을 켜세요. 처음 한 번만 '페어링 코드로 기기 페어링'이 필요합니다.")
                .font(.caption).foregroundColor(.secondary)
            HStack {
                TextField("페어링 주소", text: $pairAddr, prompt: Text("192.168.0.10:37123"))
                    .textFieldStyle(.roundedBorder)
                TextField("코드", text: $code, prompt: Text("6자리 코드"))
                    .textFieldStyle(.roundedBorder).frame(width: 150)
                Button("① 페어링") { Task { await pair() } }.disabled(!pairReady)
            }
            HStack {
                TextField("연결 주소", text: $addr, prompt: Text("192.168.0.10:41234"))
                    .textFieldStyle(.roundedBorder)
                Button("② 연결") { Task { await connect() } }.disabled(!isHostPort(trim(addr)))
                Button("연결 해제") { Task { await disconnect() } }.disabled(!isHostPort(trim(addr)))
                Button("주소 자동 찾기") { Task { await discover() } }
            }
            Text("두 주소는 포트가 다릅니다. 페어링 주소는 코드 창에, 연결 주소는 무선 디버깅 첫 화면에 있습니다.")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func pair() async {
        let res = await r.run("adb", ["pair", trim(pairAddr), trim(code)])
        if res.output.contains("Successfully paired") {
            code = ""
            r.append("\n✅ 페어링 완료 — 이제 연결 주소로 ② 연결을 누르세요\n")
        } else {
            r.append("\n❌ 페어링 실패 — 휴대폰의 코드 창이 열려 있는지, 주소와 코드가 맞는지 확인하세요\n")
        }
    }

    private func connect() async {
        r.begin()
        defer { r.end() }
        let a = trim(addr)
        // adb connect는 실패해도 종료 코드가 0일 수 있어 출력으로 판단
        let res = await r.run("adb", ["connect", a])
        guard res.output.contains("connected to \(a)") else {
            r.append("\n❌ 연결 실패 — 페어링 여부와 연결 주소의 포트를 확인하세요 (무선 디버깅을 다시 켜면 포트가 바뀝니다)\n")
            return
        }
        await r.refreshDevices()
        if r.devices.contains(where: { $0.serial == a }) { r.serial = a }
        r.append("\n✅ 무선 연결 완료: \(a)\n")
    }

    private func disconnect() async {
        r.begin()
        defer { r.end() }
        let a = trim(addr)
        await r.run("adb", ["disconnect", a])
        if r.serial == a { r.serial = "" }
        await r.refreshDevices()
    }

    private func discover() async {
        let res = await r.run("adb", ["mdns", "services"])
        let p = parseMdns(res.output, kind: "_adb-tls-pairing")
        let c = parseMdns(res.output, kind: "_adb-tls-connect")
        // 여러 대가 보이면 잘못 고르지 않도록 직접 입력하게 둠
        if p.count == 1 { pairAddr = p[0] }
        if c.count == 1 { addr = c[0] }
        if p.isEmpty && c.isEmpty {
            r.append("\nℹ 찾은 기기가 없습니다. 몇 초 뒤 다시 누르거나 휴대폰에 표시된 주소를 직접 입력하세요.\n")
        } else if p.count > 1 || c.count > 1 {
            r.append("\nℹ 여러 기기가 보입니다. 위 목록에서 원하는 주소를 직접 입력하세요.\n")
        }
    }
}

// MARK: - APK 설치

struct ApkView: View {
    @EnvironmentObject var r: Runner
    @Local private var files: [URL] = []
    @Local private var replace = true
    @Local private var downgrade = false
    @Local private var grant = false
    @Local private var testOnly = true
    @Local private var split = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("USB 디버깅이 켜진 기기에 APK를 설치합니다 (adb install).").foregroundColor(.secondary)
            FileDropList(files: $files, exts: ["apk"], hint: "APK 파일을 여기로 끌어다 놓으세요")
            HStack(spacing: 16) {
                Toggle("재설치 허용 (-r)", isOn: $replace)
                Toggle("다운그레이드 (-d)", isOn: $downgrade)
                Toggle("모든 런타임 권한 부여 (-g)", isOn: $grant)
                Toggle("테스트(디버그) APK 허용 (-t)", isOn: $testOnly)
            }
            Toggle("선택한 파일들을 하나의 앱(분할 APK)으로 설치 (install-multiple)", isOn: $split)
            HStack {
                Spacer()
                Button("설치") { Task { await install() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(files.isEmpty || r.busy)
            }
        }
        .padding()
    }

    private func install() async {
        var opts: [String] = []
        if replace { opts.append("-r") }
        if downgrade { opts.append("-d") }
        if grant { opts.append("-g") }
        if testOnly { opts.append("-t") }
        let list = files
        r.begin()
        defer { r.end() }
        if split {
            let res = await r.run("adb", ["install-multiple"] + opts + list.map(\.path))
            r.append(res.code == 0 ? "\n✅ 분할 APK 설치 완료\n" : "\n❌ 설치 실패\n")
        } else {
            var ok = 0
            var failed: [String] = []
            for f in list {
                if r.stopRequested { break }
                let res = await r.run("adb", ["install"] + opts + [f.path])
                if res.code == 0 { ok += 1 } else { failed.append(f.lastPathComponent) }
            }
            let mark = ok == list.count ? "✅" : (ok == 0 ? "❌" : "⚠")
            r.append("\n\(mark) \(ok)/\(list.count)개 설치 완료\n")
            if !failed.isEmpty { r.append("   실패: \(failed.joined(separator: ", "))\n") }
            let skipped = list.count - ok - failed.count
            if skipped > 0 { r.append("   중지되어 설치하지 않음: \(skipped)개\n") }
        }
    }
}

// MARK: - 사이드로드

struct SideloadView: View {
    @EnvironmentObject var r: Runner
    @Local private var files: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("리커버리의 'Apply update from ADB' 상태에서 ZIP(OTA 등)을 바로 전송해 설치합니다 (adb sideload).")
                .foregroundColor(.secondary)
            HStack {
                Button("리커버리로 재부팅") { Task { await r.run("adb", ["reboot", "recovery"]) } }
                Button("사이드로드 모드로 재부팅") { Task { await r.run("adb", ["reboot", "sideload"]) } }
                Button("상태 확인") { Task { await r.run("adb", ["devices", "-l"]) } }
            }
            .disabled(r.busy)
            Text("상태 확인 결과가 'sideload'로 보이면 준비된 것입니다.").font(.caption).foregroundColor(.secondary)
            FileDropList(files: $files, exts: ["zip"], hint: "사이드로드할 ZIP 파일을 끌어다 놓으세요", multiple: false)
            HStack {
                Spacer()
                Button("사이드로드 시작") {
                    guard let f = files.first else { return }
                    Task {
                        let res = await r.run("adb", ["sideload", f.path])
                        r.append(res.code == 0 ? "\n✅ 전송 완료 — 기기 화면에서 설치 결과를 확인하세요\n" : "\n❌ 사이드로드 실패\n")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(files.isEmpty || r.busy)
            }
        }
        .padding()
    }
}

// MARK: - 파일 전송

struct TransferView: View {
    @Local private var pulling = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $pulling) {
                Text("맥 → 기기 (보내기)").tag(false)
                Text("기기 → 맥 (가져오기)").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 10)
            // 전환해도 선택한 파일이 사라지지 않게 둘 다 유지
            ZStack(alignment: .top) {
                PushView().opacity(pulling ? 0 : 1).allowsHitTesting(!pulling).disabled(pulling).accessibilityHidden(pulling)
                PullView().opacity(pulling ? 1 : 0).allowsHitTesting(pulling).disabled(!pulling).accessibilityHidden(!pulling)
            }
        }
    }
}

struct RemoteItem: Identifiable, Hashable {
    let name: String
    let isDir: Bool
    var id: String { name }
}

/// `ls -1Ap` 출력: 한 줄에 하나, 폴더는 끝에 "/"
func parseRemoteList(_ text: String) -> [RemoteItem] {
    var out: [RemoteItem] = []
    for sub in text.split(whereSeparator: \.isNewline) {
        let line = String(sub)
        if line.hasPrefix("ls: ") || line.hasPrefix("* daemon") { continue }
        let dir = line.hasSuffix("/")
        let name = dir ? String(line.dropLast()) : line
        if !name.isEmpty { out.append(RemoteItem(name: name, isDir: dir)) }
    }
    return out.sorted {
        $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
}

struct PullView: View {
    @EnvironmentObject var r: Runner
    @Local private var path = "/sdcard/Download/"
    @Local private var loadedPath = ""
    @Local private var loadedSerial = ""
    @Local private var items: [RemoteItem] = []
    @Local private var selected: Set<String> = []
    @Local private var showHidden = false

    private var shown: [RemoteItem] { showHidden ? items : items.filter { !$0.name.hasPrefix(".") } }
    private var targets: [RemoteItem] { shown.filter { selected.contains($0.id) } }
    private var stale: Bool { !loadedPath.isEmpty && loadedSerial != r.serial }
    private var statusText: String {
        if stale { return "대상 기기가 바뀌었습니다. 폴더를 다시 여세요." }
        if loadedPath.isEmpty { return "폴더를 열어 가져올 항목을 고르세요. ⌘ 또는 ⇧ 클릭으로 여러 개를 고를 수 있습니다." }
        return "\(loadedPath) — \(shown.count)개 중 \(targets.count)개 선택"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("상위 폴더") { open(parent(loadedPath)) }.disabled(loadedPath.isEmpty || loadedPath == "/")
                TextField("/sdcard/Download/", text: $path).textFieldStyle(.roundedBorder).onSubmit { open(path) }
                Menu("빠른 선택") {
                    Button("내장 저장소") { open("/sdcard/") }
                    Button("Download") { open("/sdcard/Download/") }
                    Button("DCIM") { open("/sdcard/DCIM/") }
                    Button("Documents") { open("/sdcard/Documents/") }
                    Button("Movies") { open("/sdcard/Movies/") }
                }
                .frame(width: 110)
                Button("열기") { open(path) }
            }
            .disabled(r.busy)

            List(shown, selection: $selected) { i in
                HStack {
                    Image(systemName: i.isDir ? "folder.fill" : "doc").foregroundColor(.secondary)
                    Text(i.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if i.isDir {
                        Button("열기") { open(loadedPath + i.name) }.buttonStyle(.borderless).disabled(r.busy || stale)
                    }
                }
            }
            .frame(minHeight: 140)

            HStack {
                Toggle("숨김 파일 표시", isOn: $showHidden)
                Text(statusText)
                    .font(.caption).foregroundColor(stale ? .orange : .secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("맥으로 가져오기…") { Task { await pull() } }.disabled(targets.isEmpty || stale || r.busy)
            }
        }
        .padding()
    }

    private func parent(_ p: String) -> String {
        let trimmed = p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
        return (trimmed as NSString).deletingLastPathComponent
    }

    private func open(_ raw: String) {
        guard !r.busy else { return }
        var p = raw.trimmingCharacters(in: .newlines)
        if !p.hasPrefix("/") { p = "/" + p }
        if !p.hasSuffix("/") { p += "/" }
        let dir = p
        Task {
            let serial = r.serial
            let res = await r.run("adb", ["shell", "ls -1Ap \(deviceQuote(dir))"], captureOnly: true)
            let list = parseRemoteList(res.output)
            // 일부 항목만 읽지 못한 경우에는 읽은 것이라도 표시. 연결 오류 문구는 목록이 아님
            guard res.code == 0 || (res.output.contains("ls: ") && !list.isEmpty) else {
                r.append("\n❌ 폴더를 열지 못했습니다: \(dir)\n")
                return
            }
            items = list
            selected = []
            loadedPath = dir
            loadedSerial = serial
            path = dir
        }
    }

    private func pull() async {
        let list = targets
        let base = loadedPath
        guard !list.isEmpty, let dest = pickFolder("여기로 가져오기") else { return }
        let clash = list.map(\.name).filter { FileManager.default.fileExists(atPath: dest.appendingPathComponent($0).path) }
        if !clash.isEmpty {
            guard confirmDanger("같은 이름의 항목이 이미 있습니다",
                                "계속하면 \(dest.lastPathComponent) 폴더의 아래 항목을 덮어씁니다.\n\n" + shortList(clash),
                                ok: "덮어쓰기") else { return }
        }
        let res = await r.run("adb", ["pull", "-a"] + list.map { base + $0.name } + [dest.path])
        r.append(res.code == 0 ? "\n✅ \(list.count)개 가져오기 완료 → \(dest.path)\n" : "\n❌ 가져오기 실패 — 일부 파일만 저장되었을 수 있습니다\n")
    }
}

// MARK: - 앱 관리

struct AppInfo: Identifiable, Hashable {
    let name: String
    let system: Bool
    let enabled: Bool
    var id: String { name }
}

/// `pm list packages` 출력에서 패키지 이름만 읽음 (셸에 넘기므로 형식을 엄격히 확인)
func parsePackages(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).compactMap { sub in
        let line = sub.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("package:") else { return nil }
        let name = String(line.dropFirst("package:".count))
        return name.range(of: "^[A-Za-z0-9_][A-Za-z0-9_.]*$", options: .regularExpression) != nil ? name : nil
    }
}

struct AppsView: View {
    @EnvironmentObject var r: Runner
    @Local private var apps: [AppInfo] = []
    @Local private var selected: Set<String> = []
    @Local private var query = ""
    @Local private var showSystem = false
    @Local private var loaded = false
    @Local private var loadedSerial = ""

    private var shown: [AppInfo] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return apps.filter { (showSystem || !$0.system) && (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q)) }
    }
    // 검색으로 가려진 앱에는 작업하지 않도록 화면에 보이는 것만 대상으로 함
    private var targets: [AppInfo] { shown.filter { selected.contains($0.id) } }
    private var stale: Bool { loaded && loadedSerial != r.serial }
    private var statusText: String {
        if stale { return "대상 기기가 바뀌었습니다. 목록을 새로고침하세요." }
        return "\(shown.count)개 중 \(targets.count)개 선택 · 시스템 앱은 삭제 대신 비활성화만 할 수 있습니다."
    }
    private var locked: Bool { r.busy || stale || targets.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(loaded ? "목록 새로고침" : "앱 목록 불러오기") { Task { await load() } }.disabled(r.busy)
                TextField("패키지 이름으로 검색 (예: youtube)", text: $query).textFieldStyle(.roundedBorder)
                Toggle("시스템 앱 표시", isOn: $showSystem)
            }
            List(shown, selection: $selected) { a in
                HStack {
                    Text(a.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if a.system { Text("시스템").font(.caption).foregroundColor(.secondary) }
                    if !a.enabled { Text("비활성화됨").font(.caption).foregroundColor(.orange) }
                }
            }
            .frame(minHeight: 140)
            HStack {
                Text(statusText)
                    .font(.caption).foregroundColor(stale ? .orange : .secondary)
                Spacer()
                Button("APK 추출…") { Task { await extract() } }.disabled(locked)
                Button("활성화") { Task { await setEnabled(true) } }.disabled(locked || targets.allSatisfy(\.enabled))
                Button("비활성화") { Task { await setEnabled(false) } }.disabled(locked || !targets.contains(where: \.enabled))
                Button("삭제") { Task { await uninstall() } }.disabled(locked || targets.contains(where: \.system))
            }
        }
        .padding()
    }

    private func load() async {
        r.begin()
        defer { r.end() }
        let serial = r.serial
        let user = await r.run("adb", ["shell", "pm list packages --user 0 -3"], captureOnly: true)
        let sys = await r.run("adb", ["shell", "pm list packages --user 0 -s"], captureOnly: true)
        let off = await r.run("adb", ["shell", "pm list packages --user 0 -d"], captureOnly: true)
        guard user.code == 0, sys.code == 0, off.code == 0, !r.stopRequested else {
            r.append("\n❌ 앱 목록을 불러오지 못했습니다. 기기 연결을 확인하세요.\n")
            return
        }
        let disabled = Set(parsePackages(off.output))
        var list: [AppInfo] = []
        for n in parsePackages(user.output) { list.append(AppInfo(name: n, system: false, enabled: !disabled.contains(n))) }
        for n in parsePackages(sys.output) { list.append(AppInfo(name: n, system: true, enabled: !disabled.contains(n))) }
        apps = list.sorted { $0.name < $1.name }
        selected = selected.intersection(apps.map(\.id))
        loaded = true
        loadedSerial = serial
    }

    private func report(_ what: String, _ ok: Int, _ total: Int, _ failed: [String]) {
        let mark = ok == total ? "✅" : (ok == 0 ? "❌" : "⚠")
        r.append("\n\(mark) \(what): \(ok)/\(total)개 완료\n")
        if !failed.isEmpty { r.append("   실패: \(failed.joined(separator: ", "))\n") }
    }

    private func uninstall() async {
        let list = targets.filter { !$0.system }
        guard !list.isEmpty,
              confirmDanger("앱 \(list.count)개를 삭제할까요?",
                            "앱과 앱 데이터가 기기에서 지워지며 되돌릴 수 없습니다.\n\n" + shortList(list.map(\.name)),
                            ok: "삭제") else { return }
        r.begin()
        defer { r.end() }
        var ok = 0
        var failed: [String] = []
        for a in list {
            if r.stopRequested { break }
            let res = await r.run("adb", ["uninstall", a.name])
            if res.code == 0 && res.output.contains("Success") { ok += 1 } else { failed.append(a.name) }
        }
        report("앱 삭제", ok, list.count, failed)
        if !r.stopRequested { await load() }
    }

    private func setEnabled(_ on: Bool) async {
        let list = targets.filter { $0.enabled != on }
        guard !list.isEmpty else { return }
        let sys = list.filter(\.system)
        if !on && !sys.isEmpty {
            guard confirmDanger("시스템 앱 \(sys.count)개를 비활성화할까요?",
                                "필수 시스템 앱을 끄면 기기가 정상 동작하지 않거나 부팅되지 않을 수 있습니다. 무엇인지 아는 앱만 끄세요.\n\n" + shortList(sys.map(\.name)),
                                ok: "비활성화") else { return }
        }
        r.begin()
        defer { r.end() }
        var ok = 0
        var failed: [String] = []
        for a in list {
            if r.stopRequested { break }
            let cmd = (on ? "pm enable" : "pm disable-user") + " --user 0 " + a.name
            let res = await r.run("adb", ["shell", cmd])
            if res.code == 0 && res.output.contains("new state") { ok += 1 } else { failed.append(a.name) }
        }
        report(on ? "앱 활성화" : "앱 비활성화", ok, list.count, failed)
        if !r.stopRequested { await load() }
    }

    private func extract() async {
        let list = targets
        guard !list.isEmpty, let dest = pickFolder("여기에 저장") else { return }
        r.begin()
        defer { r.end() }
        var ok = 0
        var failed: [String] = []
        for a in list {
            if r.stopRequested { break }
            let res = await r.run("adb", ["shell", "pm path --user 0 \(a.name)"], captureOnly: true)
            let paths = res.output.split(whereSeparator: \.isNewline).compactMap { sub -> String? in
                let line = sub.trimmingCharacters(in: .whitespaces)
                return line.hasPrefix("package:/") ? String(line.dropFirst("package:".count)) : nil
            }
            guard res.code == 0, !paths.isEmpty else { failed.append(a.name); continue }
            // 분할 APK는 앱 이름 폴더에 모아 저장 ('APK 설치' 탭의 install-multiple로 다시 설치 가능)
            let out = uniqueURL(dest, a.name, paths.count == 1 ? "apk" : "")
            if paths.count > 1 {
                do {
                    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                } catch {
                    r.append("폴더 생성 실패: \(error.localizedDescription)\n")
                    failed.append(a.name)
                    continue
                }
            }
            let got = await r.run("adb", ["pull"] + paths + [out.path])
            if got.code == 0 {
                ok += 1
            } else {
                try? FileManager.default.removeItem(at: out)   // 방금 만든, 덜 받은 결과물
                failed.append(a.name)
            }
        }
        report("APK 추출 → \(dest.path)", ok, list.count, failed)
    }
}

// MARK: - 보내기

struct PushView: View {
    @EnvironmentObject var r: Runner
    @Local private var files: [URL] = []
    @Local private var target = "/sdcard/Download/"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("파일을 기기 저장소로 바로 복사합니다 (adb push).").foregroundColor(.secondary)
            FileDropList(files: $files, hint: "보낼 파일을 끌어다 놓으세요")
            HStack {
                Text("대상 폴더")
                TextField("/sdcard/Download/", text: $target).textFieldStyle(.roundedBorder)
                Menu("빠른 선택") {
                    Button("Download") { target = "/sdcard/Download/" }
                    Button("Documents") { target = "/sdcard/Documents/" }
                    Button("DCIM") { target = "/sdcard/DCIM/" }
                    Button("Music") { target = "/sdcard/Music/" }
                    Button("Movies") { target = "/sdcard/Movies/" }
                }
                .frame(width: 110)
                Button("폴더 내용 보기") { let t = target; Task { await r.run("adb", ["shell", "ls -la \(deviceQuote(t))"]) } }
                    .disabled(r.busy)
            }
            HStack {
                Spacer()
                Button("전송") {
                    var dest = target.trimmingCharacters(in: .whitespaces)
                    if !dest.hasSuffix("/") { dest += "/" }
                    let list = files.map(\.path)
                    Task {
                        let res = await r.run("adb", ["push"] + list + [dest])
                        r.append(res.code == 0 ? "\n✅ 전송 완료 → \(dest)\n" : "\n❌ 전송 실패\n")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(files.isEmpty || r.busy)
            }
        }
        .padding()
    }
}

// MARK: - Odin 플래시 (Heimdall)

struct FlashEntry: Identifiable {
    let id = UUID()
    var enabled = true
    var partition: String
    var file: URL
    var source = "수동"   // 어느 펌웨어 슬롯에서 나왔는지
}

func partitionKey(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).uppercased() }

/// HOME_CSC가 아닌 CSC는 데이터를 초기화할 수 있음
func mayWipeData(_ csc: URL) -> Bool { !csc.lastPathComponent.uppercased().hasPrefix("HOME_CSC") }

func parsePit(_ text: String) -> [String: String] {
    var map: [String: String] = [:]
    var name: String?
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("Partition Name:") {
            name = String(line.dropFirst("Partition Name:".count)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("Flash Filename:"), let n = name, !n.isEmpty {
            let fn = String(line.dropFirst("Flash Filename:".count)).trimmingCharacters(in: .whitespaces)
            if !fn.isEmpty && fn != "-" { map[fn.lowercased()] = n }
        }
    }
    return map
}

func guessSlot(_ fileName: String) -> String? {
    let n = fileName.uppercased()
    if n.hasPrefix("HOME_CSC") || n.hasPrefix("CSC") { return "CSC" }
    for s in ["BL", "AP", "CP", "USERDATA"] where n.hasPrefix(s + "_") { return s }
    return nil
}

/// 파일 경로 목록에서 슬롯별 펌웨어를 고름. 같은 슬롯에 후보가 여럿이면 추측하지 않고 ambiguous로 돌려줌
func chooseFirmware(_ paths: [String]) -> (picked: [String: String], ambiguous: [String: [String]], preferredHome: Bool) {
    func base(_ p: String) -> String { (p as NSString).lastPathComponent }
    var groups: [String: [String]] = [:]
    for p in Set(paths) {
        let n = base(p).lowercased()
        guard n.hasSuffix(".tar") || n.hasSuffix(".tar.md5"), let s = guessSlot(base(p)) else { continue }
        groups[s, default: []].append(p)
    }
    var picked: [String: String] = [:]
    var ambiguous: [String: [String]] = [:]
    var preferredHome = false
    for (s, all) in groups {
        var c = all
        if s == "CSC" {
            // CSC와 HOME_CSC가 함께 있으면 데이터를 지우지 않는 쪽을 선택
            let home = all.filter { base($0).uppercased().hasPrefix("HOME_CSC") }
            if !home.isEmpty && home.count < all.count { preferredHome = true }
            if !home.isEmpty { c = home }
        }
        if c.count == 1 { picked[s] = c[0] } else { ambiguous[s] = c.map(base).sorted() }
    }
    return (picked, ambiguous, preferredHome)
}

func isFolder(_ u: URL) -> Bool {
    (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
}

/// 폴더에서 .tar / .tar.md5 / .zip 을 찾음 (하위 폴더 3단계까지)
func scanFirmwareFolder(_ dir: URL) -> [URL] {
    guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
    var out: [URL] = []
    while let u = e.nextObject() as? URL {
        if e.level >= 3 { e.skipDescendants() }
        if ["tar", "md5", "zip"].contains(u.pathExtension.lowercased()) { out.append(u) }
    }
    return out
}

func fileSize(_ u: URL) -> Int64 {
    let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
    return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
}

struct FlashView: View {
    @EnvironmentObject var r: Runner
    @Local private var slots: [String: URL] = [:]
    @Local private var pit: URL? = nil
    @Local private var detectedPit: URL? = nil
    @Local private var entries: [FlashEntry] = []
    @Local private var unmatched: [String] = []
    @Local private var workDir: URL? = nil
    @Local private var zipDirs: [URL] = []   // 펌웨어 ZIP을 푼 임시 폴더
    @Local private var preparedSlots: [String: URL] = [:]   // 현재 목록을 만들 때 쓴 펌웨어
    @Local private var md5Warnings: [String: String] = [:]   // 슬롯별 MD5 경고 (플래시 확인 창에 표시)
    @Local private var autoReboot = true
    @Local private var resume = false
    @Local private var repartition = false

    private let slotNames = ["BL", "AP", "CP", "CSC", "USERDATA"]

    var body: some View {
        HSplitView {
            // 왼쪽: 펌웨어 슬롯 / 옵션 (창이 작아도 잘리지 않게 스크롤)
            ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("펌웨어 (.tar / .tar.md5)").font(.headline)
                    Spacer()
                    Button("폴더/ZIP 선택…") { pickBundle() }.disabled(r.busy)
                    Button("모두 비우기") { clearFirmware() }
                        .disabled(r.busy || (slots.isEmpty && pit == nil && workDir == nil))
                        .help("선택한 펌웨어와 압축을 푼 임시 파일을 비웁니다. 원본 파일은 지우지 않습니다.")
                }
                Text("펌웨어 폴더나 ZIP을 통째로, 또는 BL/AP/CP/CSC 파일을 끌어다 놓으면 이름으로 자동 배치됩니다.")
                    .font(.caption).foregroundColor(.secondary)
                ForEach(slotNames, id: \.self) { s in slotRow(s) }
                if let c = slots["CSC"], mayWipeData(c) {
                    Text("⚠ HOME_CSC가 아닌 CSC는 기기 데이터를 초기화할 수 있습니다. 데이터를 유지하려면 HOME_CSC 파일을 넣으세요.")
                        .font(.caption).foregroundColor(.orange)
                }
                HStack {
                    Text("PIT").font(.system(.body, design: .monospaced)).frame(width: 84, alignment: .leading)
                    Text(pit?.lastPathComponent ?? "자동 (CSC 안의 .pit → 없으면 기기에서 읽음)")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundColor(pit == nil ? .secondary : .primary)
                    Spacer()
                    Button("선택") { if let u = pickFiles(multiple: false, exts: ["pit"]).first { pit = u } }
                    if pit != nil { Button("✕") { pit = nil } }
                }
                Button("① 압축 풀기 + 파티션 자동 매핑") { Task { await prepare() } }
                    .disabled(slots.isEmpty || r.busy)

                Divider()
                Text("옵션").font(.headline)
                Toggle("완료 후 자동 재부팅", isOn: $autoReboot)
                Toggle("이전 세션 이어서 (--resume)", isOn: $resume)
                Toggle("리파티션 (--repartition) — 위험, 필요할 때만", isOn: $repartition)

                Divider()
                HStack {
                    Button("Download 모드 감지") { Task { await r.run("heimdall", ["detect"]) } }
                    Button("기기 PIT 보기") {
                        Task {
                            let res = await r.run("heimdall", ["print-pit", "--no-reboot"] + (resume ? ["--resume"] : []))
                            if res.code == 0 { resume = true }
                        }
                    }
                }
                .disabled(r.busy)
                Text("Download 모드: 전원+볼륨 하 (기종별 상이) 또는 '기기' 탭의 Download 모드 재부팅.")
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 400)
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                loadDropped(providers) { urls in assignDropped(urls) }
                return true
            }

            // 오른쪽: 플래시 목록
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("플래시 목록").font(.headline)
                    Spacer()
                    Button("이미지 수동 추가…") { addManual() }
                    Button("목록 비우기") { clearList() }
                        .disabled(r.busy || (entries.isEmpty && unmatched.isEmpty))
                        .help("수동으로 추가한 이미지까지 목록에서 모두 뺍니다. 왼쪽 펌웨어 선택과 원본 파일은 그대로 둡니다.")
                    Button("임시 파일 정리") { cleanup() }.disabled(workDir == nil || r.busy)
                }
                List {
                    ForEach($entries) { $e in
                        HStack {
                            Toggle("", isOn: $e.enabled).labelsHidden()
                            TextField("파티션", text: $e.partition)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 140)
                            Text(e.source).font(.caption).foregroundColor(.secondary)
                            Text(e.file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(sizeString(e.file)).foregroundColor(.secondary)
                            Button {
                                let id = e.id
                                entries.removeAll { $0.id == id }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if !unmatched.isEmpty {
                    Text("PIT에 없어 제외된 파일: " + unmatched.joined(separator: ", "))
                        .font(.caption).foregroundColor(.orange).lineLimit(3)
                }
                HStack {
                    Text("파티션 이름은 PIT의 Partition Name과 같아야 합니다 (예: BOOT, RECOVERY, SUPER).")
                        .font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("② 플래시 시작") { Task { await flash() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(entries.filter(\.enabled).isEmpty || r.busy)
                }
            }
            .padding()
            .frame(minWidth: 460)
        }
    }

    @ViewBuilder
    private func slotRow(_ s: String) -> some View {
        HStack {
            Text(s).font(.system(.body, design: .monospaced)).frame(width: 84, alignment: .leading)
            Text(slots[s]?.lastPathComponent ?? "—")
                .lineLimit(1).truncationMode(.middle)
                .foregroundColor(slots[s] == nil ? .secondary : .primary)
            Spacer()
            Button("선택") {
                if let u = pickFiles(multiple: false, exts: ["tar", "md5"]).first { slots[s] = u }
            }
            if slots[s] != nil { Button("✕") { clearSlot(s) }.disabled(r.busy) }
        }
    }

    private func pickBundle() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip, .folder]
        panel.prompt = "불러오기"
        if panel.runModal() == .OK { assignDropped(panel.urls) }
    }

    private func assignDropped(_ urls: [URL]) {
        guard !r.busy else { return }
        Task { await importFirmware(urls) }
    }

    private func importFirmware(_ urls: [URL]) async {
        r.begin()
        defer { r.end() }
        var loose: [URL] = []
        for u in urls {
            if isFolder(u) {
                r.append("\n▶ 폴더에서 펌웨어 찾는 중: \(u.lastPathComponent)\n")
                let found = await Task.detached { scanFirmwareFolder(u) }.value
                let c = chooseFirmware(found.map(\.path))
                let zips = found.filter { $0.pathExtension.lowercased() == "zip" }
                if c.picked.isEmpty && c.ambiguous.isEmpty && zips.count == 1 {
                    await importZip(zips[0])
                } else {
                    apply(c, from: u.lastPathComponent) { URL(fileURLWithPath: $0) }
                }
            } else if u.pathExtension.lowercased() == "zip" {
                await importZip(u)
            } else if u.pathExtension.lowercased() == "pit" {
                pit = u
            } else {
                loose.append(u)
            }
        }
        if !loose.isEmpty {
            // 낱개 파일은 해당 칸만 바꾸고 나머지는 유지
            let c = chooseFirmware(loose.map(\.path))
            for (s, p) in c.picked { slots[s] = URL(fileURLWithPath: p) }
            describe(c)
            if c.picked.isEmpty && c.ambiguous.isEmpty {
                r.append("\nℹ 파일 이름으로 종류를 알 수 없습니다. 맞는 칸의 '선택' 버튼으로 직접 넣으세요.\n")
            }
        }
        pruneZipDirs()
    }

    /// 폴더/ZIP은 한 벌로 보고 전체 칸을 교체 (이전 펌웨어와 섞이지 않게)
    private func apply(_ c: (picked: [String: String], ambiguous: [String: [String]], preferredHome: Bool),
                       from name: String, _ url: (String) -> URL) {
        guard !c.picked.isEmpty || !c.ambiguous.isEmpty else {
            r.append("\n❌ \(name)에서 BL/AP/CP/CSC 파일을 찾지 못했습니다.\n")
            return
        }
        slots = c.picked.mapValues(url)
        let names = slotNames.filter { c.picked[$0] != nil }
        r.append("\n✔ \(name): \(names.isEmpty ? "자동으로 채운 칸 없음" : names.joined(separator: ", ") + " 칸을 채웠습니다")\n")
        describe(c)
    }

    private func describe(_ c: (picked: [String: String], ambiguous: [String: [String]], preferredHome: Bool)) {
        if c.preferredHome { r.append("ℹ CSC와 HOME_CSC가 함께 있어 데이터를 유지하는 HOME_CSC를 선택했습니다.\n") }
        for s in slotNames {
            guard let names = c.ambiguous[s] else { continue }
            r.append("⚠ \(s) 파일이 여러 개라 자동으로 고르지 않았습니다. 직접 선택하세요: \(names.joined(separator: ", "))\n")
        }
    }

    private func importZip(_ zip: URL) async {
        r.append("\n▶ ZIP 확인 중: \(zip.lastPathComponent)\n")
        let listing = await r.run("/usr/bin/tar", ["-tf", zip.path], captureOnly: true)
        if r.stopRequested { return }
        let c = chooseFirmware(listing.output.split(whereSeparator: \.isNewline).map(String.init))
        guard !c.picked.isEmpty else {
            r.append("\n❌ \(zip.lastPathComponent)에서 넣을 펌웨어를 고르지 못했습니다.\n")
            describe(c)
            return
        }
        let free = (try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        if free > 0 && free < fileSize(zip) {
            r.append("\n❌ 디스크 공간이 부족합니다. ZIP을 풀려면 최소 \(sizeString(zip))가 필요합니다.\n")
            return
        }
        let dir: URL
        do {
            dir = try r.makeTempDir("heimdall-zip-")
        } catch {
            r.append("임시 폴더 생성 실패: \(error.localizedDescription)\n")
            return
        }
        // 필요한 파일만 풀기. tar는 이름을 패턴으로 해석하므로 특수문자를 이스케이프
        let patterns = c.picked.values.sorted().map { name in
            name.map { "\\*?[]".contains($0) ? "\\\($0)" : String($0) }.joined()
        }
        r.append("▶ ZIP에서 펌웨어 \(patterns.count)개 꺼내는 중… (용량에 따라 몇 분 걸릴 수 있음)\n")
        let res = await r.run("/usr/bin/tar", ["-xvf", zip.path, "-C", dir.path] + patterns)
        guard res.code == 0, !r.stopRequested else {
            r.removeTempDir(dir)
            r.append(r.stopRequested ? "\n■ ZIP 풀기를 중지했습니다. 기존 선택은 그대로입니다.\n"
                                     : "\n❌ ZIP을 풀지 못했습니다. 파일 손상이나 디스크 공간 부족일 수 있습니다.\n")
            return
        }
        zipDirs.append(dir)
        apply(c, from: zip.lastPathComponent) { dir.appendingPathComponent($0) }
    }

    /// 더 이상 어느 칸에서도 쓰지 않는 ZIP 임시 폴더를 삭제
    private func pruneZipDirs() {
        for d in zipDirs where !slots.values.contains(where: { $0.path.contains("/\(d.lastPathComponent)/") }) {
            r.removeTempDir(d)
            zipDirs.removeAll { $0 == d }
        }
    }

    private func addManual() {
        for u in pickFiles(multiple: true, exts: []) {
            var base = u.deletingPathExtension()
            if base.pathExtension.lowercased() == "img" { base = base.deletingPathExtension() }
            entries.append(FlashEntry(partition: base.lastPathComponent.uppercased(), file: u))
            if u.pathExtension.lowercased() == "lz4" {
                r.append("⚠ \(u.lastPathComponent): lz4 압축 이미지는 그대로 플래시할 수 없습니다. 펌웨어 슬롯으로 넣어 자동 해제하세요.\n")
            }
        }
    }

    /// 슬롯 하나를 비우고, 그 펌웨어에서 푼 항목과 임시 파일도 제거 (원본 파일은 그대로)
    private func clearSlot(_ s: String) {
        slots[s] = nil
        pruneZipDirs()
        preparedSlots[s] = nil
        md5Warnings[s] = nil
        entries.removeAll { $0.source == s }
        guard let dir = workDir else { return }
        let sub = dir.appendingPathComponent(s)
        if let p = detectedPit, p.path.contains("/\(dir.lastPathComponent)/\(s)/") { detectedPit = nil }
        try? FileManager.default.removeItem(at: sub)
    }

    /// 플래시 목록 전체를 비우고 압축을 푼 임시 파일도 삭제. 펌웨어 선택은 유지해 ①로 다시 만들 수 있음
    private func clearList() {
        cleanup()
        entries = []
        unmatched = []
        r.append("\n플래시 목록을 비웠습니다. 원본 파일은 그대로 있습니다.\n")
    }

    /// 선택한 펌웨어와 PIT, 압축을 푼 항목을 모두 비움. 수동으로 추가한 이미지는 유지
    private func clearFirmware() {
        cleanup()
        entries.removeAll { $0.source != "수동" }
        slots = [:]
        pruneZipDirs()
        pit = nil
        r.append("\n펌웨어 선택을 모두 비웠습니다. 원본 파일은 그대로 있습니다.\n")
    }

    private func cleanup() {
        guard let dir = workDir else { return }
        entries.removeAll { $0.source != "수동" || $0.file.path.hasPrefix(dir.path) }
        unmatched = []
        detectedPit = nil
        preparedSlots = [:]
        md5Warnings = [:]
        r.removeTempDir(dir)
        workDir = nil
        r.append("\n🧹 임시 파일 삭제: \(dir.path)\n")
    }

    /// 준비 단계가 실패하거나 중지되면 덜 풀린 파일이 플래시되지 않도록 모두 버림
    private func abortPrepare(_ reason: String) {
        cleanup()
        r.append(r.stopRequested
            ? "\n■ 준비를 중지했습니다. 플래시 목록에 추가된 파일은 없습니다.\n"
            : "\n❌ \(reason)\n   안전을 위해 준비를 중단했습니다. 플래시 목록에 추가된 파일은 없습니다.\n")
    }

    private func prepare() async {
        r.begin()
        defer { r.end() }
        cleanup()
        let chosen = slots
        let dir: URL
        do {
            dir = try r.makeTempDir("heimdall-")
        } catch {
            r.append("임시 폴더 생성 실패: \(error.localizedDescription)\n")
            return
        }
        workDir = dir

        for s in slotNames {
            guard let u = chosen[s] else { continue }
            r.append("\n▶ \(s): \(u.lastPathComponent) MD5 확인 중…\n")
            switch await r.verifyMD5(u) {
            case .ok:
                r.append("✔ MD5 일치\n")
            case .mismatch:
                let w = "\(u.lastPathComponent): MD5가 일치하지 않습니다. 파일이 손상되었거나 수정되었습니다."
                md5Warnings[s] = w
                r.append("⚠ \(w) 계속 진행합니다.\n")
            case .noTrailer:
                if u.pathExtension.lowercased() == "md5" {
                    let w = "\(u.lastPathComponent): 끝에 있어야 할 MD5 정보가 없습니다. 다운로드가 덜 되었을 수 있습니다."
                    md5Warnings[s] = w
                    r.append("⚠ \(w) 계속 진행합니다.\n")
                } else {
                    r.append("ℹ MD5 정보가 없는 .tar 파일이라 손상 여부를 확인하지 못했습니다\n")
                }
            case .cancelled:
                return abortPrepare("중지됨")
            case .unreadable(let why):
                return abortPrepare("\(u.lastPathComponent): 파일을 읽지 못했습니다 (\(why))")
            }

            // 슬롯마다 폴더를 나눠 같은 이름의 파일이 서로 덮어쓰지 않게 함
            let sub = dir.appendingPathComponent(s)
            do {
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            } catch {
                return abortPrepare("임시 폴더 생성 실패: \(error.localizedDescription)")
            }
            r.append("\n▶ \(s): 압축 해제 중… (용량에 따라 몇 분 걸릴 수 있음)\n")
            let res = await r.run("/usr/bin/tar", ["-xvf", u.path, "-C", sub.path])
            guard res.code == 0, !r.stopRequested else {
                return abortPrepare("\(u.lastPathComponent): 압축 해제 실패. 파일 손상이나 디스크 공간 부족일 수 있습니다.")
            }
        }

        for f in allFiles(dir) where f.pathExtension.lowercased() == "lz4" {
            r.append("\n▶ lz4 해제: \(f.lastPathComponent)\n")
            let res = await r.run("lz4", ["-d", "-f", "--rm", f.path, f.deletingPathExtension().path])
            guard res.code == 0, !r.stopRequested else {
                return abortPrepare("\(f.lastPathComponent): lz4 해제 실패. 파일 손상이나 디스크 공간 부족일 수 있습니다.")
            }
        }

        var pitText = ""
        let pitFile = pit ?? allFiles(dir).first { $0.pathExtension.lowercased() == "pit" }
        detectedPit = pitFile
        if let p = pitFile {
            r.append("\n▶ PIT 분석: \(p.lastPathComponent)\n")
            pitText = await r.run("heimdall", ["print-pit", "--file", p.path], captureOnly: true).output
        } else {
            r.append("\n▶ 펌웨어에 PIT가 없어 기기에서 읽습니다 (Download 모드 연결 필요)\n")
            let res = await r.run("heimdall", ["print-pit", "--no-reboot"] + (resume ? ["--resume"] : []), captureOnly: true)
            pitText = res.output
            if res.code == 0 { resume = true }
        }

        if r.stopRequested { return abortPrepare("중지됨") }

        let map = parsePit(pitText)
        if map.isEmpty {
            r.append("⚠ PIT 정보를 읽지 못했습니다. '이미지 수동 추가'로 파티션을 직접 지정하세요.\n")
        }

        var newEntries: [FlashEntry] = []
        var skipped: [String] = []
        for s in slotNames where chosen[s] != nil {
            for f in allFiles(dir.appendingPathComponent(s)) {
                let ext = f.pathExtension.lowercased()
                if ext == "pit" || ext == "lz4" || f.path.contains("/meta-data/") { continue }
                guard let part = map[f.lastPathComponent.lowercased()] else {
                    skipped.append(f.lastPathComponent)
                    continue
                }
                // 여러 펌웨어에 같은 파티션이 있으면 뒤쪽 슬롯만 켜 둠
                for i in newEntries.indices where newEntries[i].enabled && partitionKey(newEntries[i].partition) == partitionKey(part) {
                    newEntries[i].enabled = false
                    r.append("⚠ \(part) 파티션이 \(newEntries[i].source)와 \(s)에 모두 있어 \(s)의 파일을 선택했습니다. 목록에서 바꿀 수 있습니다.\n")
                }
                newEntries.append(FlashEntry(partition: part, file: f, source: s))
            }
        }
        entries.append(contentsOf: newEntries)
        unmatched = skipped
        preparedSlots = chosen
        r.append("\n✔ 매핑 \(newEntries.count)개 / 제외 \(skipped.count)개 — 목록을 확인한 뒤 ② 플래시 시작\n")
    }

    private func flash() async {
        let sel = entries.filter { $0.enabled && !$0.partition.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !sel.isEmpty else { return }

        let dups = Dictionary(grouping: sel, by: { partitionKey($0.partition) }).filter { $0.value.count > 1 }.keys.sorted()
        guard dups.isEmpty else {
            r.append("\n⚠ 같은 파티션이 두 번 이상 선택되어 있습니다: \(dups.joined(separator: ", ")). 하나만 남기고 체크를 해제하세요.\n")
            return
        }
        for e in sel {
            let size = (try? FileManager.default.attributesOfItem(atPath: e.file.path))?[.size] as? NSNumber
            guard let n = size, n.int64Value > 0 else {
                r.append("\n⚠ \(e.file.lastPathComponent) 파일이 없거나 비어 있어 플래시를 시작하지 않았습니다.\n")
                return
            }
        }

        var warnings = ""
        for s in slotNames where sel.contains(where: { $0.source == s }) {
            if let w = md5Warnings[s] { warnings += "⚠ \(w)\n\n" }
        }
        if let c = preparedSlots["CSC"], mayWipeData(c), sel.contains(where: { $0.source == "CSC" }) {
            warnings += "⚠ HOME_CSC가 아닌 CSC(\(c.lastPathComponent))가 포함되어 기기의 모든 데이터가 지워질 수 있습니다.\n\n"
        }
        if !preparedSlots.isEmpty && preparedSlots != slots {
            warnings += "⚠ ① 실행 후 펌웨어 선택이 바뀌었습니다. 바뀐 파일은 아래 목록에 반영되지 않았습니다.\n\n"
        }
        let list = sel.map { "\($0.partition) ← \($0.file.lastPathComponent)" }.joined(separator: "\n")
        guard confirm("플래시를 진행할까요?",
                      warnings + "기기가 Download 모드로 연결되어 있어야 합니다. 진행 중에는 케이블을 뽑지 마세요.\n\n" + list) else { return }

        var args = ["flash"]
        if repartition {
            guard let p = pit ?? detectedPit else {
                r.append("⚠ 리파티션에는 PIT 파일이 필요합니다.\n")
                return
            }
            args += ["--repartition", "--pit", p.path]
        }
        for e in sel {
            args += ["--" + e.partition.trimmingCharacters(in: .whitespaces), e.file.path]
        }
        if !autoReboot { args.append("--no-reboot") }
        if resume { args.append("--resume") }

        Notifier.prepare()
        r.critical = true
        r.startFlash(sel.map { (partition: $0.partition, size: fileSize($0.file)) })
        let res = await r.run("heimdall", args)
        r.finishFlash()
        r.critical = false
        Notifier.post(res.code == 0 ? "플래시 완료" : "플래시 실패",
                      res.code == 0 ? "파티션 \(sel.count)개를 모두 썼습니다." : "앱의 로그에서 원인을 확인하세요.")
        NSApp.requestUserAttention(.informationalRequest)
        if res.code == 0 {
            r.append("\n✅ 플래시 완료\n")
            resume = !autoReboot
        } else {
            r.append("\n❌ 플래시 실패 (종료 코드 \(res.code)). 케이블/포트를 바꾸거나 기기를 다시 Download 모드로 진입한 뒤 재시도하세요.\n")
        }
    }
}
