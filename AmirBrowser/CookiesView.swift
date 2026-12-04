import SwiftUI
import UniformTypeIdentifiers

/// The cookies screen as a sheet of its own, from the ⋯ menu.
struct CookiesView: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var tab: BrowserTab

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            CookiesForm(browser: browser, tab: tab)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}

/// Export the current site's cookies as a header string, and import cookies
/// back from pasted text or a file; collect cookies in the profile, and see
/// every cookie it keeps.
struct CookiesForm: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var tab: BrowserTab

    @State private var exported = ""
    @State private var importText = ""
    @State private var isImporting = false
    @State private var isConfirmingDelete = false
    @State private var message: Message?

    private struct Message: Identifiable {
        let text: LocalizedStringKey
        var id: String { "\(text)" }
    }

    private var site: String {
        CookieManager.host(of: tab.webView.url) ?? ""
    }

    var body: some View {
        Form {
            Section {
                CookieCollectRow(profile: browser.profile)
                NavigationLink(destination: CookieCollectView(browser: browser)) {
                    Label("Collect Cookies", systemImage: "sparkles")
                }
                NavigationLink(destination: ProfileCookiesView(browser: browser)) {
                    Label("Every Cookie of This Profile", systemImage: "list.bullet.rectangle")
                }
            } header: {
                Text(verbatim: browser.profile.name)
            } footer: {
                Text("Noor visits sites in this profile in the background, so a site that checks finds a profile in daily use, not an empty one.")
            }

            if !site.isEmpty {
                siteSections
            }
        }
        .navigationTitle("Cookies")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            exported = await CookieManager.exportHeaderString(from: tab.webView)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.text, .plainText, .data]) { result in
            if case .success(let url) = result {
                readFile(url)
            }
        }
        .alert(item: $message) { message in
            Alert(title: Text(message.text))
        }
        .confirmationDialog(Text("Delete the cookies of \(site)?"), isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Cookies", role: .destructive) {
                deleteSiteCookies()
            }
        } message: {
            Text("The site forgets this profile: you may have to sign in to it again.")
        }
    }

    /// The page's site: its cookies to copy, share or import.
    @ViewBuilder
    private var siteSections: some View {
        Section {
            Text(verbatim: site)
                .font(.headline)
        } footer: {
            Text("Cookies are the small files that keep you signed in to a site. These are the cookies for this site only.")
        }

        Section {
            if exported.isEmpty {
                Text("No cookies for this site.")
                    .foregroundColor(.secondary)
            } else {
                Text(verbatim: exported)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(6)
                Button {
                    UIPasteboard.general.string = exported
                    show("Copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                Button {
                    share(exported)
                } label: {
                    Label("Save or Share…", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete the Site's Cookies", systemImage: "trash")
                }
            }
        } header: {
            Text("Export")
        } footer: {
            Text("The cookies in header string format: name=value; name2=value2.")
        }

        Section {
            TextEditor(text: $importText)
                .font(.footnote.monospaced())
                .frame(minHeight: 90)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button {
                isImporting = true
            } label: {
                Label("Choose a File…", systemImage: "folder")
            }
            Button {
                applyImport()
            } label: {
                Label("Import Cookies", systemImage: "square.and.arrow.down")
            }
            .disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Import")
        } footer: {
            Text("Paste a header string (name=value; …), a cookies.txt file or JSON, or choose a file, then import. The cookies replace this site's, each on the site's whole domain as the site keeps its own, and the page reloads with them.")
        }
    }

    private func applyImport() {
        let text = importText
        Task {
            let count = await CookieManager.importCookies(text, into: tab.webView)
            if let count {
                tab.reload()
                show("Imported \(count) cookies")
                importText = ""
                exported = await CookieManager.exportHeaderString(from: tab.webView)
            } else {
                show("No cookies found in the text.")
            }
        }
    }

    /// Deletes the site's cookies, which also gets it out of a redirect loop
    /// that cookies of the same name on two domains sent it into.
    private func deleteSiteCookies() {
        Task {
            await CookieManager.deleteSiteCookies(of: tab.webView)
            exported = await CookieManager.exportHeaderString(from: tab.webView)
            tab.reload()
        }
    }

    private func readFile(_ url: URL) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
            importText = text
        } else {
            show("Couldn't read this file.")
        }
    }

    private func share(_ text: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cookies-\(site).txt")
        guard (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        Presenter.present(activity)
    }

    private func show(_ text: LocalizedStringKey) {
        message = Message(text: text)
    }
}
