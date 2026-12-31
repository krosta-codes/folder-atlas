import InterfaceStudio
import SwiftUI

struct ScanView: View {
    @AppStorage("showScanLocation") private var showLocation = true
    @AppStorage("reduceAtlasMotion") private var reducePreference = false
    let pane: Pane
    let title: String
    let progress: ScanProgress
    let stop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let still = reducePreference || reduced || phase != .active || ProcessInfo.processInfo.isLowPowerModeEnabled
        VStack(spacing: 12) {
            ZStack {
                AtlasArt(pane: pane).scaleEffect(0.69)
                if still {
                    Circle().stroke(pane.light.opacity(0.36), lineWidth: 2)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: still)) { tick in
                        let angle = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) * 150
                        ZStack {
                            Circle().stroke(.white.opacity(0.12), lineWidth: 2)
                            Circle().stroke(AngularGradient(colors: [.clear, pane.light.opacity(0.12), pane.light],
                                center: .center), lineWidth: 3)
                            Circle().fill(.white).frame(width: 8, height: 8).offset(x: 87)
                                .shadow(color: pane.light, radius: 5)
                        }.rotationEffect(.degrees(angle))
                    }
                }
            }.frame(width: 174, height: 174).padding(.bottom, 8).accessibilityHidden(true)
            Text(title).font(.system(size: 26, weight: .bold, design: .rounded)).lineLimit(1).studioElement("scan.progress", "Scan heading")
            Text(showLocation ? progress.location : "Working locally").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 390)
            HStack(spacing: 20) {
                Label("\(progress.files.formatted()) files", systemImage: "doc.on.doc")
                Label(progress.bytes.formatted(.byteCount(style: .file)), systemImage: "internaldrive")
            }.font(.body.monospacedDigit().weight(.medium)).foregroundStyle(pane.light)
                .contentTransition(still ? .identity : .numericText())
            Button("Stop", action: stop).controlSize(.large).keyboardShortcut(.cancelAction).padding(.top, 6).studioElement("scan.stop", "Stop button")
        }.padding(.horizontal, 22)
    }
}
