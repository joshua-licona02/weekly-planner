import SwiftUI
import UniformTypeIdentifiers

/// A backup file for the share/export sheet.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct SettingsView: View {
    @EnvironmentObject var model: PlannerModel
    @Environment(\.dismiss) private var dismiss

    private enum PickKind { case folder, backup }
    @State private var pickKind: PickKind = .backup
    @State private var picking = false
    @State private var exporting = false
    @State private var exportDoc: BackupDocument?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Look") {
                    Picker("Theme", selection: $model.themeID) {
                        ForEach(PaperTheme.all) { t in Text(t.name).tag(t.id) }
                    }
                }

                Section {
                    Toggle("Show my calendars", isOn: Binding(get: { model.calendarEnabled },
                                                               set: { model.setCalendarEnabled($0) }))
                    if model.calendarEnabled && model.calendarGranted {
                        ForEach(model.calendarList) { c in
                            Toggle(isOn: Binding(get: { model.isCalendarVisible(c.id) },
                                                 set: { model.setCalendarVisible(c.id, $0) })) {
                                HStack(spacing: 10) {
                                    Circle().fill(Color(model.color(for: model.categoryID(forCalendar: c.id))))
                                        .frame(width: 14, height: 14)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(c.title)
                                        Text(c.writable ? c.account : "\(c.account) · read-only")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            if model.isCalendarVisible(c.id) {
                                Picker("Category", selection: Binding(
                                    get: { model.calendarCategoryMap[c.id] ?? "auto" },
                                    set: { v in
                                        if v == "auto" { model.calendarCategoryMap.removeValue(forKey: c.id) }
                                        else { model.calendarCategoryMap[c.id] = v }
                                    })) {
                                    Text("Match automatically").tag("auto")
                                    ForEach(model.categories) { cat in Text(cat.name).tag(cat.id) }
                                    Text("Calendar's own color").tag("")
                                }
                                .font(.callout)
                                .padding(.leading, 24)
                            }
                        }
                        if !model.writableCalendars.isEmpty {
                            Picker("New typed events go to", selection: $model.defaultCalendarID) {
                                Text("Planner only").tag(String?.none)
                                ForEach(model.writableCalendars) { c in Text(c.title).tag(String?.some(c.id)) }
                            }
                        }
                    }
                    if model.calendarDenied {
                        Button("Open iPad Settings to allow calendar access") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                } header: {
                    Text("Calendar")
                } footer: {
                    Text("Shows the calendars on this iPad (iCloud, Google, Outlook … whatever is in Settings ▸ Calendar) right on your planner pages and in Month view. Changes you make on your phone appear here within seconds, and events you add, move, stretch or delete here are saved to the real calendar. Each calendar's events use the planner category with the same name (Work, Church, School …) so colors match; change that per calendar if you like. Events that appear twice, or that are US holidays the planner already shows, are only shown once. Calendar events pick the writing line that's free; add a line with + if a day is full. Your own handwritten planner events stay separate and are never sent to a calendar unless you choose one in the event card.")
                }

                Section {
                    Toggle("US federal holidays", isOn: $model.showFederalHolidays)
                    Toggle("Popular observances", isOn: $model.showObservances)
                } header: {
                    Text("Holidays")
                } footer: {
                    Text("Shown on the planner pages and in Month view. Observances include Valentine's Day, Easter, Mother's and Father's Day, Halloween and Christmas Eve. Worked out on this iPad; nothing is downloaded.")
                }

                Section {
                    ForEach($model.categories) { $c in
                        HStack {
                            ColorPicker("", selection: colorBinding($c), supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 44)
                            TextField("Name", text: $c.name)
                            if model.isUsed(c.id) {
                                Image(systemName: "lock.fill").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                    .onDelete { model.deleteCategories(at: $0) }
                    Button("Add category") {
                        model.categories.append(EventCategory(id: UUID().uuidString, name: "New category", color: "#64748b"))
                    }
                } header: {
                    Text("Categories")
                } footer: {
                    Text("Swipe left to delete. Categories with events (🔒) can be renamed or recolored but not deleted.")
                }

                Section {
                    LabeledContent("Saving to", value: model.storageName)
                    Button("Save in a folder (iCloud Drive)…") {
                        pickKind = .folder
                        picking = true
                    }
                    if Storage.shared.isExternal {
                        Button("Move back to this iPad only") { model.useLocalStorage() }
                    }
                } header: {
                    Text("Where it's saved")
                } footer: {
                    Text("Pick (or create) a folder in iCloud Drive and the planner saves straight into it, so iCloud backs it up and it survives app updates or a new iPad. Your existing pages are copied over.")
                }

                Section {
                    Button("Export backup…") {
                        exportDoc = BackupDocument(data: model.makeBackup())
                        exporting = true
                    }
                    Button("Import backup…") {
                        pickKind = .backup
                        picking = true
                    }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Import also accepts a backup from the web version of the planner (its events and categories come over; web handwriting can't be converted).")
                }

                Section("Apple Pencil") {
                    Text("Double-tap / squeeze follow your iPad setting: Settings ▸ Apple Pencil. \"Switch between current tool and eraser\" gives you double-tap to erase.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $picking,
                          allowedContentTypes: pickKind == .folder ? [.folder] : [.json],
                          allowsMultipleSelection: false) { result in
                handlePick(result)
            }
            .fileExporter(isPresented: $exporting,
                          document: exportDoc,
                          contentType: .json,
                          defaultFilename: "planner-backup-\(Week.key(Date()))") { result in
                if case .success = result { message = "Backup saved." }
            }
            .alert("Planner", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(message ?? "")
            }
        }
    }

    private func handlePick(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        switch pickKind {
        case .folder:
            message = model.useFolder(url)
        case .backup:
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                message = model.importBackup(data)
            } else {
                message = "Couldn't read that file."
            }
        }
    }

    private func colorBinding(_ c: Binding<EventCategory>) -> Binding<Color> {
        Binding(get: { Color(c.wrappedValue.uiColor) },
                set: { c.wrappedValue.color = UIColor($0).hexString })
    }
}
