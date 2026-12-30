import AppKit
import DaemonClient
import DesignSystem
import Foundation

extension ReaderViewModel {
    public func currentEnhanceOptions() -> EnhanceOptionsDto {
        let profile = selectedProfile
        return EnhanceOptionsDto(
            preset: "balanced",
            scale: profile.clampedScale(UInt8(clamping: enhanceScale)),
            noiseLevel: profile.clampedNoise(Int8(enhanceNoise)),
            engine: profile.id,
            hybridBw: (selectedEngineId == "apisr-coreml" && enhanceScale == 2 && hybridBwRouting) ? true : nil
        )
    }

    public func toggleAiQuick() {
        aiEnhanceOn.toggle()
        if aiEnhanceOn {
            showEdgeToast("已开启 AI 增强 · \(selectedProfile.displayName)")
        } else {
            showEdgeToast("已关闭 AI 增强")
        }
    }

    public func applyAiConfig(
        engineId: String,
        scale: Int? = nil,
        noise: Int,
        hybridBwRouting: Bool? = nil,
        enableIfOff: Bool
    ) {
        let normalized = EngineCatalog.normalizeEngineId(engineId)
        let profile = EngineCatalog.profile(id: normalized, in: engines)
        let targetScale = Int(profile.clampedScale(UInt8(clamping: scale ?? enhanceScale)))
        let targetNoise = Int(profile.clampedNoise(Int8(noise)) ?? Int8(noise))

        let engineChanged = (selectedEngineId != normalized)
        let scaleChanged = (enhanceScale != targetScale)
        let noiseChanged = profile.supportsNoise && (enhanceNoise != targetNoise)
        let hybridChanged = hybridBwRouting.map { $0 != self.hybridBwRouting } ?? false
        let anyChanged = engineChanged || scaleChanged || noiseChanged || hybridChanged

        isApplyingAiConfig = true
        if engineChanged {
            selectedEngineId = normalized
        }
        if scaleChanged {
            enhanceScale = targetScale
        }
        if noiseChanged {
            enhanceNoise = targetNoise
        }
        if let hybridBwRouting, hybridChanged {
            self.hybridBwRouting = hybridBwRouting
        }
        isApplyingAiConfig = false

        // Always persist both global defaults and current book's AI config when applied.
        ReaderPrefsStore.saveEngineId(normalized)
        ReaderPrefsStore.saveEnhanceScale(targetScale)
        ReaderPrefsStore.saveEnhanceNoise(targetNoise)
        bookAiEngineId = normalized
        bookAiScale = targetScale
        bookAiNoise = targetNoise
        if !sourcePath.isEmpty {
            saveCurrentPref()
        }

        if enableIfOff && !aiEnhanceOn {
            if anyChanged {
                clearEnhancedCacheState()
            }
            aiEnhanceOn = true
        } else if anyChanged {
            handleAiSettingsChanged()
        }
    }

    func restoreBookOrGlobalAiPref(from savedPref: BookReaderPref) {
        let rawEngine: String
        let rawScale: Int
        let rawNoise: Int
        if let bookEngine = savedPref.aiEngineId, !bookEngine.isEmpty {
            rawEngine = EngineCatalog.normalizeEngineId(bookEngine)
            rawScale = savedPref.aiScale ?? ReaderPrefsStore.loadEnhanceScale()
            rawNoise = savedPref.aiNoise ?? ReaderPrefsStore.loadEnhanceNoise()
        } else {
            rawEngine = ReaderPrefsStore.loadEngineId()
            rawScale = ReaderPrefsStore.loadEnhanceScale()
            rawNoise = ReaderPrefsStore.loadEnhanceNoise()
        }

        let profiles = engineProfiles
        let resolvedId: String
        if profiles.contains(where: { $0.id == rawEngine && $0.available }) {
            resolvedId = rawEngine
        } else if let firstReady = profiles.first(where: { $0.available }) {
            resolvedId = firstReady.id
        } else {
            resolvedId = rawEngine
        }
        let profile = EngineCatalog.profile(id: resolvedId, in: engines)
        let clampedScale = Int(profile.clampedScale(UInt8(clamping: rawScale)))
        let clampedNoise: Int
        if let n = profile.clampedNoise(Int8(clamping: rawNoise)) {
            clampedNoise = Int(n)
        } else {
            clampedNoise = min(3, max(0, rawNoise))
        }

        let prevRestoring = isRestoringBookAiPref
        let prevApplying = isApplyingAiConfig
        isRestoringBookAiPref = true
        isApplyingAiConfig = true
        if selectedEngineId != resolvedId {
            selectedEngineId = resolvedId
        }
        if enhanceScale != clampedScale {
            enhanceScale = clampedScale
        }
        if enhanceNoise != clampedNoise {
            enhanceNoise = clampedNoise
        }
        isApplyingAiConfig = prevApplying
        isRestoringBookAiPref = prevRestoring
    }

    func preheatCurrentEngine() {
        let opts = currentEnhanceOptions()
        Task { [weak self] in
            guard let self else { return }
            try? await self.client.preheatReaderEngine(options: opts)
        }
    }

    func scheduleContentClassificationIfNeeded() {
        let limit = min(BookContentClassifier.maxSampledPages, totalPages)
        guard limit > 0, !sourcePath.isEmpty else { return }
        if detectedContentKind == .color { return }

        let frontPaths = (0..<limit).compactMap { originalFiles[$0]?.path }
        let paths: [String]
        if frontPaths.count >= limit {
            paths = frontPaths
        } else {
            let frontSet = Set(0..<limit)
            let extraKeys = originalFiles.keys
                .filter { !frontSet.contains($0) }
                .sorted { lhs, rhs in
                    let dl = abs(lhs - pageIndex)
                    let dr = abs(rhs - pageIndex)
                    return dl == dr ? lhs < rhs : dl < dr
                }
            paths = frontPaths + extraKeys.prefix(limit - frontPaths.count).compactMap { originalFiles[$0]?.path }
        }
        guard !paths.isEmpty, paths != classifiedSamplePaths else { return }
        classifiedSamplePaths = paths

        let gen = sessionGeneration
        let src = sourcePath
        contentClassifyTask?.cancel()
        contentClassifyTask = Task { @MainActor [weak self] in
            let kind = await Task.detached(priority: .utility) {
                BookContentClassifier.classify(paths: paths)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == gen,
                  self.sourcePath == src else { return }
            self.detectedContentKind = kind
        }
    }


    public func loadEngines() async {
        guard let list = try? await client.listEngines() else { return }
        engines = list
        let profiles = engineProfiles
        let normalized = EngineCatalog.normalizeEngineId(selectedEngineId)
        let selected: EngineProfile?
        if let match = profiles.first(where: { $0.id == normalized && $0.available }) {
            selected = match
        } else if let firstReady = profiles.first(where: { $0.available }) {
            selected = firstReady
        } else {
            selected = nil
        }
        if let selected {
            if selectedEngineId != selected.id {
                selectedEngineId = selected.id
            }
            let clampedScale = Int(selected.clampedScale(UInt8(clamping: enhanceScale)))
            if enhanceScale != clampedScale {
                enhanceScale = clampedScale
            }
            if let clampedNoise = selected.clampedNoise(Int8(enhanceNoise)),
               enhanceNoise != Int(clampedNoise) {
                enhanceNoise = Int(clampedNoise)
            }
        }
    }


    // MARK: - Core ML Reader AI Pipeline

    func handleAiToggleChanged() {
        guard !sourcePath.isEmpty else { return }
        if aiEnhanceOn {
            Task { [weak self] in
                guard let self else { return }
                try? await self.client.preheatReaderEngine(options: self.currentEnhanceOptions())
            }
            scheduleAiSync()
        } else {
            aiSyncTask?.cancel()
            aiSyncTask = nil
            inFlightAiPages.removeAll()
            inFlightAiSignature = ""
            needsAiResyncAfterInFlight = false
            aiGeneration &+= 1
            isEnhancing = false
            enhanceMessage = nil
            instantPreviewImages.removeAll()
            let missing = visibleIndexes.filter { originalImages[$0] == nil }
            if !missing.isEmpty {
                Task { [weak self] in
                    await self?.ensurePagesLoaded(missing)
                }
            }
            if !colorFilter.isIdentity {
                scheduleColorFilter(for: visibleIndexes)
            }
            Task { try? await client.cancelReaderEnhance() }
        }
    }

    private func clearEnhancedCacheState() {
        enhancedFiles.removeAll()
        enhancedImages.removeAll()
        instantPreviewImages.removeAll()
        decodedEnhancedMaxPx.removeAll()
        inFlightAiPages.removeAll()
        inFlightAiSignature = ""
        needsAiResyncAfterInFlight = false
    }

    func handleAiSettingsChanged() {
        clearEnhancedCacheState()
        guard !isApplyingAiConfig else { return }
        guard !sourcePath.isEmpty else { return }
        let missing = visibleIndexes.filter { originalImages[$0] == nil }
        if !missing.isEmpty {
            Task { [weak self] in
                await self?.ensurePagesLoaded(missing)
            }
        }
        guard aiEnhanceOn else { return }
        preheatCurrentEngine()
        scheduleAiSync()
    }

    func currentAiSignature(_ opts: EnhanceOptionsDto) -> String {
        "\(sourcePath)|\(opts.engine ?? "")|\(opts.scale ?? 0)|\(opts.noiseLevel ?? 0)|\(opts.tta ?? false)|\(hybridBwRouting)"
    }

    public func scheduleAiSync() {
        guard aiEnhanceOn, !sourcePath.isEmpty else { return }
        let vis = visibleIndexes
        let total = totalPages
        let src = sourcePath
        let jid = jobId
        let opts = currentEnhanceOptions()
        let sig = currentAiSignature(opts)

        let isRapid = ReaderAiPrefetchPlanner.isRapidFlip(since: lastPageTurnAt)
        let prefetch = isRapid ? [] : ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: vis,
            pageIndex: pageIndex,
            viewMode: viewMode,
            spread: spread,
            totalPages: total,
            coverOffset: coverOffset,
            widePages: activeWidePages
        )
        let targetIndexes = vis + prefetch
        let uncachedVisNow = vis.filter { enhancedFiles[$0] == nil }

        // If the backend is already enhancing the exact page(s) the user just turned to,
        // do NOT cancel and restart — let the in-flight inference finish and re-sync after.
        if !inFlightAiPages.isEmpty,
           !ReaderAiPrefetchPlanner.shouldCancelInFlight(
               uncachedVisible: uncachedVisNow,
               inFlightPages: inFlightAiPages,
               currentSignature: sig,
               inFlightSignature: inFlightAiSignature
           ) {
            let evictedVis = vis.filter { enhancedFiles[$0] != nil && enhancedImages[$0] == nil }
            if !evictedVis.isEmpty {
                Task { [weak self] in
                    await self?.decodeEnhancedPages(evictedVis)
                }
            }
            needsAiResyncAfterInFlight = true
            return
        }

        aiSyncTask?.cancel()
        aiGeneration &+= 1
        let gen = aiGeneration
        needsAiResyncAfterInFlight = false
        let missingLookup = targetIndexes.filter { enhancedFiles[$0] == nil }.map { UInt32($0) }

        aiSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.aiGeneration == gen {
                    self.inFlightAiPages.removeAll()
                    self.inFlightAiSignature = ""
                    self.isEnhancing = false
                    if self.needsAiResyncAfterInFlight {
                        self.needsAiResyncAfterInFlight = false
                        self.scheduleAiSync()
                    }
                }
            }
            guard !Task.isCancelled, self.aiGeneration == gen, self.aiEnhanceOn else { return }

            if isRapid {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, self.aiGeneration == gen, self.aiEnhanceOn else { return }
            }

            if !missingLookup.isEmpty {
                if let cached = try? await self.client.lookupReaderEnhancePages(
                    source: src,
                    jobId: jid,
                    pageIndexes: missingLookup,
                    options: opts
                ) {
                    guard !Task.isCancelled, self.aiGeneration == gen else { return }
                    for file in cached {
                        self.enhancedFiles[Int(file.index)] = file
                    }
                    await self.decodeEnhancedPages(cached.map { Int($0.index) })
                }
            }

            let evictedCached = targetIndexes.filter { self.enhancedFiles[$0] != nil && self.enhancedImages[$0] == nil }
            if !evictedCached.isEmpty {
                await self.decodeEnhancedPages(evictedCached)
                guard !Task.isCancelled, self.aiGeneration == gen else { return }
            }

            let uncachedVisible = vis.filter { self.enhancedFiles[$0] == nil }.map { UInt32($0) }
            let uncachedNext = prefetch.filter { self.enhancedFiles[$0] == nil }.map { UInt32($0) }

            let toEnhance = uncachedVisible + uncachedNext
            guard !toEnhance.isEmpty else {
                self.isEnhancing = false
                self.enhanceMessage = "当前页已增强"
                return
            }

            if ReaderAiPrefetchPlanner.shouldCancelInFlight(
                uncachedVisible: uncachedVisible.map(Int.init),
                inFlightPages: self.inFlightAiPages,
                currentSignature: sig,
                inFlightSignature: self.inFlightAiSignature
            ) {
                try? await self.client.cancelReaderEnhance()
                guard !Task.isCancelled, self.aiGeneration == gen, self.aiEnhanceOn else { return }
            }

            self.isEnhancing = true
            if !uncachedVisible.isEmpty {
                self.generateInstantPreviews(for: uncachedVisible.map(Int.init))
            }
            self.enhanceMessage = self.isShowingInstantPreviewForVisible
                ? "实时超清预览 · AI 精修中..."
                : "正在增强 \(toEnhance.count) 页..."
            do {
                // Enhance visible pages one-by-one when >1 so the first page appears immediately;
                // prefetch remains batched to overlap Decode || CoreML || Encode.
                if !uncachedVisible.isEmpty {
                    self.inFlightAiSignature = sig
                    self.inFlightAiPages = Set(uncachedVisible.map(Int.init))
                    if uncachedVisible.count == 1 {
                        let res = try await self.client.enhanceReaderPages(
                            source: src,
                            jobId: jid,
                            pageIndexes: uncachedVisible,
                            options: opts
                        )
                        guard !Task.isCancelled, self.aiGeneration == gen else { return }
                        for file in res {
                            self.enhancedFiles[Int(file.index)] = file
                        }
                        await self.decodeEnhancedPages(res.map { Int($0.index) })
                    } else {
                        var doneCount = 0
                        for pageIdx in uncachedVisible {
                            guard !Task.isCancelled, self.aiGeneration == gen else { return }
                            let res = try await self.client.enhanceReaderPages(
                                source: src,
                                jobId: jid,
                                pageIndexes: [pageIdx],
                                options: opts
                            )
                            guard !Task.isCancelled, self.aiGeneration == gen else { return }
                            for file in res {
                                self.enhancedFiles[Int(file.index)] = file
                            }
                            await self.decodeEnhancedPages(res.map { Int($0.index) })
                            doneCount += 1
                            self.inFlightAiPages.remove(Int(pageIdx))
                            if doneCount < uncachedVisible.count {
                                self.enhanceMessage = "已完成 \(doneCount)/\(uncachedVisible.count) 页 · AI 精修中..."
                            }
                        }
                    }
                }
                if !uncachedNext.isEmpty && !Task.isCancelled && self.aiGeneration == gen {
                    self.inFlightAiSignature = sig
                    self.inFlightAiPages = Set(uncachedNext.map(Int.init))
                    let res = try await self.client.enhanceReaderPages(
                        source: src,
                        jobId: jid,
                        pageIndexes: uncachedNext,
                        options: opts
                    )
                    guard !Task.isCancelled, self.aiGeneration == gen else { return }
                    for file in res {
                        self.enhancedFiles[Int(file.index)] = file
                    }
                    await self.decodeEnhancedPages(res.map { Int($0.index) })
                }
                self.enhanceMessage = "当前页已增强"
            } catch {
                if !Task.isCancelled && self.aiGeneration == gen {
                    self.enhanceMessage = error.localizedDescription
                }
            }
        }
    }

    public func cancelEnhance() async {
        aiSyncTask?.cancel()
        aiGeneration &+= 1
        isEnhancing = false
        do {
            try await client.cancelReaderEnhance()
            enhanceMessage = "已取消增强"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func refreshEnhanceCacheStats() async {
        enhanceCacheStats = try? await client.readerEnhanceCacheStats()
    }

    public func clearEnhanceCache() async {
        do {
            let res = try await client.clearReaderEnhanceCache()
            enhancedFiles.removeAll()
            enhancedImages.removeAll()
            instantPreviewImages.removeAll()
            decodedEnhancedMaxPx.removeAll()
            await refreshEnhanceCacheStats()
            let fmt = ByteCountFormatter.string(fromByteCount: Int64(res.bytesFreed), countStyle: .file)
            enhanceMessage = "已清理 \(res.removed) 项 (\(fmt))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

}

public enum ReaderAiPrefetchPlanner {
    public static func prefetchIndexes(
        visible: [Int],
        pageIndex: Int,
        viewMode: ReaderViewMode,
        spread: SpreadMode,
        totalPages: Int,
        coverOffset: Bool,
        widePages: Set<Int> = []
    ) -> [Int] {
        guard totalPages > 0, let last = visible.last else { return [] }
        if viewMode == .webtoon {
            return last + 1 < totalPages ? [last + 1] : []
        }
        let nextStart = ReaderNavigation.stepIndex(
            index: pageIndex,
            dir: 1,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: widePages
        )
        guard nextStart != pageIndex, nextStart > last else { return [] }
        let nextSpread = ReaderNavigation.visiblePageIndexes(
            index: nextStart,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: widePages
        )
        let visSet = Set(visible)
        return nextSpread.filter { !visSet.contains($0) }
    }

    public static func directionalPreloadIndexes(
        visible: [Int],
        pageIndex: Int,
        direction: Int,
        viewMode: ReaderViewMode,
        spread: SpreadMode,
        totalPages: Int,
        coverOffset: Bool,
        widePages: Set<Int> = []
    ) -> [Int] {
        if direction >= 0 {
            return prefetchIndexes(
                visible: visible,
                pageIndex: pageIndex,
                viewMode: viewMode,
                spread: spread,
                totalPages: totalPages,
                coverOffset: coverOffset,
                widePages: widePages
            )
        }
        guard totalPages > 0, let first = visible.first else { return [] }
        if viewMode == .webtoon {
            return first - 1 >= 0 ? [first - 1] : []
        }
        let prevStart = ReaderNavigation.stepIndex(
            index: pageIndex,
            dir: -1,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: widePages
        )
        guard prevStart != pageIndex, prevStart < first else { return [] }
        let prevSpread = ReaderNavigation.visiblePageIndexes(
            index: prevStart,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: widePages
        )
        let visSet = Set(visible)
        return prevSpread.filter { !visSet.contains($0) }
    }

    public static func isRapidFlip(
        since previous: Date?,
        now: Date = Date(),
        threshold: TimeInterval = 0.35
    ) -> Bool {
        guard let previous else { return false }
        let delta = now.timeIntervalSince(previous)
        return delta >= 0 && delta < threshold
    }

    public static func shouldCancelInFlight(
        uncachedVisible: [Int],
        inFlightPages: Set<Int>,
        currentSignature: String,
        inFlightSignature: String
    ) -> Bool {
        guard !inFlightPages.isEmpty else { return false }
        if currentSignature != inFlightSignature {
            return true
        }
        if uncachedVisible.isEmpty {
            return false
        }
        return !Set(uncachedVisible).isSubset(of: inFlightPages)
    }
}
