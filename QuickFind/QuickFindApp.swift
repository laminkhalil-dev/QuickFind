import SwiftUI
import Contacts
import UniformTypeIdentifiers
import SQLite3

// MARK: - Models

enum ResultKind: String, CaseIterable, Hashable {
    case contact, file, event, note

    var symbolName: String {
        switch self {
        case .contact: return "person.crop.circle"
        case .file: return "doc.text"
        case .event: return "calendar"
        case .note: return "note.text"
        }
    }

    var title: String {
        switch self {
        case .contact: return "جهات الاتصال"
        case .file: return "الملفات"
        case .event: return "الأحداث"
        case .note: return "الملاحظات"
        }
    }
}

struct SearchResult: Identifiable, Hashable {
    let id: String
    let kind: ResultKind
    let title: String
    let subtitle: String
    let path: String
    let body: String
}

// MARK: - SQLite FTS Index

enum SearchIndexError: Error {
    case open(String)
    case exec(String)
    case prepare(String)
    case step(String)
}

final class SearchIndex {
    private let queue = DispatchQueue(label: "com.quickfind.sqlite")
    private var db: OpaquePointer?

    init(path: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path.path, &db, flags, nil)
        guard rc == SQLITE_OK, db != nil else {
            let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            throw SearchIndexError.open(message)
        }
        try exec("PRAGMA journal_mode=WAL;")
        try exec("""
        CREATE VIRTUAL TABLE IF NOT EXISTS search_items USING fts5(
            kind,
            title,
            subtitle,
            path,
            body,
            tokenize='unicode61'
        );
        """)
    }

    deinit {
        queue.sync {
            if let db { sqlite3_close(db) }
        }
    }

    func count() -> Int {
        queue.sync {
            var count = 0
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT count(*) FROM search_items;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int(stmt, 0))
            }
            return count
        }
    }

    func replace(kind: ResultKind, items: [SearchResult]) throws {
        try queue.sync {
            try exec("BEGIN;")
            do {
                try prepareAndStep("DELETE FROM search_items WHERE kind = ?;") { stmt in
                    sqlite3_bind_text(stmt, 1, kind.rawValue, -1, transientDestructor())
                }
                for item in items {
                    try prepareAndStep("""
                    INSERT INTO search_items(kind, title, subtitle, path, body)
                    VALUES (?, ?, ?, ?, ?);
                    """) { stmt in
                        bindText(stmt, 1, item.kind.rawValue)
                        bindText(stmt, 2, item.title)
                        bindText(stmt, 3, item.subtitle)
                        bindText(stmt, 4, item.path)
                        bindText(stmt, 5, item.body)
                    }
                }
                try exec("COMMIT;")
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    func search(_ rawQuery: String, limit: Int = 30) -> [SearchResult] {
        queue.sync {
            let pattern = matchPattern(rawQuery)
            guard !pattern.isEmpty else { return [] }

            let sql = """
            SELECT rowid, kind, title, subtitle, path, bm25(search_items, 2.0, 10.0, 4.0, 1.0, 3.0) AS score
            FROM search_items
            WHERE search_items MATCH ?
            ORDER BY score
            LIMIT ?;
            """

            var stmt: OpaquePointer?
            var output: [SearchResult] = []
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            bindText(stmt, 1, pattern)
            sqlite3_bind_int(stmt, 2, Int32(limit))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let kindRaw = text(stmt, 1)
                let kind = ResultKind(rawValue: kindRaw) ?? .note
                output.append(SearchResult(
                    id: "\(kindRaw)-\(sqlite3_column_int64(stmt, 0))",
                    kind: kind,
                    title: text(stmt, 2),
                    subtitle: text(stmt, 3),
                    path: text(stmt, 4),
                    body: ""
                ))
            }
            return output
        }
    }

    private func matchPattern(_ raw: String) -> String {
        let terms = raw
            .split(whereSeparator: { $0.isWhitespace || $0 == "\"" })
            .map(String.init)
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }

        guard !terms.isEmpty else { return "" }
        return terms.map { "\"\($0)*\"" }.joined(separator: " AND ")
    }

    private func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? "Unknown SQLite error"
            sqlite3_free(errorPointer)
            throw SearchIndexError.exec(message)
        }
    }

    private func prepareAndStep(_ sql: String, bind: (OpaquePointer?) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SearchIndexError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SearchIndexError.step(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, transientDestructor())
    }

    private func text(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private func transientDestructor() -> sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }
}

// MARK: - Providers

struct ContactsProvider {
    private let store = CNContactStore()

    func requestAccessIfNeeded() async -> Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                store.requestAccess(for: .contacts) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    func fetchContacts() throws -> [SearchResult] {
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]

        let request = CNContactFetchRequest(keysToFetch: keys)
        var results: [SearchResult] = []

        try store.enumerateContacts(with: request) { contact, _ in
            let phones = contact.phoneNumbers.map { $0.value.stringValue }
            let emails = contact.emailAddresses.map { $0.value as String }
            let formatterName = CNContactFormatter.string(from: contact, style: .fullName)
            let fallbackName = [contact.givenName, contact.familyName]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let name = formatterName ?? fallbackName
            let title = name.isEmpty ? contact.organizationName : name
            let subtitle = (phones + emails).joined(separator: " · ")
            let body = ([title, contact.organizationName] + phones + emails)
                .filter { !$0.isEmpty }
                .joined(separator: " ")

            guard !title.isEmpty else { return }
            results.append(SearchResult(
                id: "contact-\(contact.identifier)",
                kind: .contact,
                title: title,
                subtitle: subtitle,
                path: contact.identifier,
                body: body
            ))
        }
        return results
    }
}

final class FileStore {
    private let importedDirectory: URL

    init?() {
        do {
            let documents = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let directory = documents.appendingPathComponent("Imported", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.importedDirectory = directory
        } catch {
            return nil
        }
    }

    @discardableResult
    func importFiles(_ urls: [URL]) throws -> Int {
        var imported = 0
        for url in urls {
            let isAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if isAccessing { url.stopAccessingSecurityScopedResource() }
            }

            let destination = importedDirectory
                .appendingPathComponent("\(Date().timeIntervalSince1970)-\(url.lastPathComponent)")
            try FileManager.default.copyItem(at: url, to: destination)
            imported += 1
        }
        return imported
    }

    func indexedItems() -> [SearchResult] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: importedDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls.compactMap { url in
            let title = url.lastPathComponent
            let body = textBody(for: url)
            return SearchResult(
                id: "file-\(url.lastPathComponent)",
                kind: .file,
                title: title,
                subtitle: url.path,
                path: url.path,
                body: body
            )
        }
    }

    private func textBody(for url: URL) -> String {
        let supported = ["txt", "md", "csv", "json", "log", "xml", "html"]
        let ext = url.pathExtension.lowercased()
        guard supported.contains(ext) else { return url.lastPathComponent }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = attributes[.size] as? Int ?? 0
            guard size < 1_000_000 else { return url.lastPathComponent }

            if let string = try? String(contentsOf: url, encoding: .utf8) {
                return String(string.prefix(200_000))
            }
            if let string = try? String(contentsOf: url, encoding: .isoLatin1) {
                return String(string.prefix(200_000))
            }
        } catch {
            return url.lastPathComponent
        }
        return url.lastPathComponent
    }
}

// MARK: - View Model

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var isIndexing: Bool = false
    @Published private(set) var status: String = "جاري التهيئة..."

    private var index: SearchIndex?
    private let contactsProvider = ContactsProvider()
    private var fileStore: FileStore?
    private var searchTask: Task<Void, Never>?

    init() {
        do {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let dbURL = base.appendingPathComponent("quickfind.sqlite")
            index = try SearchIndex(path: dbURL)
            fileStore = FileStore()
        } catch {
            index = nil
            fileStore = nil
            status = "فشل فتح قاعدة البيانات: \(error.localizedDescription)"
        }

        Task {
            await rebuildAll()
        }
    }

    func onQueryChanged(_ value: String) {
        searchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            return
        }

        searchTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await performSearch(trimmed)
        }
    }

    func setStatus(_ message: String) {
        status = message
    }

    func rebuildAll() async {
        isIndexing = true
        await rebuildContacts()
        await rebuildFiles()
        isIndexing = false
        status = "جاهز — عدد العناصر المفهرسة: \(index?.count() ?? 0)"
    }

    func importPickedFiles(_ urls: [URL]) async {
        guard let fileStore else { return }
        do {
            let count = try fileStore.importFiles(urls)
            await rebuildFiles()
            status = "تم استيراد \(count) ملف/ملفات"
        } catch {
            status = "فشل الاستيراد: \(error.localizedDescription)"
        }
    }

    private func performSearch(_ value: String) async {
        results = index?.search(value) ?? []
    }

    private func rebuildContacts() async {
        let granted = await contactsProvider.requestAccessIfNeeded()
        guard granted else {
            status = "لم يتم منح إذن جهات الاتصال"
            return
        }

        do {
            let items = try contactsProvider.fetchContacts()
            if let index {
                try index.replace(kind: .contact, items: items)
            }
        } catch {
            status = "فشل فهرسة جهات الاتصال: \(error.localizedDescription)"
        }
    }

    private func rebuildFiles() async {
        guard let fileStore, let index else { return }
        let items = fileStore.indexedItems()
        do {
            try index.replace(kind: .file, items: items)
        } catch {
            status = "فشل فهرسة الملفات: \(error.localizedDescription)"
        }
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var viewModel = SearchViewModel()
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("ابحث عن اسم أو ملف...", text: $viewModel.query)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.query) { newValue in
                            viewModel.onQueryChanged(newValue)
                        }

                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }

                    Button {
                        Task { await viewModel.rebuildAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .padding(.horizontal)

                Text(viewModel.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)

                List(viewModel.results) { result in
                    ResultRow(result: result)
                }
                .listStyle(.plain)
                .overlay {
                    if viewModel.isIndexing {
                        ProgressView("جاري الفهرسة...")
                            .padding()
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    } else if viewModel.results.isEmpty {
                        if #available(iOS 17.0, *) {
                            ContentUnavailableView(
                                "لا توجد نتائج",
                                systemImage: "magnifyingglass",
                                description: Text("ابدأ بالكتابة لبحث سريع، أو استورد ملفات من زر الإضافة.")
                            )
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 40))
                                    .foregroundStyle(.secondary)
                                Text("لا توجد نتائج")
                                    .font(.headline)
                                Text("ابدأ بالكتابة لبحث سريع، أو استورد ملفات من زر الإضافة.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .padding()
                        }
                    }
                }
            }
            .navigationTitle("QuickFind")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    Task {
                        await viewModel.importPickedFiles(urls)
                    }
                case .failure(let error):
                    viewModel.setStatus("فشل اختيار الملفات: \(error.localizedDescription)")
                }
            }
        }
    }
}

struct ResultRow: View {
    let result: SearchResult

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: result.kind.symbolName)
                .font(.title3)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title)
                    .font(.headline)
                if !result.subtitle.isEmpty {
                    Text(result.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(result.kind.title)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}

@main
struct QuickFindApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
