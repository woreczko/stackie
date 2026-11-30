import AppKit
import MetricKit

/// Raporty błędów (Michał, 2026-11-30), na wzór Suflera.
/// Awarie podaje sam system (MetricKit): po wyłączeniu się Stackie przy następnym starcie dostajemy opis techniczny,
/// pytamy, czy go wysłać (albo wysyłamy od razu przy „Wysyłaj zawsze”). Ręczne zgłoszenie: ustawienia → „Zgłoś błąd”.
/// Raport idzie na serwer Stackie (serwer/src/index.ts), a ten zakłada zgłoszenie w prywatnym repozytorium
/// woreczko/stackie-bledy. Wysyłamy tylko wersję, system, model urządzenia, miejsce awarii w kodzie i słowa
/// użytkownika: nigdy treści karteczek.
final class Reports: NSObject, MXMetricManagerSubscriber {
    static let shared = Reports()
    static var server: URL {
        URL(string: ProcessInfo.processInfo.environment["STOSIK_REPORT_URL"] ?? "https://stackie.fieldtheory.workers.dev/report")!
    }

    /// „Wysyłaj zawsze, bez pytania”.
    static var sendsAutomatically: Bool {
        get { UserDefaults.standard.bool(forKey: "autoSendReports") }
        set { UserDefaults.standard.set(newValue, forKey: "autoSendReports") }
    }

    struct Report: Encodable {
        var kind: String
        var title: String
        var signature = ""
        var details = ""
        var note = ""
        /// Adres do odpowiedzi, jeśli użytkownik go podał (sugestia, zgłoszenie ręczne).
        var contact = ""
        var version = APP_VERSION
        var system = "macOS " + ProcessInfo.processInfo.operatingSystemVersionString
        var model = Reports.model
    }

    /// Przy starcie: słuchamy MetricKit; raporty z poprzednich uruchomień przychodzą od razu albo po chwili.
    func start() {
        let env = ProcessInfo.processInfo.environment
        if let sample = env["STOSIK_REPORT_SAMPLE"] {
            // test: raport zbudowany z zapisanego JSON-a MetricKit (wypisany, a z STOSIK_REPORT_SEND też wysłany)
            let data = (try? Data(contentsOf: URL(fileURLWithPath: sample))) ?? Data()
            if let r = Reports.crashReport(json: data) {
                print("TYTUŁ:", r.title); print("PODPIS:", r.signature); print(r.details.prefix(1500))
                if env["STOSIK_REPORT_SEND"] != nil { Reports.send(r) { ok in print("WYSŁANE:", ok); exit(0) }; return }
            } else { print("Nie udało się odczytać raportu.") }
            exit(0)
        }
        guard env["STOSIK_SNAP"] == nil, env["STOSIK_DIR"] == nil else { return }
        MXMetricManager.shared.add(self)
        handle(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    // MetricKit woła to z innego wątku; wszystko obsługujemy na głównym, żeby ta sama awaria nie przeszła dwa razy
    func didReceive(_ payloads: [MXDiagnosticPayload]) { DispatchQueue.main.async { self.handle(payloads) } }

    /// Awarie, których jeszcze nie obsłużyliśmy (MetricKit potrafi podać ten sam pakiet drugi raz).
    private func handle(_ payloads: [MXDiagnosticPayload]) {
        let d = UserDefaults.standard
        let seen = d.double(forKey: "lastReportPayload")
        let fresh = payloads.filter { $0.timeStampEnd.timeIntervalSince1970 > seen }
        guard let newest = fresh.map(\.timeStampEnd).max() else { return }
        d.set(newest.timeIntervalSince1970, forKey: "lastReportPayload")
        let reports = fresh.flatMap { $0.crashDiagnostics ?? [] }
            .compactMap { Reports.crashReport(json: $0.jsonRepresentation()) }
            .prefix(5)
        guard !reports.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if Reports.sendsAutomatically { reports.forEach { Reports.send($0) } } else { Reports.ask(Array(reports)) }
        }
    }

    // MARK: Opis awarii z JSON-a MetricKit

    static func crashReport(json data: Data) -> Report? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let meta = root["diagnosticMetaData"] as? [String: Any] ?? [:]
        let exc = (meta["exceptionType"] as? Int).map(exceptionName) ?? "?"
        let sig = (meta["signal"] as? Int).map(signalName) ?? ""
        let frames = Self.frames(root["callStackTree"] as? [String: Any] ?? [:])
        // miejsca w kodzie Stackie (bez bibliotek systemu): po nich rozpoznajemy tę samą awarię
        let own = frames.filter { $0.hasPrefix("Stosik") || $0.hasPrefix("Stackie") }
        let place = own.first ?? frames.first ?? ""
        var r = Report(kind: "awaria", title: ([exc, sig].filter { !$0.isEmpty }.joined(separator: " ")) + (place.isEmpty ? "" : " w " + place))
        r.signature = ([exc, sig] + own.prefix(4)).joined(separator: "|")
        if let v = meta["appVersion"] as? String { r.version = v }
        if let os = meta["osVersion"] as? String { r.system = os }
        if let dev = meta["deviceType"] as? String { r.model = dev }
        let reason = meta["terminationReason"] as? String ?? ""
        let pretty = (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        r.details = (["\(exc) \(sig)", reason, "", "Wątek awarii (od góry):"] + frames.prefix(25).map { "  " + $0 } + ["", pretty])
            .joined(separator: "\n")
        return r
    }

    /// Ramki wątku, na którym była awaria, od najgłębszej: „Stosik +0x1a2b”.
    private static func frames(_ tree: [String: Any]) -> [String] {
        let stacks = tree["callStacks"] as? [[String: Any]] ?? []
        let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first ?? [:]
        var out: [String] = []
        var level = stack["callStackRootFrames"] as? [[String: Any]] ?? []
        while let f = level.first, out.count < 60 {
            let name = f["binaryName"] as? String ?? "?"
            let off = f["offsetIntoBinaryTextSegment"] as? Int ?? 0
            out.append("\(name) +0x\(String(off, radix: 16))")
            level = f["subFrames"] as? [[String: Any]] ?? []
        }
        return out
    }

    private static func exceptionName(_ t: Int) -> String {
        [1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT",
         10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD"][t] ?? "EXC_\(t)"
    }
    private static func signalName(_ s: Int) -> String {
        [4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV"][s] ?? (s == 0 ? "" : "SIG\(s)")
    }

    private static var model: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    // MARK: Wysyłka

    static func send(_ r: Report, done: ((Bool) -> Void)? = nil) {
        var req = URLRequest(url: server)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONEncoder().encode(r)
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async { done?(ok) }
        }.resume()
    }

    // MARK: Okienka

    /// Po awarii: pytamy, czy wysłać (z miejscem na słowa użytkownika i „Wysyłaj zawsze”).
    private static func ask(_ reports: [Report]) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L("Stackie ostatnio się wyłączył")
        a.informativeText = L("Wysłać nam opis techniczny? To tylko miejsce awarii w kodzie, wersja i system, bez treści karteczek.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = L("Co wtedy robiłeś? (nieobowiązkowe)")
        a.accessoryView = field
        a.showsSuppressionButton = true
        a.suppressionButton?.title = L("Wysyłaj zawsze, bez pytania")
        a.addButton(withTitle: L("Wyślij"))
        a.addButton(withTitle: L("Nie wysyłaj"))
        a.window.initialFirstResponder = field
        let send = a.runModal() == .alertFirstButtonReturn
        if a.suppressionButton?.state == .on { sendsAutomatically = true }
        guard send else { return }
        for var r in reports { r.note = field.stringValue; Reports.send(r) }
    }

    /// „Zgłoś błąd”: opis własnymi słowami (ustawienia i menu na pasku).
    static func askManual() {
        askText(kind: "błąd", title: L("Zgłoś błąd"),
                info: L("Opisz, co nie działa. Wyślemy też wersję Stackie i systemu, bez treści karteczek."))
    }

    /// „Wyślij sugestię”: co dodać, co poprawić, co przeszkadza (menu na pasku).
    static func askFeedback() {
        askText(kind: "sugestia", title: L("Wyślij sugestię"),
                info: L("Co dodać, co poprawić, co przeszkadza? Czytamy każdą wiadomość."))
    }

    /// Okienko z polem na tekst i nieobowiązkowym adresem do odpowiedzi.
    private static func askText(kind: String, title: String, info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 30, width: 320, height: 110)
        scroll.borderType = .bezelBorder
        let text = scroll.documentView as! NSTextView
        text.font = .systemFont(ofSize: 13)
        text.isRichText = false
        let mail = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
        mail.placeholderString = L("E-mail, jeśli chcesz odpowiedzi (nieobowiązkowo)")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
        box.addSubview(scroll); box.addSubview(mail)
        a.accessoryView = box
        a.addButton(withTitle: L("Wyślij"))
        a.addButton(withTitle: L("Anuluj"))
        a.window.initialFirstResponder = text
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let note = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        var r = Report(kind: kind, title: String(note.split(whereSeparator: \.isNewline).first ?? "").prefix(80).description, note: note)
        r.contact = mail.stringValue.trimmingCharacters(in: .whitespaces)
        send(r) { ok in
            let b = NSAlert()
            b.messageText = ok ? (kind == "sugestia" ? L("Dziękujemy za sugestię!") : L("Dziękujemy, zgłoszenie wysłane."))
                               : L("Nie udało się wysłać. Sprawdź internet i spróbuj znowu.")
            b.runModal()
        }
    }
}
