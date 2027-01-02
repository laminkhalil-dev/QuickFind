import SwiftUI
import Contacts
import UniformTypeIdentifiers
import SQLite3
import UIKit

// MARK: - Models

enum ResultKind: String, CaseIterable, Hashable, Identifiable {
    case contact, file, note

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .contact: return "person.crop.circle"
        case .file: return "doc.text"
        case .note: return "note.text"
        }
    }

    var title: String {
        switch self {
        case .contact: return "جهات الاتصال"
        case .file: return "الملفات"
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

struct NoteItem: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let body: String
    let createdAt: Date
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

    func search(_ rawQuery: String, kind: ResultKind? = nil, limit: Int = 50) -> [SearchResult] {
        queue.sync {
            let pattern = matchPattern(rawQuery)
            guard !pattern.isEmpty else { return [] }

            let kindFilter = kind != nil ? "AND kind = ?" : ""
            let sql = """
            SELECT rowid, kind, title, subtitle, path, body, bm25(search_items, 2.0, 10.0, 4.0, 1.0, 3.0) AS score
            FROM search_items
            WHERE search_items MATCH ? \(kindFilter)
            ORDER BY score
            LIMIT ?;
            """

            var stmt: OpaquePointer?
            var output: [SearchResult] = []
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            var paramIndex: Int32 = 1
            bindText(stmt, paramIndex, pattern)
            paramIndex += 1
            if let kind {
                bindText(stmt, paramIndex, kind.rawValue)
                paramIndex += 1
            }
            sqlite3_bind_int(stmt, paramIndex, Int32(limit))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let kindRaw = text(stmt, 1)
                let itemKind = ResultKind(rawValue: kindRaw) ?? .note
                output.append(SearchResult(
                    id: "\(kindRaw)-\(sqlite3_column_int64(stmt, 0))",
                    kind: itemKind,
                    title: text(stmt, 2),
                    subtitle: text(stmt, 3),
                    path: text(stmt, 4),
                    body: text(stmt, 5)
                ))
            }
            return output
        }
    }

    func browse(kind: ResultKind? = nil, limit: Int = 50) -> [SearchResult] {
        queue.sync {
            let whereClause = kind != nil ? "WHERE kind = ?" : ""
            let sql = """
            SELECT rowid, kind, title, subtitle, path, body
            FROM search_items
            \(whereClause)
            ORDER BY rowid DESC
            LIMIT ?;
            """

            var stmt: OpaquePointer?
            var output: [SearchResult] = []
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            var paramIndex: Int32 = 1
            if let kind {
                bindText(stmt, paramIndex, kind.rawValue)
                paramIndex += 1
            }
            sqlite3_bind_int(stmt, paramIndex, Int32(limit))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let kindRaw = text(stmt, 1)
                let itemKind = ResultKind(rawValue: kindRaw) ?? .note
                output.append(SearchResult(
                    id: "\(kindRaw)-\(sqlite3_column_int64(stmt, 0))",
                    kind: itemKind,
                    title: text(stmt, 2),
                    subtitle: text(stmt, 3),
                    path: text(stmt, 4),
                    body: text(stmt, 5)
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
                .joined(separator: "\n")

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
                .appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(url.lastPathComponent)")
            try FileManager.default.copyItem(at: url, to: destination)
            imported += 1
        }
        return imported
    }

    func deleteFile(at path: String) throws {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func indexedItems() -> [SearchResult] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: importedDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls.compactMap { url in
            let title = displayFileName(from: url.lastPathComponent)
            let body = textBody(for: url)
            return SearchResult(
                id: "file-\(url.lastPathComponent)",
                kind: .file,
                title: title,
                subtitle: url.lastPathComponent,
                path: url.path,
                body: body
            )
        }
    }

    private func displayFileName(from rawName: String) -> String {
        if let dashIndex = rawName.firstIndex(of: "-"),
           Int(rawName[..<dashIndex]) != nil {
            let nextIndex = rawName.index(after: dashIndex)
            let stripped = String(rawName[nextIndex...])
            return stripped.isEmpty ? rawName : stripped
        }
        return rawName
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

final class NoteStore {
    private let fileURL: URL

    init?() {
        do {
            let documents = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            self.fileURL = documents.appendingPathComponent("notes.json")
        } catch {
            return nil
        }
    }

    func loadNotes() -> [NoteItem] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([NoteItem].self, from: data) else {
            return []
        }
        return decoded
    }

    func addNote(title: String, body: String) throws {
        var notes = loadNotes()
        let note = NoteItem(
            id: UUID().uuidString,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: Date()
        )
        notes.insert(note, at: 0)
        try save(notes)
    }

    func deleteNote(id: String) throws {
        let notes = loadNotes().filter { $0.id != id }
        try save(notes)
    }

    func indexedItems() -> [SearchResult] {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        return loadNotes().map { note in
            SearchResult(
                id: "note-\(note.id)",
                kind: .note,
                title: note.title.isEmpty ? "ملاحظة بدون عنوان" : note.title,
                subtitle: formatter.string(from: note.createdAt),
                path: note.id,
                body: note.body
            )
        }
    }

    private func save(_ notes: [NoteItem]) throws {
        let data = try JSONEncoder().encode(notes)
        try data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - View Model

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var selectedKind: ResultKind? = nil
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var isIndexing: Bool = false
    @Published private(set) var status: String = "جاري التهيئة..."

    private var index: SearchIndex?
    private let contactsProvider = ContactsProvider()
    private var fileStore: FileStore?
    private var noteStore: NoteStore?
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
            noteStore = NoteStore()
        } catch {
            index = nil
            fileStore = nil
            noteStore = nil
            status = "فشل فتح قاعدة البيانات: \(error.localizedDescription)"
        }

        Task {
            await rebuildAll()
        }
    }

    func setStatus(_ message: String) {
        status = message
    }

    func onQueryChanged(_ value: String) {
        searchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

        searchTask = Task {
            if !trimmed.isEmpty {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled else { return }
            await performSearch(trimmed)
        }
    }

    func refreshResults() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await performSearch(trimmed)
        }
    }

    func rebuildAll() async {
        isIndexing = true
        await rebuildContacts()
        await rebuildFiles()
        await rebuildNotes()
        isIndexing = false
        status = "جاهز — عدد العناصر المفهرسة: \(index?.count() ?? 0)"
        refreshResults()
    }

    func importPickedFiles(_ urls: [URL]) async {
        guard let fileStore else { return }
        do {
            let count = try fileStore.importFiles(urls)
            await rebuildFiles()
            status = "تم استيراد \(count) ملف/ملفات"
            refreshResults()
        } catch {
            status = "فشل الاستيراد: \(error.localizedDescription)"
        }
    }

    func addNote(title: String, body: String) async {
        guard let noteStore else { return }
        do {
            try noteStore.addNote(title: title, body: body)
            await rebuildNotes()
            status = "تمت إضافة الملاحظة"
            refreshResults()
        } catch {
            status = "فشل حفظ الملاحظة: \(error.localizedDescription)"
        }
    }

    func deleteResult(_ result: SearchResult) async {
        do {
            switch result.kind {
            case .file:
                try fileStore?.deleteFile(at: result.path)
                await rebuildFiles()
                status = "تم حذف الملف"
            case .note:
                try noteStore?.deleteNote(id: result.path)
                await rebuildNotes()
                status = "تم حذف الملاحظة"
            case .contact:
                break
            }
            refreshResults()
        } catch {
            status = "فشل الحذف: \(error.localizedDescription)"
        }
    }

    private func performSearch(_ value: String) async {
        if value.isEmpty {
            results = index?.browse(kind: selectedKind) ?? []
        } else {
            results = index?.search(value, kind: selectedKind) ?? []
        }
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

    private func rebuildNotes() async {
        guard let noteStore, let index else { return }
        let items = noteStore.indexedItems()
        do {
            try index.replace(kind: .note, items: items)
        } catch {
            status = "فشل فهرسة الملاحظات: \(error.localizedDescription)"
        }
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var viewModel = SearchViewModel()
    @State private var showImporter = false
    @State private var showAddNote = false
    @State private var selectedResult: SearchResult?

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("ابحث عن اسم، ملف، أو ملاحظة...", text: $viewModel.query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: viewModel.query) { newValue in
                                viewModel.onQueryChanged(newValue)
                            }
                        if !viewModel.query.isEmpty {
                            Button {
                                viewModel.query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))

                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                            .font(.title3)
                    }
                    .accessibilityLabel("استيراد ملف")

                    Button {
                        showAddNote = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.title3)
                    }
                    .accessibilityLabel("إضافة ملاحظة")

                    Button {
                        Task { await viewModel.rebuildAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.title3)
                    }
                    .accessibilityLabel("تحديث الفهرس")
                }
                .padding(.horizontal)

                Picker("التصنيف", selection: $viewModel.selectedKind) {
                    Text("الكل").tag(ResultKind?.none)
                    ForEach(ResultKind.allCases) { kind in
                        Text(kind.title).tag(ResultKind?.some(kind))
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .onChange(of: viewModel.selectedKind) { _ in
                    viewModel.refreshResults()
                }

                Text(viewModel.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)

                List(viewModel.results) { result in
                    Button {
                        selectedResult = result
                    } label: {
                        ResultRow(result: result)
                    }
                    .buttonStyle(.plain)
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
                                description: Text("ابحث بالاسم أو استورد ملفاً أو أضف ملاحظة جديدة.")
                            )
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 40))
                                    .foregroundStyle(.secondary)
                                Text("لا توجد نتائج")
                                    .font(.headline)
                                Text("ابحث بالاسم أو استورد ملفاً أو أضف ملاحظة جديدة.")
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
            .sheet(item: $selectedResult) { result in
                ResultDetailView(result: result) {
                    Task {
                        await viewModel.deleteResult(result)
                    }
                }
            }
            .sheet(isPresented: $showAddNote) {
                AddNoteView { title, body in
                    Task {
                        await viewModel.addNote(title: title, body: body)
                    }
                }
            }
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
                .foregroundStyle(.tint)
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
            Spacer()
            Image(systemName: "chevron.forward")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

struct ResultDetailView: View {
    let result: SearchResult
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedText: String?

    var body: some View {
        NavigationStack {
            List {
                Section("المعلومات") {
                    LabeledContent("النوع", value: result.kind.title)
                    LabeledContent("العنوان", value: result.title)
                    if !result.subtitle.isEmpty {
                        LabeledContent("التفاصيل", value: result.subtitle)
                    }
                }

                if result.kind == .contact {
                    contactActionsSection
                } else if result.kind == .file {
                    fileActionsSection
                } else if result.kind == .note {
                    noteActionsSection
                }

                if !result.body.isEmpty {
                    Section(result.kind == .file ? "معاينة المحتوى" : "المحتوى") {
                        Text(result.body)
                            .font(.body)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(result.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("إغلاق") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let copiedText {
                    Text("تم النسخ: \(copiedText)")
                        .font(.footnote)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 16)
                }
            }
        }
    }

    @ViewBuilder
    private var contactActionsSection: some View {
        let parts = result.subtitle
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if !parts.isEmpty {
            Section("إجراءات سريعة") {
                ForEach(parts, id: \.self) { item in
                    if item.contains("@") {
                        if let mailURL = URL(string: "mailto:\(item)") {
                            Link(destination: mailURL) {
                                Label("إرسال بريد: \(item)", systemImage: "envelope")
                            }
                        }
                    } else {
                        let cleaned = item.filter { $0.isNumber || $0 == "+" }
                        if let telURL = URL(string: "tel:\(cleaned)") {
                            Link(destination: telURL) {
                                Label("اتصال: \(item)", systemImage: "phone")
                            }
                        }
                        if let smsURL = URL(string: "sms:\(cleaned)") {
                            Link(destination: smsURL) {
                                Label("رسالة: \(item)", systemImage: "message")
                            }
                        }
                    }

                    Button {
                        copyToClipboard(item)
                    } label: {
                        Label("نسخ: \(item)", systemImage: "doc.on.doc")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var fileActionsSection: some View {
        let fileURL = URL(fileURLWithPath: result.path)
        Section("إجراءات الملف") {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                ShareLink(item: fileURL) {
                    Label("مشاركة أو فتح الملف", systemImage: "square.and.arrow.up")
                }
            }
            Button(role: .destructive) {
                onDelete()
                dismiss()
            } label: {
                Label("حذف الملف من التطبيق", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var noteActionsSection: some View {
        Section("إجراءات الملاحظة") {
            ShareLink(item: "\(result.title)\n\n\(result.body)") {
                Label("مشاركة الملاحظة", systemImage: "square.and.arrow.up")
            }
            Button {
                copyToClipboard("\(result.title)\n\n\(result.body)")
            } label: {
                Label("نسخ الملاحظة", systemImage: "doc.on.doc")
            }
            Button(role: .destructive) {
                onDelete()
                dismiss()
            } label: {
                Label("حذف الملاحظة", systemImage: "trash")
            }
        }
    }

    private func copyToClipboard(_ value: String) {
        UIPasteboard.general.string = value
        copiedText = value
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedText == value {
                copiedText = nil
            }
        }
    }
}

struct AddNoteView: View {
    let onSave: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""
    @State private var noteBody: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("العنوان") {
                    TextField("عنوان الملاحظة...", text: $title)
                }
                Section("المحتوى") {
                    TextEditor(text: $noteBody)
                        .frame(minHeight: 160)
                }
            }
            .navigationTitle("ملاحظة جديدة")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("إلغاء") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("حفظ") {
                        onSave(title, noteBody)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                              noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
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
