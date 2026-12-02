import AppIntents

// F24: "Are my databases healthy?" to Siri or in a Shortcut, answered without opening the app. Read-only. It uses the same status check as the
// dots on the home list, and the answer is only database names and levels. The phone must be unlocked (so the Keychain can give the passwords).

struct DatabaseEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Database"
    static var defaultQuery = DatabaseEntityQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct DatabaseEntityQuery: EntityStringQuery {
    @MainActor private func all() -> [DatabaseEntity] {
        Settings().databases.map { DatabaseEntity(id: $0.id.uuidString, name: $0.name.isEmpty ? $0.host : $0.name) }
    }
    func entities(for identifiers: [String]) async throws -> [DatabaseEntity] { await all().filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [DatabaseEntity] { await all().filter { $0.name.localizedCaseInsensitiveContains(string) } }
    func suggestedEntities() async throws -> [DatabaseEntity] { await all() }
}

struct GroupOptionsProvider: DynamicOptionsProvider {
    @MainActor func results() async throws -> [String] { Settings().groupNames }
}

struct CheckDatabasesIntent: AppIntent {
    static var title: LocalizedStringResource = "Check database status"
    static var description = IntentDescription("Says whether your databases are healthy, have a warning, are critical or cannot be reached. Leave both choices empty for all of them.")
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication      // the passwords are only readable on an unlocked phone

    @Parameter(title: "Database") var database: DatabaseEntity?
    @Parameter(title: "Group", optionsProvider: GroupOptionsProvider()) var group: String?

    static var parameterSummary: some ParameterSummary { Summary("Check \(\.$database) \(\.$group)") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let r = await StatusReport.run(settings: Settings(), databaseID: database?.id, group: group)
        return .result(value: r.text, dialog: IntentDialog(stringLiteral: r.text))
    }
}

struct MobileDBAShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CheckDatabasesIntent(),
                    phrases: ["Are my databases healthy in \(.applicationName)", "Check my databases in \(.applicationName)", "Database status in \(.applicationName)"],
                    shortTitle: "Check databases", systemImageName: "heart.text.square")
    }
}
