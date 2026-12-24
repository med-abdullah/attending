import AppKit
import SwiftUI

// MARK: - Anki connection check

/// Settings › Study › Check Anki: each thing Attending needs from Anki, checked in order, with
/// what to do about the first one that fails.
struct AnkiCheck: View {
    @ObservedObject var anki: AnkiService
    @State private var rows: [AnkiService.CheckRow] = []
    @State private var checking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Anki connection")
                Spacer()
                Button(checking ? "Checking…" : "Check connection") {
                    checking = true
                    Task { rows = await anki.check(); checking = false }
                }.disabled(checking)
            }
            CheckRows(rows: rows)
        }
    }
}

/// The results of a connection check: a mark, what was found and what to do about it.
struct CheckRows: View {
    let rows: [AnkiService.CheckRow]
    var body: some View {
        ForEach(rows) { row in
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: row.ok ? "checkmark.circle.fill" : row.optional ? "minus.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(row.ok ? Theme.done : row.optional ? Theme.tertiary : Theme.failed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.system(size: 12, weight: .semibold))
                    if !row.detail.isEmpty { Text(row.detail).font(.system(size: 11)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
    }
}

extension AnkiService {
    struct CheckRow: Identifiable, Equatable { var id: String { title }; var title: String; var ok: Bool; var optional = false; var detail = "" }

    /// Installed → collection found → reviews readable → (optional) AnkiConnect answering.
    func check() async -> [CheckRow] {
        var rows: [CheckRow] = []
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "net.ankiweb.anki") != nil
        rows.append(.init(title: installed ? "Anki is installed" : "Anki isn't installed", ok: installed, detail: installed ? "" : "Download it from apps.ankiweb.net, open it once and sign in to your profile."))
        guard installed else { return rows }
        guard let path = collectionPath else {
            rows.append(.init(title: "No Anki collection found", ok: false, detail: "Open Anki once with your profile so it creates ~/Library/Application Support/Anki2, then check again."))
            return rows
        }
        let profile = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        rows.append(.init(title: "Collection found: \(profile)", ok: true))
        refresh()
        try? await Task.sleep(for: .milliseconds(600))
        rows.append(stats != nil
            ? .init(title: "Reviews are readable", ok: true, detail: "Due cards, today's reviews and your streak work without any add-on.")
            : .init(title: "Couldn't read your reviews", ok: false, detail: "Quit and reopen Anki, then check again. If it keeps failing, use Settings › Help › Send feedback and include diagnostics."))
        // AnkiConnect is optional: deck buttons and live counts while Anki is open.
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "net.ankiweb.anki").isEmpty
        guard running else {
            rows.append(.init(title: "AnkiConnect not checked (Anki is closed)", ok: false, optional: true, detail: "Optional, for deck buttons and live counts. Open Anki and check again."))
            return rows
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8765")!, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": "version", "version": 6])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if status == 403 {
                rows.append(.init(title: "AnkiConnect refused Attending", ok: false, optional: true, detail: "In Anki: Tools › Add-ons › AnkiConnect › Config, and make sure webCorsOriginList includes \"http://localhost\"."))
            } else if let version = object?["result"] as? Int {
                rows.append(.init(title: "AnkiConnect is working (v\(version))", ok: true, detail: "Deck buttons and live counts are on."))
            } else {
                rows.append(.init(title: "AnkiConnect answered oddly", ok: false, optional: true, detail: "Update AnkiConnect (Tools › Add-ons › Check for Updates) and restart Anki."))
            }
        } catch {
            rows.append(.init(title: "AnkiConnect isn't installed or Anki wasn't restarted", ok: false, optional: true,
                              detail: "Optional, for deck buttons and live counts. In Anki: Tools › Add-ons › Get Add-ons, paste 2055492159, click OK, then quit and reopen Anki."))
        }
        return rows
    }
}

// MARK: - Feedback

/// Messages typed in Attending, delivered to the developer's inbox through Web3Forms (a form
/// relay: the app holds only its public access key, never an email address).
enum Feedback {
    /// Web3Forms access key. Empty means in-app sending is off and Send Feedback opens GitHub instead.
    static let accessKey = ""
    static var available: Bool { !accessKey.isEmpty }

    @MainActor static func send(message: String, replyTo: String, diagnostics: Bool) async -> Bool {
        var request = URLRequest(url: URL(string: "https://api.web3forms.com/submit")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: String] = [
            "access_key": accessKey,
            "subject": "Attending feedback (\(WhatsNew.version))",
            "from_name": "Attending",
            "message": message,
        ]
        if !replyTo.isEmpty { body["email"] = replyTo }
        if diagnostics { body["diagnostics"] = Diagnostics.summary() }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["success"] as? Bool ?? false
    }
}

@MainActor final class FeedbackWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    func show() {
        guard Feedback.available else { Diagnostics.report(); return }
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 400), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = "Send Feedback"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self
        window.contentView = NSHostingView(rootView: FeedbackView(close: { [weak window] in window?.close() }))
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { window = nil }
}

struct FeedbackView: View {
    let close: () -> Void
    @State private var message = ""
    @State private var replyTo = ""
    @State private var diagnostics = true
    @State private var state: SendState = .editing
    enum SendState { case editing, sending, sent, failed }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state == .sent {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(Theme.done)
                    Text("Sent. Thank you!").font(.system(size: 17, weight: .semibold))
                    Text("Every message gets read.").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    Button("Close", action: close).keyboardShortcut(.defaultAction).padding(.top, 6)
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                Text("Send feedback").font(.system(size: 17, weight: .semibold))
                Text("A bug, an idea or a feature you want. It goes straight to the developer.").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                TextEditor(text: $message)
                    .font(.system(size: 13)).scrollContentBackground(.hidden).padding(8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
                    .overlay(alignment: .topLeading) {
                        if message.isEmpty { Text("What's on your mind?").font(.system(size: 13)).foregroundStyle(Theme.tertiary).padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false) }
                    }
                TextField("Your email, if you'd like a reply (optional)", text: $replyTo).textFieldStyle(.roundedBorder)
                Toggle("Include app version, macOS and which features are on", isOn: $diagnostics).font(.system(size: 12))
                HStack {
                    if state == .failed { Text("Couldn't send. Check your connection and try again.").font(.system(size: 11)).foregroundStyle(Theme.failed) }
                    Spacer()
                    Button("Cancel", action: close)
                    Button(state == .sending ? "Sending…" : "Send") {
                        state = .sending
                        Task { state = await Feedback.send(message: message, replyTo: replyTo, diagnostics: diagnostics) ? .sent : .failed }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).count < 3 || state == .sending)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 18)
        .frame(width: 440, height: 400)
        .background(Theme.background)
        .preferredColorScheme(.dark)
    }
}
