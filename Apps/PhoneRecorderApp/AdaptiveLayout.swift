import SwiftUI
import UIKit

/// The kind of device the app is running on, for user-facing copy only
/// ("this iPad" vs "this iPhone"). Layout decisions use size classes instead,
/// so Split View, Slide Over, and Stage Manager windows adapt correctly.
@MainActor
enum DeviceNaming {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    /// "iPad" or "iPhone".
    static let current = isPad ? "iPad" : "iPhone"
}

/// Top-level sections of the app.
enum AppSection: Hashable {
    case recordings
    case record
    case status
}

/// Root container. On iPhone it is a standard tab bar; on iPad (iOS 18+) the
/// same tabs become the floating iPad tab bar that converts to a sidebar.
struct RootView: View {
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var live: LiveRecordingStatus
    @State private var selection: AppSection = .recordings

    var body: some View {
        Group {
            if #available(iOS 18.0, *) {
                TabView(selection: $selection) {
                    Tab("Recordings", systemImage: "waveform", value: AppSection.recordings) {
                        RecordingsView(model: model, live: live)
                    }
                    Tab("Record", systemImage: model.isPhoneRecording ? "record.circle.fill" : "mic.fill", value: AppSection.record) {
                        NavigationStack { RecordView(model: model, live: live) }
                    }
                    Tab("Status", systemImage: "gearshape", value: AppSection.status) {
                        NavigationStack { ContentView(model: model) }
                    }
                }
                .tabViewStyle(.sidebarAdaptable)
            } else {
                TabView(selection: $selection) {
                    RecordingsView(model: model, live: live)
                        .tabItem { Label("Recordings", systemImage: "waveform") }
                        .tag(AppSection.recordings)
                    NavigationStack { RecordView(model: model, live: live) }
                        .tabItem { Label("Record", systemImage: "mic.fill") }
                        .tag(AppSection.record)
                    NavigationStack { ContentView(model: model) }
                        .tabItem { Label("Status", systemImage: "gearshape") }
                        .tag(AppSection.status)
                }
            }
        }
        .background { sectionShortcuts }
    }

    /// ⌘1 / ⌘2 / ⌘3 switch sections with a hardware keyboard (shown in the
    /// iPad ⌘-hold shortcut overlay and the iPadOS menu bar).
    private var sectionShortcuts: some View {
        ZStack {
            Button("Recordings") { selection = .recordings }
                .keyboardShortcut("1", modifiers: .command)
            Button("Record") { selection = .record }
                .keyboardShortcut("2", modifiers: .command)
            Button("Status") { selection = .status }
                .keyboardShortcut("3", modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Keeps grouped lists and forms at a comfortable reading width when the
/// window is wide (iPad full screen, landscape, large Stage Manager windows),
/// instead of stretching rows edge to edge. No effect in compact width.
private struct ReadableContentMargins: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .regular {
            GeometryReader { proxy in
                // Margins are measured from the scroll view's edges, so add
                // the safe-area insets (e.g. the floating iPad sidebar) to
                // center the column within the visible area.
                let side = max(24, (proxy.size.width - maxWidth) / 2)
                content
                    .contentMargins(.leading, proxy.safeAreaInsets.leading + side, for: .scrollContent)
                    .contentMargins(.trailing, proxy.safeAreaInsets.trailing + side, for: .scrollContent)
            }
        } else {
            content
        }
    }
}

extension View {
    func readableContentWidth(_ maxWidth: CGFloat = 720) -> some View {
        modifier(ReadableContentMargins(maxWidth: maxWidth))
    }
}

extension String {
    /// True when the first letter is from a right-to-left script (Arabic,
    /// Hebrew, …), so mixed Arabic–English lines read in the right direction.
    var startsWithRightToLeftLetter: Bool {
        for scalar in unicodeScalars where CharacterSet.letters.contains(scalar) {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF:
                return true
            default:
                return false
            }
        }
        return false
    }
}

extension View {
    /// Lays text out right-to-left when it starts with Arabic, keeping
    /// punctuation and embedded English words in natural reading order.
    func naturalTextDirection(for text: String) -> some View {
        environment(\.layoutDirection, text.startsWithRightToLeftLetter ? .rightToLeft : .leftToRight)
    }
}
