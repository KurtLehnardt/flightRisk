import SwiftUI

/// The mission flow: screens 1 to 5 with Land all pinned below them. Nothing here talks to the runner; `controller`
/// is the seam. `canvas` draws the plan canvas (zones and lanes) and `video` draws one drone's video; the app
/// injects both, so the screens work with fakes. The identifiers are the registry in `e2e/ids/mission-ios.yaml`.
public struct MissionFlow<Controller: MissionController, Canvas: View, Video: View>: View {
    @ObservedObject var controller: Controller
    let canvas: () -> Canvas
    let video: (String) -> Video

    public init(
        controller: Controller,
        @ViewBuilder canvas: @escaping () -> Canvas,
        @ViewBuilder video: @escaping (String) -> Video
    ) {
        self.controller = controller
        self.canvas = canvas
        self.video = video
    }

    public var body: some View {
        let ui = controller.ui
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    switch ui.step {
                    case .drones: DronesScreen(ui: ui, controller: controller)
                    case .plan: PlanScreen(ui: ui, controller: controller, canvas: canvas)
                    case .check: CheckScreen(ui: ui, controller: controller)
                    case .fly: FlyScreen(ui: ui, controller: controller, canvas: canvas, video: video)
                    case .done: DoneScreen(ui: ui, controller: controller)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            LandAllBar(state: ui.landAll, onLandAll: controller.landAll)
        }
    }
}

extension MissionFlow where Canvas == EmptyView, Video == EmptyView {
    /// The flow without a canvas or video, for tests and previews.
    public init(controller: Controller) {
        self.init(controller: controller, canvas: { EmptyView() }, video: { _ in EmptyView() })
    }
}

private struct ScreenHeader: View {
    let title: String
    let hint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let hint { Text(hint).font(.body) }
        }
        .padding(.bottom, 8)
    }
}

/// Land all, pinned below the screens. Danger colour; enabled by the runner's rule only.
public struct LandAllBar: View {
    let state: LandAllUi
    let onLandAll: () -> Void

    public init(state: LandAllUi, onLandAll: @escaping () -> Void) {
        self.state = state
        self.onLandAll = onLandAll
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onLandAll) {
                Text(MissionText.landAll).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!state.enabled)
            .accessibilityIdentifier("mission.landAll")
            if !state.resultLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.resultLines, id: \.self) { Text($0).font(.footnote) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mission.landAllResult")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct NavRow: View {
    let next: String?
    let nextId: String
    let nextEnabled: Bool
    let onNext: () -> Void
    let onBack: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            if let onBack {
                Button(MissionText.back, action: onBack)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("mission.back")
            }
            if let next {
                Button(action: onNext) { Text(next).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!nextEnabled)
                    .accessibilityIdentifier(nextId)
            }
        }
        .padding(.top, 16)
    }
}

// MARK: Screen 1

private struct DronesScreen<C: MissionController>: View {
    let ui: MissionUiState
    let controller: C
    @State private var addOpen = false
    @State private var host = ""

    var body: some View {
        ScreenHeader(title: MissionText.titleDrones, hint: MissionText.hintDrones)
        HStack(spacing: 8) {
            modeButton(phone: true, label: MissionText.modePhone, id: "mission.mode.phone")
            modeButton(phone: false, label: MissionText.modeGround, id: "mission.mode.ground")
        }
        if ui.drones.isEmpty { Text(MissionText.noDrones) }
        ForEach(ui.drones, id: \.id) { d in
            HStack {
                VStack(alignment: .leading) {
                    Text(d.name).fontWeight(.medium)
                    Text("\(MissionText.battery(d.batteryPct))  \(d.videoLive ? MissionText.videoOn : MissionText.videoOff)")
                        .font(.footnote)
                }
                Spacer()
                if d.linked {
                    Text(MissionText.connected)
                } else {
                    Button(MissionText.connect) { controller.connect(id: d.id) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("mission.drone.\(d.number).connect")
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
        addDrone
        ForEach(MissionText.networkHints, id: \.self) { Text($0).font(.footnote) }
        NavRow(next: MissionText.next, nextId: "mission.next", nextEnabled: ui.canNext, onNext: controller.next, onBack: nil)
    }

    @ViewBuilder private func modeButton(phone: Bool, label: String, id: String) -> some View {
        if ui.phoneMode == phone {
            Button(label) { controller.setPhoneMode(phone) }.buttonStyle(.borderedProminent).accessibilityIdentifier(id)
        } else {
            Button(label) { controller.setPhoneMode(phone) }.buttonStyle(.bordered).accessibilityIdentifier(id)
        }
    }

    @ViewBuilder private var addDrone: some View {
        Button(MissionText.add) { addOpen.toggle() }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("mission.drones.add")
        if addOpen {
            Button(MissionText.addTello) {
                controller.addTello()
                addOpen = false
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("mission.drones.addTello")
            TextField(MissionText.hostLabel, text: $host)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier("mission.drones.host")
            Button(MissionText.addMavlink) {
                controller.addMavlink(host: host.trimmingCharacters(in: .whitespaces))
                host = ""
                addOpen = false
            }
            .buttonStyle(.bordered)
            .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("mission.drones.addMavlink")
        }
    }
}

// MARK: Screen 2

private struct Stepper2: View {
    let label: String
    let value: Int
    let id: String
    let onChange: (Int) -> Void

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Button("-") { onChange(max(5, value - 5)) }.buttonStyle(.bordered)
            Text("\(value)").padding(.horizontal, 12).accessibilityIdentifier(id)
            Button("+") { onChange(value + 5) }.buttonStyle(.bordered)
        }
    }
}

private struct PlanScreen<C: MissionController, Canvas: View>: View {
    let ui: MissionUiState
    let controller: C
    let canvas: () -> Canvas

    var body: some View {
        ScreenHeader(title: MissionText.titlePlan, hint: MissionText.hintPlan)
        Stepper2(label: MissionText.width, value: ui.plan.widthM, id: "mission.plan.width", onChange: controller.setWidth)
        Stepper2(label: MissionText.depth, value: ui.plan.depthM, id: "mission.plan.depth", onChange: controller.setDepth)
        Stepper2(label: MissionText.height, value: ui.plan.heightM, id: "mission.plan.height", onChange: controller.setHeight)
        Button(ui.plan.directionSet ? MissionText.directionSet : MissionText.setDirection, action: controller.setDirection)
            .buttonStyle(.bordered)
            .accessibilityIdentifier("mission.plan.direction")
        canvas().frame(maxWidth: .infinity).frame(height: 240).padding(.vertical, 8)
        Text(MissionText.coverage(ui.plan.coveragePct))
        NavRow(next: MissionText.checkButton, nextId: "mission.plan.check", nextEnabled: ui.canCheck,
               onNext: controller.check, onBack: controller.back)
    }
}

// MARK: Screen 3

private struct CheckScreen<C: MissionController>: View {
    let ui: MissionUiState
    let controller: C
    @State private var floorFor: CheckRowUi?
    @State private var capWarning = false

    var body: some View {
        content
            .overlay { dialogs }
    }

    @ViewBuilder private var content: some View {
        ScreenHeader(title: MissionText.titleCheck, hint: MissionText.hintCheck)
        ForEach(ui.checks, id: \.id) { row in
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).fontWeight(.medium)
                if row.passed {
                    Text(MissionText.allGood)
                } else {
                    ForEach(row.reasons, id: \.self) { Text($0).foregroundStyle(.red) }
                }
                Button("\(MissionText.floorLabel) \(MissionText.floorValue(row.floorPct))") { floorFor = row }
                    .accessibilityIdentifier("mission.check.floor.\(row.number)")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mission.check.row.\(row.number)")
        }
        if ui.cap.available {
            Toggle(
                "\(MissionText.capLabel): \(ui.cap.on ? MissionText.capOn : MissionText.capOff)",
                isOn: Binding(
                    get: { ui.cap.on },
                    set: { on in
                        controller.setCapOn(on)
                        if !on && !ui.cap.warningHidden { capWarning = true }
                    })
            )
            .accessibilityIdentifier("mission.check.cap")
            .padding(.top, 8)
        }
        NavRow(next: MissionText.flyButton, nextId: "mission.fly", nextEnabled: ui.canFly,
               onNext: controller.fly, onBack: controller.back)
    }

    @ViewBuilder private var dialogs: some View {
        if let row = floorFor {
            FloorDialog(row: row, onCancel: { floorFor = nil }, onLower: { pct in
                controller.lowerFloor(id: row.id, pct: pct)
                floorFor = nil
            })
        } else if capWarning {
            CapWarningDialog(
                onDismiss: { capWarning = false },
                onNever: {
                    controller.neverShowCapWarning()
                    capWarning = false
                })
        }
    }
}

private struct DialogFrame<Content: View>: View {
    let content: Content

    init(@ViewBuilder _ content: () -> Content) { self.content = content() }

    var body: some View {
        ZStack {
            Color.black.opacity(0.4).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) { content }
                .padding(20)
                .frame(maxWidth: 320)
                .background(.background, in: RoundedRectangle(cornerRadius: 14))
                .padding(24)
        }
        .accessibilityAddTraits(.isModal)
    }
}

/// Lower the return battery: explicit confirmation, never below `CheckRowUi.minFloorPct`.
public struct FloorDialog: View {
    let row: CheckRowUi
    let onCancel: () -> Void
    let onLower: (Int) -> Void
    @State private var text: String

    public init(row: CheckRowUi, onCancel: @escaping () -> Void, onLower: @escaping (Int) -> Void) {
        self.row = row
        self.onCancel = onCancel
        self.onLower = onLower
        _text = State(initialValue: String(max(row.floorPct - 5, row.minFloorPct)))
    }

    private var pct: Int? { Int(text) }
    private var valid: Bool { pct.map { $0 >= row.minFloorPct && $0 < row.floorPct } ?? false }

    public var body: some View {
        DialogFrame {
            Text(MissionText.floorDialogTitle(pct ?? row.floorPct)).font(.headline)
            Text(MissionText.floorDialogBodySuffix)
            TextField("", text: Binding(
                get: { text },
                set: { text = String($0.filter(\.isNumber).prefix(3)) }))
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .accessibilityIdentifier("mission.floor.value")
            Text(MissionText.floorLowest(row.minFloorPct)).font(.footnote)
            HStack {
                Button(MissionText.cancel, action: onCancel).accessibilityIdentifier("mission.floor.cancel")
                Spacer()
                Button(MissionText.lower) { if let pct { onLower(pct) } }
                    .disabled(!valid)
                    .accessibilityIdentifier("mission.floor.confirm")
            }
        }
    }
}

/// Warning only: removing the cap already took effect. Dismiss, or never show this again.
public struct CapWarningDialog: View {
    let onDismiss: () -> Void
    let onNever: () -> Void

    public init(onDismiss: @escaping () -> Void, onNever: @escaping () -> Void) {
        self.onDismiss = onDismiss
        self.onNever = onNever
    }

    public var body: some View {
        DialogFrame {
            Text(MissionText.capWarningTitle).font(.headline)
            Text(MissionText.capWarningBody)
            HStack {
                Button(MissionText.neverShow, action: onNever).accessibilityIdentifier("mission.cap.never")
                Spacer()
                Button(MissionText.dismiss, action: onDismiss).accessibilityIdentifier("mission.cap.dismiss")
            }
        }
    }
}

// MARK: Screen 4

private struct FlyScreen<C: MissionController, Canvas: View, Video: View>: View {
    let ui: MissionUiState
    let controller: C
    let canvas: () -> Canvas
    let video: (String) -> Video

    var body: some View {
        ScreenHeader(title: MissionText.titleFly, hint: MissionText.hintFly)
        if let alert = ui.alert {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(MissionText.alertTitle): \(MissionText.droneName(alert.number))").fontWeight(.medium)
                HStack {
                    Button(MissionText.notThem) { controller.notThem(id: alert.droneId) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("mission.alert.notThem")
                    Button(MissionText.found) { controller.found(id: alert.droneId) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("mission.alert.found")
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
        ForEach(ui.tiles, id: \.id) { t in
            VStack(alignment: .leading) {
                video(t.id).frame(maxWidth: .infinity).frame(height: 160)
                Text("\(t.name)  \(MissionText.battery(t.batteryPct))  \(t.stateText)").font(.footnote)
            }
            .padding(8)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mission.tile.\(t.number)")
        }
        canvas().frame(maxWidth: .infinity).frame(height: 200).padding(.vertical, 8)
        Spacer().frame(height: 24)
        Button(action: controller.endAll) { Text(MissionText.end).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("mission.end")
        // Land all sits in the bar below, never next to End.
        Spacer().frame(height: 48)
    }
}

// MARK: Screen 5

private struct DoneScreen<C: MissionController>: View {
    let ui: MissionUiState
    let controller: C

    var body: some View {
        ScreenHeader(title: MissionText.titleDone, hint: nil)
        Text(MissionText.doneDuration(ui.done.durationS))
        Text(MissionText.doneCoverage(ui.done.coveragePct))
        if ui.done.finds.isEmpty { Text(MissionText.noFinds) }
        ForEach(Array(ui.done.finds.enumerated()), id: \.offset) { _, f in
            Text("\(f.label)  \(f.mapUrl)").font(.footnote)
        }
        HStack {
            Button(MissionText.exportLog, action: controller.exportLog)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("mission.done.export")
            Button(MissionText.newMission, action: controller.newMission)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("mission.done.new")
        }
        .padding(.top, 16)
    }
}
