import Foundation

/// Projects current-account native metadata into searchable, exactly navigable conversations.
struct WorkBuddySessionCatalog {
    private let home: URL
    private let configuration: AgentNotificationConfiguration
    private let accessCheck: WorkBuddyLocalState.AccessCheck

    /// Creates a metadata-only reader that also works while WorkBuddy is closed.
    ///
    /// Args:
    ///   home: Owning home containing the native account envelope and metadata database.
    ///   configuration: Shared native read limits, including the independent catalog row bound.
    ///   accessCheck: Local-conversation permission, replaceable for isolated fixtures.
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         configuration: AgentNotificationConfiguration = .init(),
         accessCheck: @escaping WorkBuddyLocalState.AccessCheck = WorkBuddyLocalState.requireAccess) {
        self.home = home
        self.configuration = configuration
        self.accessCheck = accessCheck
    }

    /// Loads only local, non-deleted conversations belonging to the currently selected account.
    ///
    /// Returns:
    ///   Native titles and identities ordered by real conversation activity, without transcript bodies.
    /// Raises:
    ///   Error: Permission, selected account, native metadata or file identity cannot be verified.
    func loadSessions() throws -> [AgentSessionDescriptor] {
        try accessCheck()
        try Task.checkCancellation()
        let database = home.appendingPathComponent(".workbuddy/workbuddy.db")
        guard FileManager.default.fileExists(atPath: database.path)
                || (try? database.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true else {
            throw AgentSessionCatalogError.metadataUnavailable
        }
        let rows = try WorkBuddyLocalState.readSessions(home: home, configuration: configuration,
            maximumSessions: configuration.maximumWorkBuddyCatalogSessions, accessCheck: accessCheck)
        try accessCheck()
        try Task.checkCancellation()
        return rows.map { row in
            let title = AgentSessionMetadataValidation.title(row.title,
                maximumCharacters: configuration.maximumPreviewCharacters) ?? ""
            return AgentSessionDescriptor(sessionID: row.id, application: .workBuddy, title: title,
                workspacePath: row.workspacePath, updatedAt: row.lastActivityAt.timeIntervalSince1970,
                matchTexts: title.isEmpty ? [] : [title], openCapability: .workBuddyNativeNavigation)
        }.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
    }
}
