import DroneLinks
import Foundation
import MissionCore
import UIKit

/// Everything the phone mission needs, held at application scope: the runner outlives every screen, so a tab change
/// never drops a drone link. `live` builds it on first use, which the onboarding screens never trigger.
@MainActor
final class MissionHost {
    static let live = MissionHost()

    let frames: MissionFrames
    let logStore: MissionLogStore
    let model: MissionAppModel
    let directLink: DirectDroneLink
    private var terminationObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    /// - Parameter observeTermination: when true, the app's termination lands every Tello in flight and closes the runner.
    init(
        root: URL = MissionHost.defaultRoot(),
        settings: MissionSettings = UserDefaultsMissionSettings(),
        linker: DroneLinker = LiveDroneLinker(),
        bearings: PhoneBearings? = nil,
        observeTermination: Bool = true
    ) {
        let frames = MissionFrames()
        let store = MissionLogStore(root: root)
        let runner = MissionRunner(logStore: store, video: frames.sink)
        self.frames = frames
        logStore = store
        directLink = DirectDroneLink(frames: frames)
        model = MissionAppModel(
            runner: runner, frames: frames, settings: settings,
            profiles: FileDroneProfileStore(url: store.directory.appendingPathComponent(FileDroneProfileStore.fileName)),
            linker: linker, bearings: bearings ?? CoreLocationBearings(), exporter: ShareLogExporter(store: store))
        if observeTermination {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in await self.model.shutdown() }
            }
            // Backgrounding is the reliable signal: a suspended or killed app never gets willTerminate.
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                var taskId = UIBackgroundTaskIdentifier.invalid
                taskId = UIApplication.shared.beginBackgroundTask(withName: "mission-land") {
                    UIApplication.shared.endBackgroundTask(taskId)
                    taskId = .invalid
                }
                Task { @MainActor in
                    await self.model.appBackgrounded()
                    if taskId != .invalid { UIApplication.shared.endBackgroundTask(taskId) }
                }
            }
        }
    }

    /// App-private storage that is not backed up with the user's photos: Application Support.
    nonisolated static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("FlightRisk", isDirectory: true)
    }

    /// Deletes every mission log and the saved drone list with them (the "delete local data" path for missions).
    @discardableResult
    func eraseLogs() -> Bool {
        do {
            try logStore.eraseAll()
            return true
        } catch {
            Diag.e(DiagEvent.refusal, ["what": "erase_logs_failed"])
            return false
        }
    }
}
