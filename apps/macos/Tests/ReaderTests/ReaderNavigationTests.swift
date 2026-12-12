import Foundation
import Reader
import Testing

@Suite("ReaderNavigation Tests")
struct ReaderNavigationTests {
    @Test("Align and visible pages in single and double spread")
    func alignAndVisible() {
        #expect(ReaderNavigation.alignIndex(5, spread: .single, total: 10) == 5)
        #expect(ReaderNavigation.alignIndex(5, spread: .double, total: 10, coverOffset: false) == 4)
        #expect(ReaderNavigation.visiblePageIndexes(index: 5, spread: .double, total: 10, coverOffset: false) == [4, 5])

        // Cover offset: page 0 stands alone, then (1,2), (3,4)...
        #expect(ReaderNavigation.visiblePageIndexes(index: 0, spread: .double, total: 10, coverOffset: true) == [0])
        #expect(ReaderNavigation.alignIndex(2, spread: .double, total: 10, coverOffset: true) == 1)
        #expect(ReaderNavigation.visiblePageIndexes(index: 2, spread: .double, total: 10, coverOffset: true) == [1, 2])
    }

    @Test("Step index across spreads and cover offset")
    func stepIndex() {
        #expect(ReaderNavigation.stepIndex(index: 0, dir: 1, spread: .double, total: 6, coverOffset: true) == 1)
        #expect(ReaderNavigation.stepIndex(index: 1, dir: 1, spread: .double, total: 6, coverOffset: true) == 3)
        #expect(ReaderNavigation.stepIndex(index: 3, dir: -1, spread: .double, total: 6, coverOffset: true) == 1)
        #expect(ReaderNavigation.stepIndex(index: 1, dir: -1, spread: .double, total: 6, coverOffset: true) == 0)

        #expect(ReaderNavigation.progressIndex(ratio: 1.0, total: 10) == 9)
        #expect(ReaderNavigation.progressIndex(ratio: 0.0, total: 10) == 0)
    }

    @Test("Import legacy Tauri reading prefs JSON")
    func importLegacyPrefs() throws {
        let direct = Data(#"{"/tmp/book1.cbz":{"pageIndex":14,"spread":"double","direction":"rtl","fit":"smart","coverOffset":true}}"#.utf8)
        let count1 = try ReaderPrefsStore.importLegacyPrefsJSON(direct)
        #expect(count1 == 1)
        let loaded1 = ReaderPrefsStore.loadBookPref(source: "/tmp/book1.cbz")
        #expect(loaded1.pageIndex == 14)
        #expect(loaded1.spread == .double)
        #expect(loaded1.direction == .rtl)
        #expect(loaded1.fit == .smart)
        #expect(loaded1.coverOffset == true)

        let wrapped = Data(#"{"comic.reader.prefs":{"/tmp/book2.cbz":{"pageIndex":3,"spread":"single","direction":"ltr","fit":"screen","view":"webtoon","coverOffset":false}}}"#.utf8)
        let count2 = try ReaderPrefsStore.importLegacyPrefsJSON(wrapped)
        #expect(count2 == 1)
        let loaded2 = ReaderPrefsStore.loadBookPref(source: "/tmp/book2.cbz")
        #expect(loaded2.pageIndex == 3)
        #expect(loaded2.view == .webtoon)
    }
}
