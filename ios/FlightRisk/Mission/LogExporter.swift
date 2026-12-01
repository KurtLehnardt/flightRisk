import Foundation
import MissionCore
import UIKit

/// Shares the newest mission log. A fake stands in for it in tests.
@MainActor
protocol LogExporter: AnyObject {
    /// Opens the system share sheet for the newest log. Returns false when there is no log.
    @discardableResult
    func export() -> Bool
}

/// Copies the newest log into the temporary folder and opens the share sheet for the copy. The copy is replaced by
/// the next export and is cleared with the temporary folder.
@MainActor
final class ShareLogExporter: LogExporter {
    static let exportDirectory = "mission-logs-export"
    private let store: MissionLogStore
    private let temporary: URL

    init(store: MissionLogStore, temporary: URL = FileManager.default.temporaryDirectory) {
        self.store = store
        self.temporary = temporary
    }

    /// The copy of the newest log that the share sheet gets, or nil when there is no log.
    func prepareCopy() -> URL? {
        guard let newest = store.files().first else { return nil }
        let directory = temporary.appendingPathComponent(Self.exportDirectory, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(newest.info.name)
        do { try FileManager.default.copyItem(at: newest.url, to: copy) } catch { return nil }
        return copy
    }

    func export() -> Bool {
        guard let copy = prepareCopy() else { return false }
        let sheet = UIActivityViewController(activityItems: [copy], applicationActivities: nil)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return false }
        sheet.popoverPresentationController?.sourceView = top.view
        top.present(sheet, animated: true)
        return true
    }
}
