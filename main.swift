// OllamaBar — нативный менеджер локального Ollama-сервера для macOS.
// Одно окно без табов: секции со скроллом. Живой трекинг активной генерации
// по маркерам server.log (init_sampler → print_timing → all slots are idle).
// Лог в интерфейсе очищается: показывается только msg=..., домашний путь — `~`.

import SwiftUI
import AppKit

// MARK: - Модели данных (ответы Ollama API)

struct TagDetails: Decodable {
    let family: String?
    let parameter_size: String?
    let quantization_level: String?
}

struct TagModel: Decodable {
    let name: String
    let model: String?
    let size: Int64
    let details: TagDetails?
}

struct TagsResponse: Decodable {
    let models: [TagModel]
}

struct PsModel: Decodable {
    let name: String
    let model: String?
    let size_vram: Int64
    let context_length: Int
    let expires_at: String?
    let digest: String?
}

struct PsResponse: Decodable {
    let models: [PsModel]
}

struct VersionResponse: Decodable {
    let version: String
}

struct ReqEvent: Identifiable, Equatable {
    let id = UUID()
    let time: String
    let status: String
    let dur: String
    let path: String
}

struct GenStats: Equatable {
    let tokens: Int
    let tps: Double
    let when: Date
}

// Строка лога, разобранная по типу для подсветки и выравнивания
struct LogEntry: Identifiable {
    let id: Int
    enum Kind {
        case gin(time: String, status: String, dur: String, verb: String, path: String, mute: Bool)
        case promptEval(tokens: Int, tps: Double)
        case decode(tokens: Int, tps: Double)
        case idle
        case taskStart
        case plain(text: String, muted: Bool, level: String)
    }
    let kind: Kind
}

// Итог по строке скорости из лога (время строки определить нельзя — хвост без даты,
// поэтому «когда» = момент, когда приложение увидело строку).
struct SpeedEvent: Identifiable {
    let id = UUID()
    let tokens: Int
    let tps: Double
    let startedAt: Date      // время старта сегмента (по маркеру в логе)
    let seenAt: Date
}

// MARK: - Состояние приложения

@MainActor
final class AppState: ObservableObject {
    @Published var serverUp = false
    @Published var serverVersion = ""
    @Published var models: [TagModel] = []
    @Published var loaded: [PsModel] = []
    @Published var requests: [ReqEvent] = []
    @Published var logEntries: [LogEntry] = []
    @Published var loadingModels: Set<String> = []   // модели в процессе загрузки
    @Published var serverBusy = false                // идёт запуск или остановка сервера

    // Активная генерация
    @Published var generating = false
    @Published var genElapsed: Double = 0            // сек с момента старта
    @Published var lastGen: SpeedEvent?              // последняя завершённая генерация
    @Published var lastPrefill: SpeedEvent?

    private var timer: Timer?
    private let isoFrac: ISO8601DateFormatter
    private let isoPlain: ISO8601DateFormatter
    private var genStart: Date?
    private var busyMarkerSeen = false

    nonisolated static let logPath: String = NSHomeDirectory() + "/.ollama/logs/server.log"
    // Маркеры llama.cpp в server.log
    nonisolated static let markerStart = "init_sampler"          // задача стартовала
    nonisolated static let markerIdle = "all slots are idle"    // все задачи завершены
    nonisolated static let baseURL = URL(string: "http://127.0.0.1:11434")!
    nonisolated static let ginRe = try! NSRegularExpression(
        pattern: #"^\[GIN\] \d{4}/\d{2}/\d{2} - (\d{2}:\d{2}:\d{2}) \|\s+(\d+) \|\s+([\d.]+\S*) \|"#)
    nonisolated static let speedRe = try! NSRegularExpression(
        pattern: #"(prompt eval time|eval time)\s*=\s*[\d.]+ ms /\s+(\d+) tokens.*?([\d.]+) tokens per second"#)

    init() {
        isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        refresh()
        // Лог и таймеры — раз в секунду; HTTP-статусы дергать так часто не нужно
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        startShotModeIfNeeded()
        headlessActionIfNeeded()
    }

    // OllamaBar --stop | --start — выполнить действие с сервером и выйти.
    // Пригодилось для проверки остановки без кликов по интерфейсу и годится
    // в скриптах.
    private func headlessActionIfNeeded() {
        let args = CommandLine.arguments
        if args.contains("--stop") {
            stopServer { stopped in
                print(stopped ? "OllamaBar: сервер остановлен" : "OllamaBar: сервер не остановился")
                exit(stopped ? 0 : 1)
            }
        } else if args.contains("--start") {
            startServer { up in
                print(up ? "OllamaBar: сервер запущен" : "OllamaBar: сервер не поднялся")
                exit(up ? 0 : 1)
            }
        }
    }

    // MARK: Съёмка кадров интерфейса для документации
    // Запуск: OllamaBar --shot <путь.png> [--size 840x1000] [--when ready|busy]
    //         [--appearance dark|light]
    // Кадр рендерится самим приложением (ImageRenderer), поэтому разрешение
    // «Запись экрана» не требуется.

    private func argValue(_ name: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    private func startShotModeIfNeeded() {
        guard let path = argValue("--shot") else { return }
        let when = argValue("--when") ?? "ready"
        let appearance = argValue("--appearance")
        let size = (argValue("--size") ?? "840x1000")
            .split(separator: "x").compactMap { Int($0) }
        let shotSize = CGSize(width: CGFloat(size.first ?? 840),
                              height: CGFloat(size.last ?? 1000))
        Task { @MainActor in
            switch appearance {
            case "dark": NSApp?.appearance = NSAppearance(named: .darkAqua)
            case "light": NSApp?.appearance = NSAppearance(named: .aqua)
            default: break
            }
            // ждём наполнения состояния (модели, лог) либо активной генерации;
            // для кадра генерации выдерживаем несколько секунд, чтобы таймер
            // показал содержательное значение, а не 0.0
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if when == "busy" {
                    if generating && genElapsed > 4 { break }
                } else if serverUp && !models.isEmpty && !logEntries.isEmpty {
                    break
                }
            }
            renderShot(to: path, size: shotSize, appearance: appearance)
            NSApplication.shared.terminate(nil)
        }
    }

    // Кадр собирается в собственном невидимом окне: окно никогда не выходит
    // на экран, контент рисуется напрямую в битмап (cacheDisplay), поэтому
    // разрешение «Запись экрана» не нужно.
    @MainActor
    func renderShot(to path: String, size: CGSize, appearance: String?) {
        let rect = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let window = NSWindow(contentRect: rect,
                              styleMask: [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        switch appearance {
        case "dark": window.appearance = NSAppearance(named: .darkAqua)
        case "light": window.appearance = NSAppearance(named: .aqua)
        default: break
        }
        let hosting = NSHostingView(rootView: DashboardView().environmentObject(self))
        hosting.frame = rect
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        // Retina-кадр: битмап в 2 раза больше логических точек, но с тем же
        // размером в пунктах — SwiftUI отрисует текст в 2x без изменения вёрстки
        let pxSize = NSSize(width: size.width * 2, height: size.height * 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(pxSize.width), pixelsHigh: Int(pxSize.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else {
            FileHandle.standardError.write("OllamaBar: не удалось создать битмап кадра\n".data(using: .utf8)!)
            return
        }
        rep.size = size
        hosting.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write("OllamaBar: не удалось кодировать кадр в PNG\n".data(using: .utf8)!)
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            FileHandle.standardError.write("OllamaBar: запись кадра: \(error)\n".data(using: .utf8)!)
        }
    }

    deinit { timer?.invalidate() }

    // Каждую секунду: лёгкий лог-тап + HTTP-опрос каждые 2-й тик
    private var tickCount = 0
    func tick() {
        tickCount += 1
        parseLogTail()
        if generating, let start = genStart {
            genElapsed = Date().timeIntervalSince(start)
        }
        if tickCount % 2 == 0 || !serverUp {
            refreshStatus()
        }
    }

    // MARK: HTTP

    nonisolated private func http(_ path: String, method: String = "GET", body: Data? = nil,
                                  then: @escaping @MainActor (Data?) -> Void) {
        var req = URLRequest(url: Self.baseURL.appendingPathComponent(path), timeoutInterval: 3)
        req.httpMethod = method
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let d = data
            Task { @MainActor in then(d) }
        }.resume()
    }

    // MARK: Действия с сервером
    //
    // Специально без AppleScript: `osascript -e 'quit app "Ollama"'` требует
    // разрешения «Автоматизация» (TCC), которого у приложения с ad-hoc подписью
    // нет, а отказ TCC возвращает молча — кнопка «не работает» без единой ошибки.
    // Здесь только пути, которым TCC не нужен: запуск через LaunchServices,
    // остановка штатным quit с страховочной лесенкой сигналов.

    func startServer(completion: ((Bool) -> Void)? = nil) {
        serverBusy = true
        Task { @MainActor in
            if let url = AppState.ollamaAppURL() {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = false
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                } catch {
                    FileHandle.standardError.write("OllamaBar: запуск Ollama не удался: \(error)\n".data(using: .utf8)!)
                }
            } else if let cli = AppState.ollamaCLI() {
                spawnServe(cli)     // GUI-приложения нет — поднимаем CLI-сервер
            }
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if await AppState.serverAnswers() { break }
            }
            // Ответ берём своим прогоном, а не из serverUp: refreshStatus асинхронный
            // и к этому моменту ещё не успевает обновить состояние
            let up = await AppState.serverAnswers()
            refreshStatus()
            serverBusy = false
            completion?(up)
        }
    }

    func stopServer(completion: ((Bool) -> Void)? = nil) {
        serverBusy = true
        Task { @MainActor in
            let app = AppState.runningOllamaApp()
            app?.terminate()        // штатное завершение GUI-приложения
            // Лесенка: дать долюсекунды, потом SIGTERM, потом SIGKILL — и по
            // приложению, и по `ollama serve`: при запуске из терминала это
            // отдельный процесс, у него своего quit-обработчика может не быть.
            var signal: Int32 = SIGTERM
            var stillUp = true
            for attempt in 0..<6 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                stillUp = await AppState.serverAnswers()
                if !stillUp { break }
                if let app, kill(app.processIdentifier, 0) == 0 { kill(app.processIdentifier, signal) }
                if let serveChild, serveChild.isRunning { serveChild.terminate() }
                for pid in AppState.servePIDs() { kill(pid, signal) }
                if attempt >= 2 { signal = SIGKILL }
            }
            refreshStatus()
            serverBusy = false
            completion?(!stillUp)
        }
    }

    private var serveChild: Process?

    // CLI-сервер, запущенный нами: логи в отдельный файл, чтобы не порвать
    // GUI-лог, который читает интерфейс
    private func spawnServe(_ path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["serve"]
        let logPath = (NSHomeDirectory() as NSString).appendingPathComponent(".ollama/logs/ollamabar-serve.log")
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
            p.standardOutput = fh
            p.standardError = fh
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do {
            try p.run()
            serveChild = p
        } catch {
            FileHandle.standardError.write("OllamaBar: не удалось запустить \(path): \(error)\n".data(using: .utf8)!)
        }
    }

    // Отвечает ли сервер. Отсутствие ответа — это и есть ответ «сервер не работает».
    nonisolated private static func serverAnswers() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/version"), timeoutInterval: 2)
        req.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    nonisolated static let ollamaBundleID = "com.electron.ollama"

    nonisolated private static func runningOllamaApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == ollamaBundleID }
    }

    nonisolated private static func ollamaAppURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: ollamaBundleID)
    }

    nonisolated private static func ollamaCLI() -> String? {
        ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/usr/bin/ollama"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated private static func servePIDs() -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "ollama serve"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return [] }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    func loadModel(_ name: String) {
        let body = try? JSONSerialization.data(withJSONObject: ["model": name, "prompt": "", "keep_alive": "30m"])
        loadingModels.insert(name)   // спиннер «Загружается…» до ответа API
        http("/api/generate", method: "POST", body: body) { [weak self] _ in
            self?.loadingModels.remove(name)
            self?.refresh()
        }
    }

    func ejectModel(_ name: String) {
        let body = try? JSONSerialization.data(withJSONObject: ["model": name, "prompt": "", "keep_alive": 0])
        http("/api/generate", method: "POST", body: body) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.refresh() }
        }
    }

    nonisolated private static func shell(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run() } catch {
            FileHandle.standardError.write("OllamaBar: \(path) не стартовал: \(error)\n".data(using: .utf8)!)
        }
    }

    // MARK: Опрос

    func refresh() {
        refreshStatus()
    }

    private func refreshStatus() {
        http("/api/version") { [weak self] data in
            guard let self else { return }
            if let data, let v = try? JSONDecoder().decode(VersionResponse.self, from: data) {
                self.serverUp = true
                self.serverVersion = v.version
            } else {
                self.serverUp = false
                self.serverVersion = ""
                self.loaded = []
                self.generating = false
            }
        }
        http("/api/tags") { [weak self] data in
            if let data, let r = try? JSONDecoder().decode(TagsResponse.self, from: data) {
                self?.models = r.models.sorted { $0.name < $1.name }
            } else {
                self?.models = []
            }
        }
        http("/api/ps") { [weak self] data in
            if let data, let r = try? JSONDecoder().decode(PsResponse.self, from: data) {
                self?.loaded = r.models
                // модель реально в памяти — спиннер загрузки больше не нужен
                self?.loadingModels.subtract(Set(r.models.map { $0.name }))
            } else {
                self?.loaded = []
            }
        }
    }

    // MARK: Парсинг хвоста server.log

    nonisolated private static func readTail(_ path: String, bytes: Int) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size: UInt64 = (try? fh.seekToEnd()) ?? 0
        let want = UInt64(bytes)
        let start = size > want ? size - want : 0
        fh.seek(toFileOffset: start)
        guard let data = try? fh.read(upToCount: Int(size - start)) else { return [] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var parts = text.components(separatedBy: "\n")
        // при чтении хвоста по байтам первая «строка» — обрывок из середины
        // настоящей строки: без отсечки он попадал и в лог, и в самый верх кадра
        if start > 0, !parts.isEmpty { parts.removeFirst() }
        return parts
    }

    // путь из хвоста [GIN]-строки вида: GET      "/api/tags"
    nonisolated private static func quotedPath(_ tail: String) -> String {
        let parts = tail.components(separatedBy: "\"")
        return parts.count >= 2 ? parts[1] : ""
    }

    // Разбор одной строки лога в тип для отрисовки
    nonisolated private static func parseLine(_ idx: Int, _ line: String) -> LogEntry {
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        // [GIN] 2026/12/06 - 16:07:55 | 200 | 12.63ms | 127.0.0.1 | GET "/api/tags"
        if let m = ginRe.firstMatch(in: line, range: full) {
            let time = ns.substring(with: m.range(at: 1))
            let status = ns.substring(with: m.range(at: 2))
            let dur = ns.substring(with: m.range(at: 3))
            let tail = ns.substring(from: min(m.range.upperBound, ns.length))
            let verb = tail.contains("POST") ? "POST" : "GET"
            let path = quotedPath(tail)
            // собственные опросы рисуем приглушённо
            let mute = verb == "GET" && (path.hasPrefix("/api/version")
                || path.hasPrefix("/api/ps") || path.hasPrefix("/api/tags"))
            return LogEntry(id: idx, kind: .gin(time: time, status: status, dur: dur, verb: verb, path: path, mute: mute))
        }
        if line.contains(markerIdle) { return LogEntry(id: idx, kind: .idle) }
        if line.contains(markerStart) { return LogEntry(id: idx, kind: .taskStart) }
        if let m = speedRe.firstMatch(in: line, range: full) {
            let kind = ns.substring(with: m.range(at: 1))
            let tokens = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let tps = Double(ns.substring(with: m.range(at: 3))) ?? 0
            if kind == "prompt eval time" {
                return LogEntry(id: idx, kind: .promptEval(tokens: tokens, tps: tps))
            }
            return LogEntry(id: idx, kind: .decode(tokens: tokens, tps: tps))
        }
        // Служебные строки Ollama: берём только значение msg="…". Всё, что идёт
        // после него (дамп env, пути модели), в интерфейс не попадает — там
        // домашний каталог пользователя и переменные окружения.
        var text = line
        var level = ""
        if let r = line.range(of: "level=") {
            level = String(line[r.upperBound...].prefix(while: \.isLetter))
        }
        if let r = line.range(of: "msg=\"") {
            let rest = line[r.upperBound...]
            if let q = rest.firstIndex(of: "\"") {
                text = String(rest[..<q])
            } else {
                text = String(rest.prefix(140))
            }
        } else if let r = line.range(of: "msg=") {
            text = String(line[r.upperBound...])
        }
        // домашний путь в явном виде не показываем
        text = text.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return LogEntry(id: idx, kind: .plain(text: text,
                                             muted: text.contains("listening on"),
                                             level: level))
    }

    func parseLogTail() {
        let lines = AppState.readTail(AppState.logPath, bytes: 400_000)

        // Лог для секции: разобранные строки для подсветки и выравнивания
        let raw = Array(lines.filter { !$0.isEmpty }.suffix(120))
        logEntries = raw.enumerated().map { idx, line in Self.parseLine(idx, line) }

        // 1) Активность: идти с конца, ищем последний маркер.
        //    idle ПОСЛЕ старта → простаивает; старт ПОСЛЕ idle → генерация идёт.
        // идём с конца хвоста; первый встреченный маркер — самый свежий:
        // init_sampler → задача стартовала (генерация идёт),
        // all slots are idle → всё завершено (простой).
        var busy = false
        for line in lines.reversed() {
            if line.contains(AppState.markerIdle) {
                busy = false
                break
            }
            if line.contains(AppState.markerStart) {
                busy = true
                break
            }
        }
        if busy && !busyMarkerSeen {
            genStart = Date()
            genElapsed = 0
        }
        generating = busy
        busyMarkerSeen = busy

        // 2) Запросы: [GIN] 2026/12/06 - 16:07:55 | 200 |  12.63ms | 127.0.0.1 | GET "/api/tags"
        var reqs: [ReqEvent] = []
        let ginPattern = Self.ginRe
        for line in lines {
            let ns = line as NSString
            if let m = ginPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let tail = ns.substring(from: min(m.range.upperBound, ns.length))
                let verb = tail.contains("POST") ? "POST " : (tail.contains("GET") ? "GET " : "")
                let pathPart = Self.quotedPath(tail)
                // собственные пустые опросы load/eject не показываем как «запросы»
                if pathPart.contains("/api/version") || pathPart.contains("/api/ps")
                    || pathPart.contains("/api/tags") { continue }
                reqs.append(ReqEvent(time: ns.substring(with: m.range(at: 1)),
                                      status: ns.substring(with: m.range(at: 2)),
                                      dur: ns.substring(with: m.range(at: 3)),
                                      path: verb + pathPart))
            }
        }
        requests = Array(reqs.suffix(8).reversed())

        // 3) Скорости: eval time = 1400.37 ms / 34 tokens (... 33.57 tokens per second)
        let speedPattern = Self.speedRe
        var lastDecode: SpeedEvent?
        var lastPrompt: SpeedEvent?
        for line in lines {
            let ns = line as NSString
            guard let m = speedPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let kind = ns.substring(with: m.range(at: 1))
            let tokens = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let tps = Double(ns.substring(with: m.range(at: 3))) ?? 0
            let ev = SpeedEvent(tokens: tokens, tps: tps, startedAt: Date(), seenAt: Date())
            if kind == "prompt eval time" {
                lastPrompt = ev
            } else {
                lastDecode = ev
            }
        }
        lastGen = lastDecode
        lastPrefill = lastPrompt
    }

    // MARK: Хелперы

    func isLoaded(_ name: String) -> Bool {
        loaded.contains { $0.name == name }
    }

    func vramGB(_ name: String) -> Double? {
        guard let m = loaded.first(where: { $0.name == name }) else { return nil }
        return Double(m.size_vram) / 1e9
    }

    func expires(_ name: String) -> Date? {
        guard let raw = loaded.first(where: { $0.name == name })?.expires_at else { return nil }
        return isoFrac.date(from: raw) ?? isoPlain.date(from: raw)
    }

    var totalVram: Double {
        loaded.map { Double($0.size_vram) / 1e9 }.reduce(0, +)
    }
}

extension Double {
    var gbString: String { String(format: "%.1f GB", self) }
    var tpsString: String { String(format: "%.1f", self) }
    var secString: String { String(format: "%.1f с", self) }
}

// MARK: - Главное окно: один скролл, секции

struct DashboardView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                serverCard
                activeGenCard
                modelsSection
                requestsSection
                logSection
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 620, idealHeight: 700)
    }

    // --- Сервер: статус + кнопки ---
    private var serverCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(state.serverUp ? (state.generating ? Color.orange : Color.green) : Color.red)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.serverUp ? "Сервер работает" : "Сервер остановлен")
                    .font(.headline)
                if state.serverUp {
                    Text("v\(state.serverVersion)  ·  VRAM: \(state.totalVram.gbString)  ·  в памяти: \(state.loaded.count)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if state.serverBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(state.serverUp ? "Останавливается…" : "Запускается…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if state.serverUp {
                Button("Остановить", role: .destructive) { state.stopServer() }
            } else {
                Button("Запустить сервер") { state.startServer() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // --- Активная генерация: живой таймер + скорость последнего сегмента ---
    private var activeGenCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: state.generating ? "waveform.path.ecg" : "checkmark.circle")
                    .foregroundStyle(state.generating ? .orange : .secondary)
                Text(state.generating ? "Генерация идёт" : "Простой")
                    .font(.headline)
                if state.generating {
                    Text("\(state.genElapsed.secString)")
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(.orange)
                }
                Spacer()
                if let g = state.lastGen {
                    VStack(alignment: .trailing) {
                        Text("\(g.tps.tpsString) ток/с").font(.title2.bold())
                            .foregroundStyle(.green).monospacedDigit()
                        Text("посл. генерация · \(g.tokens) ток.").font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let p = state.lastPrefill {
                Text("Prefill: \(p.tps.tpsString) ток/с (\(p.tokens) токенов)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // --- Модели ---
    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Модели").font(.title3.bold())
            ForEach(state.models, id: \.name) { m in
                HStack(spacing: 10) {
                    Image(systemName: state.isLoaded(m.name) ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                        .foregroundStyle(state.isLoaded(m.name) ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.name).font(.system(.body, design: .monospaced))
                        HStack(spacing: 8) {
                            if let q = m.details?.quantization_level { Text(q) }
                            if let p = m.details?.parameter_size { Text("\(p) п.") }
                            Text((Double(m.size) / 1e9).gbString)
                            if state.isLoaded(m.name), let v = state.vramGB(m.name) {
                                Text("в памяти: \(v.gbString)")
                            }
                            if state.isLoaded(m.name), let exp = state.expires(m.name) {
                                Text("до \(exp.formatted(date: .omitted, time: .shortened))")
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.isLoaded(m.name) {
                        Button("Выгрузить") { state.ejectModel(m.name) }
                    } else if state.loadingModels.contains(m.name) {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Загружается…").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Загрузить") { state.loadModel(m.name) }
                            .disabled(!state.serverUp)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            if state.models.isEmpty {
                Text(state.serverUp ? "Моделей нет" : "Сервер офлайн")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // --- Последние запросы ---
    private var requestsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Последние запросы").font(.title3.bold())
            if state.requests.isEmpty {
                Text("Нет").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(state.requests) { r in
                HStack(spacing: 10) {
                    Text(r.time).font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(r.dur).frame(width: 76, alignment: .trailing)
                        .font(.system(.callout, design: .monospaced))
                    Text(r.path).font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(r.status)
                        .foregroundStyle(r.status == "200" ? .green : .orange)
                        .font(.system(.callout, design: .monospaced))
                }
                .padding(.vertical, 1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // --- Лог: фиксированная высота, свой скролл ---
    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("server.log").font(.title3.bold())
                Spacer()
                Button("Открыть полностью") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: AppState.logPath))
                }
                .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(state.logEntries) { e in
                            LogRowView(entry: e)
                                .id(e.id)
                        }
                    }
                    .padding(6)
                }
                .frame(height: 170)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: state.logEntries.count) { _, _ in
                    if let last = state.logEntries.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Строка лога: подсветка и выравнивание по типу

struct LogRowView: View {
    let entry: LogEntry
    private var mono: Font { .system(.caption2, design: .monospaced) }

    var body: some View {
        switch entry.kind {
        case let .gin(time, status, dur, verb, path, mute):
            HStack(spacing: 8) {
                Text(time).frame(width: 56, alignment: .leading)
                    .foregroundStyle(.secondary)
                Text(status).frame(width: 28, alignment: .trailing)
                    .foregroundStyle(statusColor(status)).bold()
                Text(dur).frame(width: 62, alignment: .trailing)
                    .foregroundStyle(.teal)
                Text(verb).frame(width: 34, alignment: .leading)
                    .foregroundStyle(verb == "POST" ? .orange : .blue)
                Text(path).lineLimit(1).truncationMode(.middle)
            }
            .font(mono)
            .opacity(mute ? 0.4 : 1)
        case let .promptEval(tokens, tps):
            HStack(spacing: 8) {
                Text("prefill").frame(width: 56, alignment: .leading)
                    .foregroundStyle(.secondary)
                Text("\(tokens) ток.").foregroundStyle(.secondary)
                Text(String(format: "%.0f ток/с", tps)).foregroundStyle(.indigo)
            }
            .font(mono)
        case let .decode(tokens, tps):
            HStack(spacing: 8) {
                Text("генерация").frame(width: 56, alignment: .leading)
                    .foregroundStyle(.secondary)
                Text("\(tokens) ток.").foregroundStyle(.secondary)
                Text(String(format: "%.1f ток/с", tps)).foregroundStyle(.green).bold()
            }
            .font(mono)
        case .idle:
            Text("— свободно —").font(mono).foregroundStyle(.tertiary)
        case .taskStart:
            Text("→ новая задача").font(mono).foregroundStyle(.orange)
        case let .plain(text, muted, level):
            HStack(spacing: 8) {
                Text(levelLabel(level)).frame(width: 34, alignment: .leading)
                    .foregroundStyle(levelColor(level))
                Text(text)
                    .foregroundStyle(muted ? Color.secondary : levelColor(level))
                    .lineLimit(1).truncationMode(.tail)
            }
            .font(mono)
        }
    }

    // для INFO подпись не рисуем — она только шумит в узкой колонке
    private func levelLabel(_ level: String) -> String {
        switch level {
        case "WARN": "warn"
        case "ERROR": "err"
        default: ""
        }
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "ERROR": .red
        case "WARN": .orange
        default: .primary
        }
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "200", "201": .green
        case "404", "400": .orange
        default: s.hasPrefix("5") ? .red : .secondary
        }
    }
}

// MARK: - Трей

struct TrayMenuView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack {
            if state.serverUp {
                Text(state.generating
                     ? "Ollama v\(state.serverVersion) — генерация идёт (\(state.genElapsed.secString))"
                     : "Ollama v\(state.serverVersion) — работает")
            } else {
                Text("Ollama — остановлен")
            }
            Divider()
            if state.serverUp {
                Button("Остановить сервер") { state.stopServer() }
                if !state.loaded.isEmpty {
                    Divider()
                    ForEach(state.loaded, id: \.name) { m in
                        Button("Выгрузить \(m.name)") { state.ejectModel(m.name) }
                    }
                }
                Divider()
                ForEach(state.models.filter { !state.isLoaded($0.name) }, id: \.name) { m in
                    if state.loadingModels.contains(m.name) {
                        Text("«\(m.name)» загружается…").font(.caption)
                    } else {
                        Button("Загрузить \(m.name)") { state.loadModel(m.name) }
                    }
                }
            } else {
                Button("Запустить сервер") { state.startServer() }
            }
            Divider()
            Button("Показать окно") { openWindow(id: "main") }
            Button("Открыть полный лог") {
                NSWorkspace.shared.open(URL(fileURLWithPath: AppState.logPath))
            }
            Divider()
            Button("Завершить OllamaBar") { NSApplication.shared.terminate(nil) }
        }
    }
}

// MARK: - Точка входа

@main
struct OllamaBarApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("Ollama Bar", id: "main") {
            DashboardView()
                .environmentObject(state)
        }

        MenuBarExtra {
            TrayMenuView()
                .environmentObject(state)
        } label: {
            BarDot(state: state)
        }
    }
}

// Индикатор в статус-баре: цветная точка в истинном цвете (не template),
// зелёная — сервер работает, оранжевая — идёт генерация, красная — остановлен.
struct BarDot: View {
    @ObservedObject var state: AppState

    var body: some View {
        Image(nsImage: dot)
            .accessibilityLabel(state.serverUp
                ? (state.generating ? "Ollama: генерация идёт" : "Ollama: сервер работает")
                : "Ollama: сервер остановлен")
    }

    private var color: NSColor {
        if !state.serverUp { return .systemRed }
        if state.generating { return .systemOrange }
        return .systemGreen
    }

    private var dot: NSImage {
        let s = NSSize(width: 16, height: 16)
        let img = NSImage(size: s)
        img.lockFocus()
        let rect = NSRect(x: 3, y: 3, width: 10, height: 10)
        if state.serverUp {
            NSColor.white.setStroke()
            let ring = NSBezierPath(ovalIn: rect)
            ring.lineWidth = 0.8
            ring.stroke()
        }
        color.setFill()
        NSBezierPath(ovalIn: state.serverUp
            ? rect.insetBy(dx: 1.2, dy: 1.2)
            : rect).fill()
        img.unlockFocus()
        img.isTemplate = false   // иначе меню-бар перекрасит в монохром
        return img
    }
}
