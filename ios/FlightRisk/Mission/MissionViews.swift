import DroneLinks
import GroundProtocol
import MissionUI
import SwiftUI

/// The mission flow with the app's plan canvas and per-drone video injected.
struct MissionTab: View {
    @ObservedObject var model: MissionAppModel

    var body: some View {
        MissionFlow(
            controller: model,
            canvas: { MissionPlanCanvas(plan: model.fleetPlan) },
            video: { id in MissionVideoTile(frames: model.frames, droneId: id) })
    }
}

/// The plan canvas of the mission: the runner's `fleet_plan` drawn by the Ground tab's `PlanGridView`. It shows zones
/// and lanes only: there are no live drone positions on it.
struct MissionPlanCanvas: View {
    let plan: DroneLinks.FleetPlanPayload?

    /// The Ground tab's payload type for the runner's, through the contract's JSON.
    static func groundPlan(_ plan: DroneLinks.FleetPlanPayload?) -> GroundProtocol.FleetPlanPayload? {
        guard let data = try? plan?.json() else { return nil }
        return try? JSONDecoder().decode(GroundProtocol.FleetPlanPayload.self, from: data)
    }

    var body: some View {
        PlanGridView(state: PlanGridViewState(plan: Self.groundPlan(plan), isStale: false))
    }
}

/// One drone's video tile: its newest decoded picture, or a short note while there is none.
struct MissionVideoTile: View {
    let frames: MissionFrames
    let droneId: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            if let image = frames.image(droneId) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Text(MissionText.videoOff).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Zero-size view that ties the mission to the rest of the app while the phone flies: it keeps the screen on from the
/// check to the end of the flight, runs the search on the drones' video while the mission flies, hands matches to the
/// mission core and passes the user's answer back to the search.
struct MissionBridgeView: View {
    @ObservedObject var model: MissionAppModel
    let viewModel: SearchViewModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                model.onSearchSignal = { [viewModel] signal in
                    switch signal {
                    case .notThem:
                        if let alert = viewModel.activeAlert {
                            viewModel.dismissAndSuppressTrack(trackKey: alert.trackId)
                        } else {
                            viewModel.dismissAlert()
                        }
                    case .found:
                        viewModel.dismissAlert()
                    }
                }
                model.setTargetSet(viewModel.hasTarget)
                apply()
            }
            .onDisappear {
                model.onSearchSignal = nil
                MissionIdleTimer.set(false)
            }
            .onChange(of: model.ui.step) { _, _ in apply() }
            .onChange(of: viewModel.hasTarget) { _, set in model.setTargetSet(set) }
            .onChange(of: viewModel.activeAlert?.id) { _, id in
                guard id != nil, let entry = viewModel.activeAlert, let droneId = model.frames.lastSourceId else { return }
                // The mission core holds the drone that made the picture (rule R9).
                model.matchAlert(
                    droneId: droneId, score: entry.score,
                    latE7: entry.latitude.map { Int(($0 * 1e7).rounded()) },
                    lonE7: entry.longitude.map { Int(($0 * 1e7).rounded()) })
            }
    }

    private func apply() {
        let step = model.ui.step
        MissionIdleTimer.set(step == .check || step == .fly)
        let flying = step == .fly
        if flying && !viewModel.isSearching { viewModel.startSearch() }
        if !flying && viewModel.isSearching { viewModel.stopSearch(reason: "mission_ended") }
    }
}

/// The screen stays on from the check to the end of the flight.
enum MissionIdleTimer {
    @MainActor static func set(_ disabled: Bool) {
        if UIApplication.shared.isIdleTimerDisabled != disabled { UIApplication.shared.isIdleTimerDisabled = disabled }
    }
}

/// The Settings section: the mode picker and the way to erase mission logs.
struct MissionSettingsSection: View {
    @ObservedObject private var model: MissionAppModel
    private let host: MissionHost
    @State private var confirmingErase = false
    @State private var erased = false

    init(host: MissionHost = .live) {
        self.host = host
        model = host.model
    }

    var body: some View {
        Section {
            Picker("Mode", selection: Binding(get: { model.ui.phoneMode }, set: { model.setPhoneMode($0) })) {
                Text(MissionText.modePhone).tag(true)
                Text(MissionText.modeGround).tag(false)
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("settings.mission.mode")
            Button("Delete mission logs", role: .destructive) { confirmingErase = true }
                .accessibilityIdentifier("settings.mission.erase")
            if erased { Text("Mission logs deleted.").font(.footnote) }
        } header: {
            Text("Missions")
        } footer: {
            Text("Mission logs stay on this phone until you share them or delete them here.")
        }
        .alert("Delete mission logs?", isPresented: $confirmingErase) {
            Button("Delete", role: .destructive) { erased = host.eraseLogs() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every mission log and the saved drone list from this phone.")
        }
    }
}
