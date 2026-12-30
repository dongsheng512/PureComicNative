import Foundation

extension DaemonClient {
    public func ping() async throws -> PingResult {
        let result = try await call(method: "system.ping", params: EmptyParams(), as: PingResult.self)
        negotiatedProtocolVersion = result.protocolVersion
        if result.protocolVersion != DaemonProtocol.supportedVersion {
            protocolMismatchError = .protocolVersionMismatch(
                expected: DaemonProtocol.supportedVersion,
                actual: result.protocolVersion
            )
        } else {
            protocolMismatchError = nil
        }
        return result
    }

    public func verifyProtocolVersion(_ version: Int) throws {
        negotiatedProtocolVersion = version
        if version != DaemonProtocol.supportedVersion {
            let err = DaemonClientError.protocolVersionMismatch(
                expected: DaemonProtocol.supportedVersion,
                actual: version
            )
            protocolMismatchError = err
            throw err
        }
        protocolMismatchError = nil
    }

    public func listLibrary() async throws -> LibraryIndex {
        try await call(method: "library.list", params: EmptyParams(), as: LibraryIndex.self)
    }

    public func addLibraryPath(_ path: String) async throws -> LibraryEntry {
        try await call(method: "library.add_path", params: AddPathParams(path: path), as: LibraryEntry.self)
    }

    public func removeLibraryEntry(id: String) async throws {
        _ = try await call(method: "library.remove_entry", params: RemoveEntryParams(id: id), as: OkResult.self)
    }

    public func previewLibraryScan(root: String) async throws -> LibraryScanPreview {
        try await call(method: "library.preview_scan", params: PreviewScanParams(root: root), as: LibraryScanPreview.self)
    }

    public func importLibraryPaths(_ paths: [String]) async throws -> LibraryScanResult {
        try await call(method: "library.import_paths", params: ImportPathsParams(paths: paths), as: LibraryScanResult.self)
    }

    public func touchLibrary(path: String, page: UInt32? = nil) async throws {
        _ = try await call(method: "library.touch", params: TouchLibraryParams(path: path, page: page), as: OkResult.self)
    }

    public func setLibraryEntryMeta(id: String, starred: Bool? = nil, tags: [String]? = nil) async throws {
        _ = try await call(
            method: "library.set_meta",
            params: SetEntryMetaParams(id: id, starred: starred, tags: tags),
            as: OkResult.self
        )
    }

    public func addLibraryReadTime(path: String, seconds: UInt64) async throws {
        _ = try await call(
            method: "library.add_read_time",
            params: AddReadTimeParams(path: path, seconds: seconds),
            as: OkResult.self
        )
    }

    public func createLibraryCollection(title: String, entryIds: [String]) async throws -> LibraryCollection {
        try await call(
            method: "library.collection.create",
            params: CreateCollectionParams(title: title, entryIds: entryIds),
            as: LibraryCollection.self
        )
    }

    public func addLibraryCollectionEntries(id: String, entryIds: [String]) async throws {
        _ = try await call(
            method: "library.collection.add_entries",
            params: CollectionAddEntriesParams(id: id, entryIds: entryIds),
            as: OkResult.self
        )
    }

    public func removeLibraryCollectionEntry(id: String, entryId: String) async throws {
        _ = try await call(
            method: "library.collection.remove_entry",
            params: CollectionRemoveEntryParams(id: id, entryId: entryId),
            as: OkResult.self
        )
    }

    public func moveLibraryCollectionEntry(id: String, entryId: String, delta: Int32) async throws {
        _ = try await call(
            method: "library.collection.move_entry",
            params: CollectionMoveEntryParams(id: id, entryId: entryId, delta: delta),
            as: OkResult.self
        )
    }

    public func renameLibraryCollection(id: String, title: String) async throws {
        _ = try await call(
            method: "library.collection.rename",
            params: CollectionRenameParams(id: id, title: title),
            as: OkResult.self
        )
    }

    public func dissolveLibraryCollection(id: String) async throws {
        _ = try await call(
            method: "library.collection.dissolve",
            params: CollectionDissolveParams(id: id),
            as: OkResult.self
        )
    }

    public func setLibraryCollectionCover(id: String, entryId: String?) async throws {
        _ = try await call(
            method: "library.collection.set_cover",
            params: CollectionSetCoverParams(id: id, entryId: entryId),
            as: OkResult.self
        )
    }

    public func setLibraryCollectionOrder(id: String, entryIds: [String]) async throws {
        _ = try await call(
            method: "library.collection.set_order",
            params: CollectionSetOrderParams(id: id, entryIds: entryIds),
            as: OkResult.self
        )
    }

    public func validateExternalOpenPath(_ path: String) async throws -> String {
        let res = try await call(
            method: "system.validate_external_open_path",
            params: ValidateExternalOpenPathParams(path: path),
            as: ValidatedPathResult.self
        )
        return res.path
    }

}
