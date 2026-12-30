import AppKit
import DaemonClient
import DesignSystem
import Enhance
import Foundation
import SwiftUI
import Testing

@Suite("EnhanceFormatters Tests")
struct EnhanceFormattersTests {
    @Test("Format ETA and job state labels")
    func etaAndStateLabels() {
        #expect(EnhanceFormatters.formatEta(nil) == "估算中")
        #expect(EnhanceFormatters.formatEta(45) == "45 秒")
        #expect(EnhanceFormatters.formatEta(135) == "2 分 15 秒")
        #expect(EnhanceFormatters.formatEta(3900) == "1 小时 05 分")

        #expect(EnhanceFormatters.jobStateLabel("running") == "增强中")
        #expect(EnhanceFormatters.jobStateLabel("done") == "已完成")
        #expect(EnhanceFormatters.isJobActive("running") == true)
        #expect(EnhanceFormatters.isJobActive("done") == false)
        #expect(EnhanceFormatters.isJobActive("failed") == false)
        #expect(EnhanceFormatters.isJobActive("cancelled") == false)
    }

    @Test("Queue position badges number pending jobs sequentially")
    func queuePositionBadges() throws {
        let json = """
        [
          {"jobId":"j1","state":"running","source":"/a.cbz","pagesDone":2,"pagesTotal":10,"stage":"enhance"},
          {"jobId":"j2","state":"pending","source":"/b.cbz","pagesDone":0,"pagesTotal":10},
          {"jobId":"j3","state":"queued","source":"/c.cbz","pagesDone":0,"pagesTotal":10}
        ]
        """
        let jobs = try JSONDecoder().decode([JobStatus].self, from: Data(json.utf8))
        #expect(EnhanceFormatters.queuePosition(for: "j1", in: jobs) == nil)
        #expect(EnhanceFormatters.queuePosition(for: "j2", in: jobs) == 1)
        #expect(EnhanceFormatters.queuePosition(for: "j3", in: jobs) == 2)
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[0], in: jobs) == "enhance")
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[1], in: jobs) == "排队 #1")
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[2], in: jobs) == "排队 #2")
    }

    @Test("Cache group labels and data URL image decoding")
    func cacheLabelsAndDataUrl() {
        #expect(EnhanceFormatters.cacheGroupLabel(.readerEnhance) == "阅读器 AI 增强缓存")
        #expect(EnhanceFormatters.cacheGroupLabel(.jobs) == "整本增强任务目录")

        let tinyPngDataUrl = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let img = EnhanceFormatters.decodeDataURLImage(tinyPngDataUrl)
        #expect(img != nil)
        #expect(EnhanceFormatters.decodeDataURLImage("invalid") == nil)

        let cg = EnhanceFormatters.decodeDataURLCGImage(tinyPngDataUrl)
        #expect(cg != nil)
        #expect(EnhanceFormatters.decodeDataURLCGImage("invalid") == nil)
    }

    @Test("EngineCatalog orders Golden 3 engines, normalizes legacy aliases, filters unavailable, and clamps scale/noise")
    func engineCatalogCapabilities() throws {
        let json = """
        [
          {"id":"waifu2x-coreml","label":"Waifu2x","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"realesrgan-coreml","label":"Real-ESRGAN","available":true,"detail":"","scales":[4],"models":[]},
          {"id":"mangajanai-coreml","label":"MangaJaNai","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"realcugan-coreml","label":"Real-CUGAN","available":true,"detail":"","scales":[2],"models":[
            {"id":"n0","label":"保守"},
            {"id":"n1","label":"轻度"},
            {"id":"n2","label":"标准"},
            {"id":"n3","label":"强力"}
          ]},
          {"id":"apisr-coreml","label":"APISR","available":true,"detail":"","scales":[2,4],"models":[]},
          {"id":"span-coreml","label":"SPAN","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"animevideo-coreml","label":"AnimeVideo","available":true,"detail":"","scales":[4],"models":[]}
        ]
        """
        let raw = try JSONDecoder().decode([EngineInfo].self, from: Data(json.utf8))

        let profiles = EngineCatalog.profiles(from: raw)
        #expect(profiles.map(\.id) == [
            "apisr-coreml",
            "mangajanai-coreml",
            "span-coreml",
        ])

        // Legacy migrations & aliases (Golden 3 lineup)
        #expect(EngineCatalog.normalizeEngineId(nil) == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("auto") == "apisr-coreml")
        #expect(EngineCatalog.profiles(from: []).first?.id == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("apisr-coreml") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("apisr") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("realesrgan-coreml") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("realesrgan") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("mangajanai-coreml") == "mangajanai-coreml")
        #expect(EngineCatalog.normalizeEngineId("mangajanai") == "mangajanai-coreml")
        #expect(EngineCatalog.normalizeEngineId("manga-janai") == "mangajanai-coreml")
        #expect(EngineCatalog.normalizeEngineId("span-coreml") == "span-coreml")
        #expect(EngineCatalog.normalizeEngineId("span") == "span-coreml")
        #expect(EngineCatalog.normalizeEngineId("hfa2kspan") == "span-coreml")
        #expect(EngineCatalog.normalizeEngineId("animevideo-coreml") == "span-coreml")
        #expect(EngineCatalog.normalizeEngineId("animevideo") == "span-coreml")
        #expect(EngineCatalog.normalizeEngineId("waifu2x-coreml") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("realcugan") == "apisr-coreml")
        #expect(EngineCatalog.normalizeEngineId("realcugan-coreml") == "apisr-coreml")

        let cuganMigrated = EngineCatalog.profile(id: "realcugan-coreml", in: raw)
        #expect(cuganMigrated.id == "apisr-coreml")
        #expect(cuganMigrated.scales == [2, 4])
        #expect(!cuganMigrated.supportsNoise)
        #expect(cuganMigrated.clampedNoise(2) == nil)

        let span = EngineCatalog.profile(id: "span-coreml", in: raw)
        #expect(span.displayName == "SPAN 2×")
        #expect(span.sceneTag == "水彩 / 原味")
        #expect(!span.subtitle.isEmpty)
        #expect(span.scales == [2])
        #expect(span.clampedScale(4) == 2)
        #expect(!span.supportsNoise)
        #expect(span.clampedNoise(1) == nil)

        let apisr = EngineCatalog.profile(id: "apisr-coreml", in: raw)
        #expect(apisr.displayName == "APISR")
        #expect(apisr.sceneTag == "全能精修")
        #expect(!apisr.subtitle.isEmpty)
        #expect(apisr.scales == [2, 4])
        #expect(apisr.scalesLabel == "2×/4×")
        #expect(apisr.clampedScale(2) == 2)
        #expect(apisr.clampedScale(4) == 4)
        #expect(apisr.clampedScale(3) == 2)
        #expect(!apisr.supportsNoise)

        let mangajanai = EngineCatalog.profile(id: "mangajanai-coreml", in: raw)
        #expect(mangajanai.displayName == "MangaJaNai")
        #expect(mangajanai.sceneTag == "黑白漫专精")
        #expect(!mangajanai.subtitle.isEmpty)
        #expect(mangajanai.scales == [2])
        #expect(mangajanai.clampedScale(4) == 2)
        #expect(!mangajanai.supportsNoise)

        for profile in profiles {
            #expect(!profile.sceneTag.isEmpty)
            #expect(!profile.subtitle.isEmpty)
        }

        let esrganMigrated = EngineCatalog.profile(id: "realesrgan-coreml", in: raw)
        #expect(esrganMigrated.id == "apisr-coreml")
        #expect(esrganMigrated.scales == [2, 4])
        #expect(!esrganMigrated.supportsNoise)
        #expect(esrganMigrated.clampedNoise(1) == nil)
    }

    @Test("EngineCatalog filters unavailable engines, falls back cleanly when empty or all unavailable")
    func engineCatalogAvailabilityFiltering() throws {
        // Empty list returns default Golden 3 profiles in goldenOrder
        let offline = EngineCatalog.profiles(from: [])
        #expect(offline.map(\.id) == EngineCatalog.goldenOrder)
        #expect(offline.count == 3)
        #expect(offline.allSatisfy { $0.available })

        // Partial availability returns only available Golden 3 engines present in rawEngines
        let partialJson = """
        [
          {"id":"realcugan-coreml","label":"Real-CUGAN","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"span-coreml","label":"SPAN","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"apisr-coreml","label":"APISR","available":true,"detail":"","scales":[2,4],"models":[]},
          {"id":"mangajanai-coreml","label":"MangaJaNai","available":false,"detail":"not installed","scales":[2],"models":[]},
          {"id":"animevideo-coreml","label":"AnimeVideo","available":true,"detail":"","scales":[4],"models":[]}
        ]
        """
        let partialRaw = try JSONDecoder().decode([EngineInfo].self, from: Data(partialJson.utf8))
        let partialProfiles = EngineCatalog.profiles(from: partialRaw)
        #expect(partialProfiles.map(\.id) == ["apisr-coreml", "span-coreml"])

        // All unavailable falls back to showing Golden 3 entries in goldenOrder with reasons intact
        let unavailJson = """
        [
          {"id":"apisr-coreml","label":"APISR","available":false,"detail":"missing apisr","scales":[2,4],"models":[]},
          {"id":"span-coreml","label":"SPAN","available":false,"detail":"missing span","scales":[2],"models":[]}
        ]
        """
        let unavailRaw = try JSONDecoder().decode([EngineInfo].self, from: Data(unavailJson.utf8))
        let unavailProfiles = EngineCatalog.profiles(from: unavailRaw)
        #expect(unavailProfiles.map(\.id) == ["apisr-coreml", "span-coreml"])
        #expect(unavailProfiles.allSatisfy { !$0.available })
        #expect(unavailProfiles[0].detail == "missing apisr")
        #expect(unavailProfiles[1].detail == "missing span")
    }

    @MainActor
    @Test("EnhanceViewModel.selectEngine clamps scale and noise across APISR, SPAN, MangaJaNai, and legacy aliases")
    func enhanceSelectEngineClampsScaleAndNoise() throws {
        let vm = EnhanceViewModel(client: DaemonClient(allowMock: true))
        let json = """
        [
          {"id":"span-coreml","label":"SPAN","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"apisr-coreml","label":"APISR","available":true,"detail":"","scales":[2,4],"models":[]},
          {"id":"mangajanai-coreml","label":"MangaJaNai","available":true,"detail":"","scales":[2],"models":[]}
        ]
        """
        vm.engines = try JSONDecoder().decode([EngineInfo].self, from: Data(json.utf8))

        vm.selectEngine("apisr")
        #expect(vm.selectedEngineId == "apisr-coreml")
        vm.scale = 4
        #expect(vm.selectedProfile.clampedScale(vm.scale) == 4)

        vm.selectEngine("span")
        #expect(vm.selectedEngineId == "span-coreml")
        #expect(vm.scale == 2)

        vm.selectEngine("manga-janai")
        #expect(vm.selectedEngineId == "mangajanai-coreml")
        #expect(vm.scale == 2)
        #expect(vm.selectedProfile.clampedNoise(vm.noiseLevel) == nil)

        vm.noiseLevel = 2
        vm.selectEngine("realcugan-coreml")
        #expect(vm.selectedEngineId == "apisr-coreml")
        #expect(vm.scale == 2)
        #expect(vm.selectedProfile.clampedNoise(vm.noiseLevel) == nil)
    }

    @MainActor
    @Test("EnhanceViewModel.clearPreviewMedia releases bitmaps while preserving studio config")
    func clearPreviewMediaPreservesConfig() {
        let vm = EnhanceViewModel(client: DaemonClient(allowMock: true))
        vm.sourcePath = "/tmp/comic.cbz"
        vm.selectedEngineId = "span-coreml"
        vm.beforeImage = NSImage(size: NSSize(width: 10, height: 10))
        vm.afterImage = NSImage(size: NSSize(width: 20, height: 20))
        vm.clearPreviewMedia()
        #expect(vm.beforeImage == nil)
        #expect(vm.afterImage == nil)
        #expect(vm.previewResult == nil)
        #expect(vm.sourcePath == "/tmp/comic.cbz")
        #expect(vm.selectedEngineId == "span-coreml")
    }

    @MainActor
    @Test("handleProgress terminal stages immediately update job state and clear active count")
    func handleProgressTerminalStages() throws {
        let vm = EnhanceViewModel(client: DaemonClient(allowMock: true))
        let jobsJson = """
        [
          {"jobId":"j1","state":"finalizing","source":"/a.cbz","pagesDone":10,"pagesTotal":10,"stage":"repack","etaSec":2},
          {"jobId":"j2","state":"running","source":"/b.cbz","pagesDone":3,"pagesTotal":10,"stage":"enhance","etaSec":15},
          {"jobId":"j3","state":"running","source":"/c.cbz","pagesDone":1,"pagesTotal":10,"stage":"enhance","etaSec":20}
        ]
        """
        vm.jobs = try JSONDecoder().decode([JobStatus].self, from: Data(jobsJson.utf8))
        #expect(vm.activeJobCount == 3)

        let evDone = try JSONDecoder().decode(
            JobProgressEvent.self,
            from: Data(#"{"jobId":"j1","stage":"done","pagesDone":10,"pagesTotal":10,"message":"打包完成"}"#.utf8)
        )
        let evFail = try JSONDecoder().decode(
            JobProgressEvent.self,
            from: Data(#"{"jobId":"j2","stage":"failed","pagesDone":3,"pagesTotal":10,"message":"失败"}"#.utf8)
        )
        let evCancel = try JSONDecoder().decode(
            JobProgressEvent.self,
            from: Data(#"{"jobId":"j3","stage":"cancelled","pagesDone":1,"pagesTotal":10}"#.utf8)
        )

        vm.handleProgress(evDone)
        vm.handleProgress(evFail)
        vm.handleProgress(evCancel)

        #expect(vm.jobs[0].state == "completed")
        #expect(vm.jobs[0].etaSec == nil)
        #expect(vm.jobs[1].state == "failed")
        #expect(vm.jobs[2].state == "cancelled")
        #expect(vm.activeJobCount == 0)
    }

    @MainActor
    @Test("prepareSource ignores stale slow validate/estimate response from previous source")
    func prepareSourceIgnoresStaleSlowResponse() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-enhance-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let script = tempDir.appendingPathComponent("mock-daemon.py")
        let py = """
        #!/usr/bin/env python3
        import json, sys, threading, time
        print(json.dumps({"event":"daemon.ready","payload":{"protocolVersion":1,"pid":999}}), flush=True)
        lock = threading.Lock()
        def send(obj):
            with lock:
                print(json.dumps(obj), flush=True)
        def handle(req):
            rid = req["id"]
            m = req["method"]
            p = req.get("params") or {}
            if m == "engine.list":
                send({"id":rid,"result":[{"id":"realcugan-coreml","label":"Real-CUGAN","available":True,"detail":"","scales":[2],"models":[]}]})
            elif m == "job.list":
                send({"id":rid,"result":[]})
            elif m == "job.probe_resume":
                send({"id":rid,"result":{"jobId":"resume-1","pagesDone":0,"pagesTotal":7,"nextPage":1,"source":p.get("path",""),"message":"resume"}})
            elif m == "engine.validate_source":
                path = p.get("path","")
                if "slow" in path:
                    time.sleep(0.18)
                    send({"id":rid,"result":{"kind":"cbz","pageCount":99,"hasComicInfo":False,"warnings":[],"pageNames":["001.png"]}})
                else:
                    send({"id":rid,"result":{"kind":"cbz","pageCount":7,"hasComicInfo":False,"warnings":[],"pageNames":["001.png"]}})
            elif m == "engine.estimate_disk_usage":
                path = p.get("path","")
                if "slow" in path:
                    time.sleep(0.18)
                    send({"id":rid,"result":{"estimateBytes":9999,"outputBytes":999,"freeBytes":999999,"ok":True,"pageCount":99}})
                else:
                    send({"id":rid,"result":{"estimateBytes":777,"outputBytes":77,"freeBytes":999999,"ok":True,"pageCount":7}})
            else:
                send({"id":rid,"result":{"ok":True}})
        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            req = json.loads(line)
            threading.Thread(target=handle, args=(req,), daemon=True).start()
        """
        try Data(py.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = DaemonClient(binaryURL: script, workRoot: tempDir)
        try await client.start()
        let vm = EnhanceViewModel(client: client)
        await vm.loadInitialStudioData()
        #expect(vm.engines.count == 1)

        let slowTask = Task {
            await vm.prepareSource("/tmp/slow.cbz")
        }
        try await Task.sleep(for: .milliseconds(25))
        await vm.prepareSource("/tmp/fast.cbz")
        await slowTask.value
        try await Task.sleep(for: .milliseconds(220))

        #expect(vm.errorMessage == nil)
        #expect(vm.sourcePath == "/tmp/fast.cbz")
        #expect(vm.validation?.pageCount == 7)
        #expect(vm.diskEstimate?.pageCount == 7)
        await client.stop()
    }

    @MainActor
    @Test("EnhanceViewModel.applyPreset links recommended JPEG quality until user manually adjusts it")
    func enhancePresetLinksJpegQualityRespectingManualOverride() {
        let vm = EnhanceViewModel(client: DaemonClient(allowMock: true))
        #expect(vm.preset == "balanced")
        #expect(vm.jpegQuality == 92)
        #expect(vm.hasManualJpegQuality == false)

        vm.applyPreset("fast")
        #expect(vm.preset == "fast")
        #expect(vm.jpegQuality == 86)
        #expect(vm.hasManualJpegQuality == false)

        vm.applyPreset("quality")
        #expect(vm.preset == "quality")
        #expect(vm.jpegQuality == 95)
        #expect(vm.hasManualJpegQuality == false)

        vm.applyPreset("balanced")
        #expect(vm.preset == "balanced")
        #expect(vm.jpegQuality == 92)
        #expect(vm.hasManualJpegQuality == false)

        vm.setManualJpegQuality(88)
        #expect(vm.hasManualJpegQuality == true)
        #expect(vm.jpegQuality == 88)

        vm.applyPreset("fast")
        #expect(vm.preset == "fast")
        #expect(vm.jpegQuality == 88)

        vm.applyPreset("quality")
        #expect(vm.preset == "quality")
        #expect(vm.jpegQuality == 88)
    }

    @Test("AppAppearance maps symbols, NSAppearance, and toggles cleanly from system/light/dark")
    func appAppearanceSymbolsAndToggle() {
        #expect(AppAppearance.system.symbolName == "circle.lefthalf.filled")
        #expect(AppAppearance.light.symbolName == "sun.max")
        #expect(AppAppearance.dark.symbolName == "moon")

        #expect(AppAppearance.system.nsAppearance == nil)
        #expect(AppAppearance.light.nsAppearance?.name == .aqua)
        #expect(AppAppearance.dark.nsAppearance?.name == .darkAqua)

        #expect(AppAppearance.system.toggled(effectiveScheme: .light) == .dark)
        #expect(AppAppearance.system.toggled(effectiveScheme: .dark) == .light)
        #expect(AppAppearance.light.toggled(effectiveScheme: .light) == .dark)
        #expect(AppAppearance.dark.toggled(effectiveScheme: .dark) == .light)
    }

    @Test("WindowTransitionMath keeps top-center anchor, clamps inside visibleFrame, and respects minSize")
    func windowTransitionAnchoredFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let current = CGRect(x: 220, y: 120, width: 1000, height: 700) // midX=720, maxY=820

        let shrunk = WindowTransitionMath.anchoredFrame(
            for: CGSize(width: 600, height: 760),
            from: current,
            visibleFrame: visible,
            minSize: CGSize(width: 480, height: 420)
        )
        #expect(abs(shrunk.midX - current.midX) <= 1)
        #expect(abs(shrunk.maxY - current.maxY) <= 1)

        let clampedEdge = WindowTransitionMath.anchoredFrame(
            for: CGSize(width: 1200, height: 860),
            from: CGRect(x: 1000, y: 40, width: 420, height: 500),
            visibleFrame: visible,
            minSize: CGSize(width: 900, height: 600)
        )
        #expect(clampedEdge.maxX <= visible.maxX)
        #expect(clampedEdge.maxY <= visible.maxY)
        #expect(clampedEdge.minX >= visible.minX)
        #expect(clampedEdge.minY >= visible.minY)

        let minEnforced = WindowTransitionMath.anchoredFrame(
            for: CGSize(width: 200, height: 200),
            from: current,
            visibleFrame: visible,
            minSize: CGSize(width: 480, height: 420)
        )
        #expect(minEnforced.width == 480)
        #expect(minEnforced.height == 420)

        #expect(!WindowTransitionMath.isSignificantlyDifferent(current, current.offsetBy(dx: 1, dy: -1)))
        #expect(WindowTransitionMath.isSignificantlyDifferent(current, current.offsetBy(dx: 5, dy: 0)))

        #expect(AppDesign.gridMinCardWidth == AppDesign.gridCardWidth)
        #expect(AppDesign.gridMaxCardWidth == AppDesign.gridCardWidth)
    }
}
