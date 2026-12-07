import SwiftUI
import ReplicaTape

/// Preferences › Tape › Maintenance (moved from TAPE's drive pane in 0.3): the drives macOS sees
/// (never opened), their firmware, macFUSE, LTFS and ITDT.
struct TapeMaintenanceView: View {
    @EnvironmentObject var tape: TapeModel
    @State private var flashing: TapeHardware?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Drives", note: "read from macOS, not opened")
            if tape.hardware.isEmpty {
                Text("No tape drive in macOS's SAS inventory.").font(Theme.ui(11)).foregroundStyle(Theme.t3).padding(.horizontal, 12)
            }
            ForEach(tape.hardware, id: \.self) { hw in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(hw.vendor) \(hw.model)").font(Theme.ui(12, .semibold))
                        Spacer()
                        firmwarePill(hw)
                    }
                    Text("Firmware \(hw.firmware) · \(hw.adapter ?? "")").font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(2)
                    if let note = firmwareNote(hw) { Text(note).font(Theme.ui(10.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true) }
                    HStack {
                        if let e = tape.firmware.entry(for: hw), let u = URL(string: e.downloadPage) {
                            Button("Firmware page") { NSWorkspace.shared.open(u) }
                        }
                        Button("Update firmware…") { flashing = hw }.disabled(hw.vendor.uppercased().hasPrefix("HP"))
                    }
                    .buttonStyle(ConsoleButtonStyle(small: true))
                }
                .padding(10).raised().padding(.horizontal, 10).padding(.bottom, 6)
            }

            SectionLabel(title: "Software")
            if let c = tape.components {
                component("macFUSE", c.macFUSE.installed,
                          c.macFUSE.loaded ? "loaded" : c.macFUSE.staged ? "waiting for approval in System Settings › Privacy & Security, then a restart" : c.macFUSE.installed != nil ? "installed but not loaded — restart, or approve it in System Settings" : "LTFS mounts through it",
                          latest: tape.latest?.macFUSE, action: nil)
                if let l = tape.latest?.macFUSE, l != c.macFUSE.installed {
                    HStack {
                        Button(tape.installing ?? "Download and check macFUSE \(l)") { tape.installMacFUSE() }
                            .buttonStyle(ConsoleButtonStyle(small: true)).disabled(tape.installing != nil)
                        Text("Official release from GitHub. Opened only if its SHA-256 matches and it is signed by macFUSE's developer (team \(MacFUSEInstaller.teamID)); kept quarantined so macOS checks it too.")
                            .font(Theme.ui(10)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 32).padding(.bottom, 4)
                }
                ForEach(c.ltfs, id: \.path) { l in
                    component("LTFS (\(l.origin))", l.version, l.path, latest: nil, action: nil)
                }
                if c.ltfs.isEmpty {
                    component("LTFS", nil, "Install the LTFS that comes with Canister or with your drive's vendor (IBM, HPE, Quantum).", latest: nil,
                              action: ("Quantum LTFS", URL(string: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/")!))
                }
                if let o = tape.latest?.ltfsOpenSource {
                    Text("Latest open-source LTFS release: \(o). Canister ships 2.4.8.2; prefer a build signed by Hedge or your drive's vendor.")
                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.vertical, 2).fixedSize(horizontal: false, vertical: true)
                }
                component("ITDT", c.itdt?.version, c.itdt?.path ?? "IBM Tape Diagnostic Tool — only needed to update drive firmware.", latest: "9.6.3",
                          action: ("Get ITDT", URL(string: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/")!))
            } else {
                ProgressView().padding(12)
            }
            Text("Firmware catalogue \(tape.firmware.updated). Put a newer firmware.json in Application Support/AlphaReplica to update it without a new build.")
                .font(Theme.ui(10)).foregroundStyle(Theme.t3).padding(12).fixedSize(horizontal: false, vertical: true)
            Button("Check again") { tape.refreshMaintenance() }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12)
            Spacer(minLength: 16)
        }
        .onAppear { tape.refreshMaintenance() }
        .sheet(item: $flashing) { hw in FirmwareUpdateSheet(drive: hw).environmentObject(tape) }
    }

    func firmwarePill(_ hw: TapeHardware) -> some View {
        switch tape.firmware.status(of: hw) {
        case .upToDate: return Pill(text: "Latest", style: .ok)
        case .updateAvailable(_, let l): return Pill(text: "\(l) available", style: .warn)
        case .newerThanCatalogue: return Pill(text: "Newer", style: .ok)
        case .vendorLocked: return Pill(text: "Vendor", style: .neutral)
        case .unknown: return Pill(text: "Unknown", style: .neutral)
        }
    }

    func firmwareNote(_ hw: TapeHardware) -> String? {
        switch tape.firmware.status(of: hw) {
        case .updateAvailable(let c, let l): return "\(c) → \(l). Updates are advisory; read the release notes first."
        case .vendorLocked(let n), .unknown(let n): return n
        default: return nil
        }
    }

    func component(_ name: String, _ version: String?, _ detail: String, latest: String?, action: (String, URL)?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: version == nil ? "circle.dashed" : (latest != nil && latest != version ? "arrow.up.circle.fill" : "checkmark.circle.fill"))
                .foregroundStyle(version == nil ? Theme.t3 : (latest != nil && latest != version ? Theme.warn : Theme.ok))
            VStack(alignment: .leading, spacing: 1) {
                Text("\(name) \(version ?? "not installed")" + (latest.map { $0 != version ? " · latest \($0)" : "" } ?? ""))
                    .font(Theme.ui(11.5, .medium))
                Text(detail).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                if let (title, url) = action, version == nil || (latest != nil && latest != version) {
                    Button(title) { NSWorkspace.shared.open(url) }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.top, 3)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}
