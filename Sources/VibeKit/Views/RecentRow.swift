import SwiftUI
import VibeKitCore

/// A dev server that stopped. Click to start it again with the same command in the same folder.
struct RecentRow: View {
    let recent: RecentServer
    let store: ServerStore
    let isSelected: Bool
    let onHover: () -> Void
    let onShowLogs: (URL) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var availableLog: URL? {
        recent.log.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    private var starting: Bool { store.pending[recent.id] == .starting }

    private var crashCode: Int32? {
        if case .crashed(let code) = recent.reason { return code }
        return nil
    }

    /// What VoiceOver reads first: whether it stopped or crashed, the name and the port.
    static func accessibilityLabel(for recent: RecentServer) -> String {
        let crashed = if case .crashed = recent.reason { true } else { false }
        return "\(crashed ? "Crashed" : "Stopped"): \(recent.title), port \(recent.port)"
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                StatusLight(state: crashCode == nil ? .stopped : .crashed, diameter: 7).sized()
                Text(verbatim: "\(recent.port)")
                    .font(Theme.portFont)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .frame(width: Theme.portColumn, alignment: .leading)
            .padding(.trailing, Theme.rowGap)

            VStack(alignment: .leading, spacing: 2) {
                Text(recent.title)
                    .font(Theme.titleFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(recent.title)
                HStack(spacing: 4) {
                    Text(recent.frameworkName)
                        .foregroundStyle(Theme.tint(recent.frameworkColor))
                        .fontWeight(.medium)
                    Text("·").foregroundStyle(Theme.readout)
                    if isSelected, let crashCode {
                        if let log = availableLog {
                            Button { onShowLogs(log) } label: {
                                Text("Exit \(crashCode)")
                                    .monospacedDigit()
                                    .foregroundStyle(Theme.dangerChip)
                            }
                            .buttonStyle(.plain)
                            .help("Click to open crash log")
                        } else {
                            Text("Exit \(crashCode)")
                                .monospacedDigit()
                                .foregroundStyle(Theme.dangerChip)
                        }
                    } else {
                        Text(recent.launch.displayCommandShort)
                            .font(Theme.monoSmall)
                            .foregroundStyle(Theme.readout)
                            .truncationMode(.middle)
                            .help(recent.launch.displayCommand)
                    }
                }
                .font(Theme.metaFont)
                .lineLimit(1)
            }
            Spacer(minLength: 6)

            if starting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                    Text("Starting").font(Theme.metaFont).foregroundStyle(.secondary)
                }
            } else if isSelected {
                HStack(spacing: 2) {
                    PillButton(title: "Start", symbol: "play.fill") { store.start(recent) }
                    if let log = availableLog {
                        IconButton(symbol: "text.alignleft", help: "Show Logs") { onShowLogs(log) }
                    }
                    IconButton(symbol: "xmark", help: "Remove from list") { store.forget(recent) }
                }
            } else if let crashCode {
                let highContrast = contrast == .increased
                let pill = Text("Crashed · exit \(crashCode)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.dangerChip)
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.dangerChip.opacity(Theme.Chip.fill(Theme.Chip.crashFill, highContrast: highContrast))))
                    .overlay {
                        if highContrast {
                            Capsule().strokeBorder(Theme.dangerChip.opacity(0.55), lineWidth: 0.75).allowsHitTesting(false)
                        }
                    }
                    .fixedSize()
                if let log = availableLog {
                    Button { onShowLogs(log) } label: { pill }
                        .buttonStyle(.plain)
                        .help("Ended with exit code \(crashCode) \(Format.ago(recent.stoppedAt)). Click to open log.")
                } else {
                    pill
                        .help("Ended with exit code \(crashCode) \(Format.ago(recent.stoppedAt)).")
                }
            } else {
                Text(Self.whenLabel(recent))
                    .font(.system(size: 10.5)).monospacedDigit()
                    .foregroundStyle(Theme.readout)
                    .help(recent.reason == .exited ? "It stopped outside Vibe Kit, for example with Ctrl-C." : "Stopped from Vibe Kit")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .contentShape(Rectangle())
        .onTapGesture { store.start(recent) }
        .background(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
            .fill(Color.primary.opacity(isSelected ? Theme.selectedRowShade : 0))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: isSelected))
        .overlay {
            if contrast == .increased && isSelected {
                RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 6)
        .onHover { if $0 { onHover() } }
        .contextMenu {
            Button("Start") { store.start(recent) }
            Button("Copy Command") { store.copy(recent.launch.displayCommand, label: "command") }
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: recent.launch.directory)
            }
            if let log = availableLog {
                Button("Show Logs") { onShowLogs(log) }
            }
            Divider()
            Button("Remove from List") { store.forget(recent) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityLabel(for: recent))
        .accessibilityValue(starting ? "Starting" : Self.accessibilityValue(recent))
        .accessibilityHint("Starts it again with the same command")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            if let log = availableLog {
                Button("Show Logs") { onShowLogs(log) }
            }
        }
        .accessibilityAction(named: "Start") { store.start(recent) }
        .accessibilityAction(named: "Remove from List") { store.forget(recent) }
    }

    /// The framework and when it stopped, or its exit code, which the row shows but VoiceOver did not read.
    static func accessibilityValue(_ recent: RecentServer, now: Date = Date()) -> String {
        if case .crashed(let code) = recent.reason {
            return "\(recent.frameworkName), exit code \(code), \(Format.ago(recent.stoppedAt, now: now))"
        }
        return "\(recent.frameworkName), \(whenLabel(recent, now: now))"
    }

    /// "exited 14m ago", "stopped 7h ago". Whole units only, so the command beside it keeps its room.
    static func whenLabel(_ recent: RecentServer, now: Date = Date()) -> String {
        let verb: String? = switch recent.reason {
        case .exited: "exited"
        case .stopped: "stopped"
        default: nil
        }
        let short = Format.short(since: recent.stoppedAt, now: now)
        let when = short == "now" ? "just now" : short + " ago"
        return verb.map { "\($0) \(when)" } ?? when
    }
}

extension LaunchSpec {
    /// The command shortened for a one-line label.
    var displayCommandShort: String {
        viaShell ? displayCommand : VibeKitCore.CommandLine.friendly(arguments)
    }
}
