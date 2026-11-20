import Foundation
import AppKit

@MainActor
final class ImageBrowserViewModel: ObservableObject {
    private struct SessionCacheKey: Hashable {
        let source: SessionSource
        let id: String
    }

    enum LoadState: Equatable {
        case idle
        case loadingSelected
        case indexingBackground
        case loaded
        case failed(String)
    }

    struct Item: Identifiable, Hashable, Sendable {
        let sessionID: String
        let sessionTitle: String
        let sessionModifiedAt: Date
        let sessionFileURL: URL
        let sessionSource: SessionSource
        let sessionProject: String?
        let sessionImageIndex: Int
        let lineIndex: Int
        let eventID: String
        let userPromptIndex: Int?
        let payload: SessionImagePayload
        let fileSignature: ImageBrowserFileSignature
        /// Stored, not computed: `payload.stableID` hashes the file path with
        /// SHA-256, and the grid reads `id` for every card on every render.
        let id: String

        init(sessionID: String, sessionTitle: String, sessionModifiedAt: Date, sessionFileURL: URL,
             sessionSource: SessionSource, sessionProject: String?, sessionImageIndex: Int, lineIndex: Int,
             eventID: String, userPromptIndex: Int?, payload: SessionImagePayload,
             fileSignature: ImageBrowserFileSignature) {
            self.sessionID = sessionID
            self.sessionTitle = sessionTitle
            self.sessionModifiedAt = sessionModifiedAt
            self.sessionFileURL = sessionFileURL
            self.sessionSource = sessionSource
            self.sessionProject = sessionProject
            self.sessionImageIndex = sessionImageIndex
            self.lineIndex = lineIndex
            self.eventID = eventID
            self.userPromptIndex = userPromptIndex
            self.payload = payload
            self.fileSignature = fileSignature
            self.id = "\(sessionSource.rawValue):\(sessionID)-\(payload.stableID)"
        }

        var approxSizeText: String {
            ByteCountFormatter.string(fromByteCount: Int64(payload.approxBytes), countStyle: .file)
        }

        var imageKey: ImageBrowserImageKey {
            let offsets: (UInt64, Int) = {
                switch payload {
                case .base64(_, let span):
                    return (span.base64PayloadOffset, span.base64PayloadLength)
                case .file:
                    return (0, 0)
                }
            }()
            return ImageBrowserImageKey(
                signature: fileSignature,
                base64PayloadOffset: offsets.0,
                base64PayloadLength: offsets.1,
                mediaType: payload.mediaType,
                thumbnailMaxPixelSize: ImageBrowserViewModel.thumbnailMaxPixelSize
            )
        }

        var sortOffset: UInt64 {
            switch payload {
            case .base64(_, let span):
                return span.base64PayloadOffset
            case .file:
                return 0
            }
        }
    }

    @Published private(set) var state: LoadState = .idle
    @Published private(set) var items: [Item] = []
    @Published private(set) var thumbnails: [String: NSImage] = [:]
    /// Items whose thumbnail could not be made, so the grid stops showing a spinner.
    @Published private(set) var failedThumbnailIDs: Set<String> = []
    @Published var selectedProject: String? = nil { didSet { cachedScopeSessions = nil } }
    @Published var selectedSources: Set<SessionSource> = [] { didSet { cachedScopeSessions = nil } }
    @Published var selectedItemID: String? = nil
    @Published private(set) var seedSessionID: String? = nil

    private let indexCache: ImageBrowserIndexCache
    private let thumbnailCache: ImageBrowserThumbnailCache

    private var allSessions: [Session] = [] {
        didSet { cachedAvailableProjects = nil; cachedAvailableSources = nil; cachedScopeSessions = nil }
    }
    /// The filter menus read these on every render.
    private var cachedAvailableProjects: [String]?
    private var cachedAvailableSources: [SessionSource]?
    private var sessionByKey: [SessionCacheKey: Session] = [:]
    /// Each session's project, worked out once per session list. `repoName` reads
    /// event metadata (git branch and remote, parsed from JSON) on every call, and
    /// filtering used to call it for every session after each session indexed.
    /// `rowRepoName` is also what the Sessions list groups by.
    private var projectByKey: [SessionCacheKey: String] = [:]
    /// Sessions in the current project/agent filter, newest first.
    private var cachedScopeSessions: [Session]?
    /// The live session list, read on refresh. Set by the window controller.
    var sessionsProvider: (() -> [Session]?)?

    // Indexed items per source-scoped session key (for incremental updates without resetting from zero)
    private var itemsBySessionKey: [SessionCacheKey: [Item]] = [:]
    private var sessionSignatureBySessionKey: [SessionCacheKey: ImageBrowserFileSignature] = [:]
    private var backgroundTask: Task<Void, Never>?
    private var selectedTask: Task<Void, Never>?
    /// A refresh asked for while indexing was running; it runs when that ends.
    private var refreshPending = false
    private var firstThumbnailLogged = false

    private nonisolated static let thumbnailMaxPixelSize: Int = 480

    init(indexCache: ImageBrowserIndexCache = ImageBrowserIndexCache(),
         thumbnailCache: ImageBrowserThumbnailCache = ImageBrowserThumbnailCache(thumbnailMaxPixelSize: ImageBrowserViewModel.thumbnailMaxPixelSize)) {
        self.indexCache = indexCache
        self.thumbnailCache = thumbnailCache
    }

    func updateSessions(allSessions: [Session], seedSession: Session) {
        ImageBrowserPerfMetrics.markOpenTapped()
        self.allSessions = allSessions
        var byKey: [SessionCacheKey: Session] = [:]
        byKey.reserveCapacity(allSessions.count)
        for session in allSessions {
            let key = sessionKey(for: session)
            if byKey[key] == nil {
                byKey[key] = session
            }
        }
        byKey[sessionKey(for: seedSession)] = seedSession
        self.sessionByKey = byKey
        self.projectByKey = Self.projects(for: byKey)
        self.seedSessionID = seedSession.id
        firstThumbnailLogged = false

        // Selected session first: filter to its project (if any) and its agent.
        selectedProject = projectByKey[sessionKey(for: seedSession)]
        selectedSources = [seedSession.source]

        // Keep previously indexed items; rebuild visible list immediately from what we already have.
        recomputeVisibleItems()

        // Then ensure selected session is indexed first, followed by background indexing for other sessions in scope.
        loadSelectedSessionFirst(seedSession)
    }

    func markWindowShown() {
        ImageBrowserPerfMetrics.markWindowShown()
    }

    func onFiltersChanged() {
        cachedScopeSessions = nil
        recomputeVisibleItems()
        scheduleBackgroundIndexingIfNeeded()
    }

    /// Picks up new images: takes the current session list (new sessions, newer
    /// modification dates) and re-indexes every session in scope whose file
    /// changed. Filters and selection stay as they are.
    func refresh() {
        let latest = sessionsProvider?() ?? allSessions
        if latest.count != allSessions.count || zip(latest, allSessions).contains(where: { $0.id != $1.id || $0.modifiedAt != $1.modifiedAt }) {
            allSessions = latest
            var byKey: [SessionCacheKey: Session] = [:]
            byKey.reserveCapacity(latest.count)
            for session in latest where byKey[sessionKey(for: session)] == nil {
                byKey[sessionKey(for: session)] = session
            }
            sessionByKey = byKey
            projectByKey = Self.projects(for: byKey)
        }
        if backgroundTask != nil || selectedTask != nil {
            refreshPending = true
            return
        }
        scheduleBackgroundIndexingIfNeeded()
    }

    var availableProjects: [String] {
        if let cachedAvailableProjects { return cachedAvailableProjects }
        let sorted = Array(Set(projectByKey.values)).sorted()
        cachedAvailableProjects = sorted
        return sorted
    }

    var availableSources: [SessionSource] {
        if let cachedAvailableSources { return cachedAvailableSources }
        let present = Set(allSessions.map(\.source))
        let sources = SessionSource.allCases.filter { present.contains($0) }
        cachedAvailableSources = sources
        return sources
    }

    var allCodingSources: Set<SessionSource> {
        Set(availableSources.filter { $0 != .openclaw })
    }

    var isAllCodingAgentsSelected: Bool {
        let allCoding = allCodingSources
        if allCoding.isEmpty { return selectedSources.isEmpty }
        return selectedSources == allCoding
    }

    func loadedUserPromptText(for item: Item) -> String? {
        guard let session = sessionByKey[sessionKey(source: item.sessionSource, id: item.sessionID)] else { return nil }
        guard !session.events.isEmpty else { return nil }
        guard session.events.indices.contains(item.lineIndex) else { return nil }
        guard session.events[item.lineIndex].kind == .user else { return nil }
        let text = session.events[item.lineIndex].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    func requestThumbnail(for item: Item) {
        if thumbnails[item.id] != nil || failedThumbnailIDs.contains(item.id) { return }

        let key = item.imageKey
        if let present = thumbnailCache.thumbnailIfPresent(for: key) {
            thumbnails[item.id] = present
            if !firstThumbnailLogged {
                firstThumbnailLogged = true
                ImageBrowserPerfMetrics.markFirstThumbnailShown()
            }
            return
        }

        let thumbnailCache = thumbnailCache
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Decode the session payload only on a cache miss: a disk hit
                // needs none of it.
                let img = try thumbnailCache.loadOrCreateThumbnail(for: key) {
                    try CodexSessionImagePayload.decodeImageData(
                        payload: item.payload,
                        maxDecodedBytes: 25 * 1024 * 1024,
                        shouldCancel: { Task.isCancelled }
                    )
                }
                guard let self else { return }
                if Task.isCancelled { return }
                await MainActor.run {
                    self.thumbnails[item.id] = img
                    if !self.firstThumbnailLogged {
                        self.firstThumbnailLogged = true
                        ImageBrowserPerfMetrics.markFirstThumbnailShown()
                    }
                }
            } catch is CancellationError {
                // Scrolled away; a later appearance asks again.
            } catch {
                // Best-effort thumbnail: show the placeholder glyph instead of a spinner.
                await MainActor.run { [weak self] in
                    _ = self?.failedThumbnailIDs.insert(item.id)
                }
            }
        }
    }

    func cancelBackgroundWork() {
        selectedTask?.cancel()
        selectedTask = nil
        backgroundTask?.cancel()
        backgroundTask = nil
    }
}

private extension ImageBrowserViewModel {
    private func sessionKey(for session: Session) -> SessionCacheKey {
        sessionKey(source: session.source, id: session.id)
    }

    private func sessionKey(source: SessionSource, id: String) -> SessionCacheKey {
        SessionCacheKey(source: source, id: id)
    }

    func loadSelectedSessionFirst(_ seedSession: Session) {
        selectedTask?.cancel()
        selectedTask = Task { [weak self] in
            guard let self else { return }
            let seedKey = sessionKey(for: seedSession)
            if itemsBySessionKey[seedKey] != nil,
               let currentSig = Self.fileSignature(forPath: seedSession.filePath),
               sessionSignatureBySessionKey[seedKey] == currentSig {
                recomputeVisibleItems()
                state = .loaded
                if selectedItemID == nil, let first = items.first {
                    selectedItemID = first.id
                }
                selectedTask = nil
                scheduleBackgroundIndexingIfNeeded()
                return
            }

            state = .loadingSelected

            let index = await indexCache.getOrBuildIndex(for: seedSession, maxMatches: 400, shouldCancel: { Task.isCancelled })
            if Task.isCancelled { return }

            let newItems = buildItems(for: seedSession, index: index)
            itemsBySessionKey[seedKey] = newItems
            sessionSignatureBySessionKey[seedKey] = index.signature
            recomputeVisibleItems()

            ImageBrowserPerfMetrics.markSelectedIndexReady(imageCount: newItems.count)

            // Auto-select first item when opening.
            if selectedItemID == nil, let first = items.first {
                selectedItemID = first.id
            }

            selectedTask = nil
            scheduleBackgroundIndexingIfNeeded()
        }
    }

    /// Indexes the sessions in scope that are new or whose file changed since they
    /// were indexed (a session file only changes by growing, so a re-index scans
    /// just the appended lines). Files are compared off the main actor, and the
    /// grid is updated at most every 0.3 s rather than once per session.
    func scheduleBackgroundIndexingIfNeeded() {
        backgroundTask?.cancel()
        refreshPending = false

        let scopeSessions = sessionsMatchingCurrentFilters()
        let known = sessionSignatureBySessionKey
        let missing = Set(scopeSessions.lazy.map { self.sessionKey(for: $0) }.filter { self.itemsBySessionKey[$0] == nil })
        guard !scopeSessions.isEmpty else {
            state = .loaded
            backgroundTask = nil
            return
        }
        // A refresh that only re-checks indexed sessions keeps the grid as it is.
        if !missing.isEmpty { state = .indexingBackground }

        backgroundTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var batch: [(key: SessionCacheKey, items: [Item], signature: ImageBrowserFileSignature)] = []
            var lastPublish = ContinuousClock.now
            var scanned = 0
            for session in scopeSessions {
                if Task.isCancelled { break }
                let key = SessionCacheKey(source: session.source, id: session.id)
                if !missing.contains(key), let indexed = known[key],
                   Self.fileSignature(forPath: session.filePath) == indexed {
                    continue
                }
                let index = await self.indexCache.getOrBuildIndex(for: session, maxMatches: 400, shouldCancel: { Task.isCancelled })
                if Task.isCancelled { break }
                let built = await MainActor.run { self.buildItems(for: session, index: index) }
                batch.append((key, built, index.signature))
                scanned += 1
                ImageBrowserPerfMetrics.logBackgroundProgress(scannedSessions: scanned, totalSessions: missing.count)
                if lastPublish.duration(to: .now) >= .milliseconds(300) {
                    let ready = batch
                    batch = []
                    lastPublish = .now
                    await MainActor.run { self.apply(ready) }
                }
            }
            let ready = batch
            await MainActor.run {
                self.apply(ready)
                guard !Task.isCancelled else { return }
                self.state = .loaded
                self.backgroundTask = nil
                if self.refreshPending { self.scheduleBackgroundIndexingIfNeeded() }
            }
        }
    }

    private func apply(_ batch: [(key: SessionCacheKey, items: [Item], signature: ImageBrowserFileSignature)]) {
        guard !batch.isEmpty else { return }
        for entry in batch {
            itemsBySessionKey[entry.key] = entry.items
            sessionSignatureBySessionKey[entry.key] = entry.signature
        }
        recomputeVisibleItems()
    }

    private static func projects(for sessions: [SessionCacheKey: Session]) -> [SessionCacheKey: String] {
        var projects: [SessionCacheKey: String] = [:]
        projects.reserveCapacity(sessions.count)
        for (key, session) in sessions {
            if let name = session.rowRepoName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                projects[key] = name
            }
        }
        return projects
    }

    func sessionsMatchingCurrentFilters() -> [Session] {
        if let cachedScopeSessions { return cachedScopeSessions }
        let projectFilter = selectedProject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = (projectFilter?.isEmpty == false) ? projectFilter : nil

        let sources = selectedSources
        if sources.isEmpty { return [] }
        let scope = allSessions.filter { s in
            if !sources.contains(s.source) { return false }
            if let project, projectByKey[sessionKey(for: s)] != project { return false }
            return true
        }.sorted(by: { $0.modifiedAt > $1.modifiedAt })
        cachedScopeSessions = scope
        return scope
    }

    func recomputeVisibleItems() {
        let sessions = sessionsMatchingCurrentFilters()
        let sessionKeys = Set(sessions.map { sessionKey(for: $0) })

        var merged: [Item] = []
        merged.reserveCapacity(256)
        for key in sessionKeys {
            if let list = itemsBySessionKey[key] {
                merged.append(contentsOf: list)
            }
        }

        merged.sort { a, b in
            if a.sessionModifiedAt != b.sessionModifiedAt { return a.sessionModifiedAt > b.sessionModifiedAt }
            if a.sessionID != b.sessionID { return a.sessionID > b.sessionID }
            return a.sortOffset > b.sortOffset
        }

        // A refresh that found nothing new must not re-render the grid.
        guard merged != items else { return }
        items = merged

        // Prune thumbnail dictionary to visible items only.
        let visibleIDs = Set(merged.map(\.id))
        thumbnails = thumbnails.filter { visibleIDs.contains($0.key) }

        if let selectedItemID, !visibleIDs.contains(selectedItemID) {
            self.selectedItemID = merged.first?.id
        }
    }
}

// `buildItems` sits in its own internal extension rather than the fileprivate one
// above so `InlineSessionImageMappingTests` can call it. It is the whole of the
// "which prompt does this image belong to?" decision for the browser and the only
// pure function in here — everything around it needs a populated view model — so
// testing it any other way means driving async indexing and asserting on published
// state. Nothing outside this file calls it; the widened access exists for the test.
extension ImageBrowserViewModel {
    func buildItems(for session: Session, index: ImageBrowserStoredIndex) -> [Item] {
        let sessionProject = projectByKey[sessionKey(for: session)] ?? session.rowRepoName // once per session, not per image
        switch session.source {
        case .opencode:
            let images = index.openCodeImages ?? []

            var messageToUserEventIndex: [String: Int] = [:]
            var messageToFirstEventIndex: [String: Int] = [:]
            messageToUserEventIndex.reserveCapacity(64)
            messageToFirstEventIndex.reserveCapacity(64)

            for (idx, ev) in session.events.enumerated() {
                guard let mid = ev.messageID, mid.hasPrefix("msg_") else { continue }
                if messageToFirstEventIndex[mid] == nil { messageToFirstEventIndex[mid] = idx }
                if ev.kind == .user, messageToUserEventIndex[mid] == nil { messageToUserEventIndex[mid] = idx }
            }

            var out: [Item] = []
            out.reserveCapacity(min(images.count, 64))

            for (i, stored) in images.enumerated() {
                let span = Base64ImageDataURLScanner.Span(
                    startOffset: stored.startOffset,
                    endOffset: stored.endOffset,
                    mediaType: stored.mediaType,
                    base64PayloadOffset: stored.base64PayloadOffset,
                    base64PayloadLength: stored.base64PayloadLength,
                    approxBytes: stored.approxBytes
                )

                let fileURL = URL(fileURLWithPath: stored.partFilePath)
                let fileSignature = Self.fileSignature(forPath: stored.partFilePath)
                    ?? ImageBrowserFileSignature(filePath: stored.partFilePath, fileSizeBytes: 0, modifiedAtUnixSeconds: 0)

                let eventIndex = messageToUserEventIndex[stored.messageID] ?? messageToFirstEventIndex[stored.messageID] ?? 0
                let eventID: String = session.events.indices.contains(eventIndex) ? session.events[eventIndex].id : ""

                out.append(
                    Item(
                        sessionID: session.id,
                        sessionTitle: session.title,
                        sessionModifiedAt: session.modifiedAt,
                        sessionFileURL: fileURL,
                        sessionSource: session.source,
                        sessionProject: sessionProject,
                        sessionImageIndex: i + 1,
                        lineIndex: eventIndex,
                        eventID: eventID,
                        userPromptIndex: userPromptIndex(for: session, eventIndex: eventIndex),
                        payload: .base64(sourceURL: fileURL, span: span),
                        fileSignature: fileSignature
                    )
                )
            }

            return out

        case .copilot:
            let attachments = index.copilotAttachments ?? []

            var eventIndexByEventID: [String: Int] = [:]
            eventIndexByEventID.reserveCapacity(min(attachments.count, 64))
            for (idx, ev) in session.events.enumerated() {
                eventIndexByEventID[ev.id] = idx
            }

            var out: [Item] = []
            out.reserveCapacity(min(attachments.count, 64))
            for (i, att) in attachments.enumerated() {
                let eventID = session.id + String(format: "-%04d", att.eventSequenceIndex)
                let eventIndex = eventIndexByEventID[eventID] ?? 0

                let sig = Self.fileSignature(forPath: att.filePath)
                    ?? ImageBrowserFileSignature(filePath: att.filePath, fileSizeBytes: att.fileSizeBytes, modifiedAtUnixSeconds: 0)
                let url = URL(fileURLWithPath: att.filePath)

                out.append(
                    Item(
                        sessionID: session.id,
                        sessionTitle: session.title,
                        sessionModifiedAt: session.modifiedAt,
                        sessionFileURL: url,
                        sessionSource: session.source,
                        sessionProject: sessionProject,
                        sessionImageIndex: i + 1,
                        lineIndex: eventIndex,
                        eventID: eventID,
                        userPromptIndex: userPromptIndex(for: session, eventIndex: eventIndex),
                        payload: .file(fileURL: url, mediaType: att.mediaType, fileSizeBytes: att.fileSizeBytes),
                        fileSignature: sig
                    )
                )
            }
            return out

        case .antigravity:
            let images = index.antigravityImages ?? []
            var out: [Item] = []
            out.reserveCapacity(min(images.count, 64))

            for (i, image) in images.enumerated() {
                let url = URL(fileURLWithPath: image.filePath)
                let sig = Self.fileSignature(forPath: image.filePath)
                    ?? ImageBrowserFileSignature(filePath: image.filePath, fileSizeBytes: image.fileSizeBytes, modifiedAtUnixSeconds: 0)
                let eventIndex = session.events.indices.contains(0) ? 0 : -1
                let eventID = session.events.first?.id ?? "\(session.id)-0001"

                out.append(
                    Item(
                        sessionID: session.id,
                        sessionTitle: session.title,
                        sessionModifiedAt: session.modifiedAt,
                        sessionFileURL: url,
                        sessionSource: session.source,
                        sessionProject: sessionProject,
                        sessionImageIndex: i + 1,
                        lineIndex: max(0, image.lineIndex),
                        eventID: eventID,
                        userPromptIndex: eventIndex >= 0 ? userPromptIndex(for: session, eventIndex: eventIndex) : nil,
                        payload: .file(fileURL: url, mediaType: image.mediaType, fileSizeBytes: image.fileSizeBytes),
                        fileSignature: sig
                    )
                )
            }
            return out

        default:
            // The canonical path, not a decoded cache copy: for a compressed Codex
            // rollout the span offsets point into the decoded bytes, and
            // `decodeImageData` resolves that copy when it reads, so an evicted copy
            // is rebuilt instead of failing.
            let url = URL(fileURLWithPath: session.filePath)
            let signature = index.signature
            // The same rule the transcript uses, from the same implementation — see
            // `ImageUserTurnResolver`, which exists because this used to be a second copy
            // that drifted out of step with the transcript's over several releases.
            //
            // `antigravityFallsBackToFirstEvent: false`: Antigravity is handled by its own
            // `case` arm above and never reaches here, so the transcript's empty-session
            // fallback would be dead code on this path.
            let turns = ImageUserTurnResolver(session: session, antigravityFallsBackToFirstEvent: false)

            var out: [Item] = []
            out.reserveCapacity(min(index.spans.count, 64))

            func fallbackEventID(forStoredLineIndex storedLineIndex: Int) -> String {
                switch session.source {
                case .openclaw:
                    let base = sha256Hex(url.path)
                    return base + String(format: "-%06d", storedLineIndex + 1)
                default:
                    return SessionIndexer.eventID(forPath: url.path, index: storedLineIndex)
                }
            }

            for (i, stored) in index.spans.enumerated() {
                let span = Base64ImageDataURLScanner.Span(
                    startOffset: stored.startOffset,
                    endOffset: stored.endOffset,
                    mediaType: stored.mediaType,
                    base64PayloadOffset: stored.base64PayloadOffset,
                    base64PayloadLength: stored.base64PayloadLength,
                    approxBytes: stored.approxBytes
                )

                let openClawEventID: String? = {
                    guard session.source == .openclaw else { return nil }
                    return fallbackEventID(forStoredLineIndex: stored.lineIndex)
                }()

                let openClawEventIndex: Int? = {
                    guard let openClawEventID else { return nil }
                    if let exactUser = session.events.firstIndex(where: { $0.kind == .user && $0.id == openClawEventID }) { return exactUser }
                    if let exact = session.events.firstIndex(where: { $0.id == openClawEventID }) { return exact }
                    return session.events.firstIndex(where: { $0.id.hasPrefix(openClawEventID) })
                }()

                let resolvedEventIndex = openClawEventIndex ?? stored.lineIndex
                // The line-space lookup (Grok, Claude) takes `stored.lineIndex` directly
                // rather than `resolvedEventIndex`: the two are equal here (only OpenClaw
                // sets `openClawEventIndex`) but they mean different things, and this one
                // wants the file line.
                let resolvedUserEventIndex = turns.lineSpaceUserEventIndex(forFileLineIndex: stored.lineIndex)
                    ?? turns.nearestUserEventIndex(for: resolvedEventIndex)
                    ?? resolvedEventIndex

                out.append(
                    Item(
                        sessionID: session.id,
                        sessionTitle: session.title,
                        sessionModifiedAt: session.modifiedAt,
                        sessionFileURL: url,
                        sessionSource: session.source,
                        sessionProject: sessionProject,
                        sessionImageIndex: i + 1,
                        lineIndex: resolvedUserEventIndex,
                        eventID: openClawEventID
                            ?? (session.events.indices.contains(resolvedUserEventIndex) ? session.events[resolvedUserEventIndex].id : fallbackEventID(forStoredLineIndex: stored.lineIndex)),
                        userPromptIndex: userPromptIndex(for: session, eventIndex: resolvedUserEventIndex),
                        payload: .base64(sourceURL: url, span: span),
                        fileSignature: signature
                    )
                )
            }

            return out
        }
    }
}

private extension ImageBrowserViewModel {
    nonisolated static func fileSignature(forPath path: String) -> ImageBrowserFileSignature? {
        do {
            // A compressed Codex rollout is signed by its `.jsonl.zst` file, matching
            // `ImageBrowserIndexCache.fileSignature(forPath:)`.
            let statPath = CodexRolloutStorage.storageURL(for: URL(fileURLWithPath: path))?.path ?? path
            let attrs = try FileManager.default.attributesOfItem(atPath: statPath)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modDate = (attrs[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
            return ImageBrowserFileSignature(
                filePath: path,
                fileSizeBytes: size,
                modifiedAtUnixSeconds: Int64(modDate.timeIntervalSince1970)
            )
        } catch {
            return nil
        }
    }

    func userPromptIndex(for session: Session, eventIndex: Int) -> Int? {
        guard eventIndex >= 0 else { return nil }
        guard !session.events.isEmpty else { return nil }

        var userIndex: Int? = nil
        var seenUsers = 0
        for (idx, event) in session.events.enumerated() {
            if event.kind == .user {
                if idx <= eventIndex {
                    userIndex = seenUsers
                } else if userIndex == nil {
                    userIndex = seenUsers
                }
                seenUsers += 1
            }
            if idx > eventIndex, userIndex != nil { break }
        }
        return userIndex
    }
}
