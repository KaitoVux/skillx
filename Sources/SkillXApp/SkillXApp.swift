import SwiftUI
import AppKit
import SkillXCore

/// Ensures `swift run SkillXApp` activates as a proper `.regular` foreground macOS app
/// receiving full keyboard focus and menu commands (Red-Team F13).
final class SkillXAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SkillXApp: App {
    @NSApplicationDelegateAdaptor(SkillXAppDelegate.self) private var appDelegate
    @State private var store = AppStore()

    var body: some Scene {
        Window("SkillX", id: "main") {
            MainWindowView(store: store)
                .onAppear {
                    store.startIfNeeded()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            SkillXCommands(store: store)
        }

        MenuBarExtra("SkillX", systemImage: "square.stack.3d.up") {
            MenuBarPopoverView(store: store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: store)
        }
    }
}

struct SkillXCommands: Commands {
    @Bindable var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("Find Skills…") {
                store.searchFieldFocusTrigger += 1
            }
            .keyboardShortcut("f", modifiers: .command)
        }

        CommandMenu("Skills") {
            Button("Open Main Window") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Rescan All Directories") {
                store.rescan(forceRefreshGlobalSnapshot: true)
            }
            .keyboardShortcut("r", modifiers: .command)

            Divider()

            Button("All Skills") {
                store.sidebarSelection = .allSkills
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("SkillX Library") {
                store.sidebarSelection = .skillXLibrary
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("Unmanaged Local") {
                store.sidebarSelection = .unmanagedLocal
            }
            .keyboardShortcut("3", modifiers: .command)

            Button("Drifted Skills") {
                store.sidebarSelection = .drifted
            }
            .keyboardShortcut("4", modifiers: .command)

            Button("Context Budget") {
                store.sidebarSelection = .contextBudget
            }
            .keyboardShortcut("5", modifiers: .command)

            Divider()

            Button("Open SKILL.md in Editor") {
                if let url = store.selectedSkill?.primarySourceURL?.appendingPathComponent("SKILL.md") {
                    store.openInEditor(url: url)
                }
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(store.selectedSkill?.primarySourceURL == nil)

            Button("Reveal in Finder") {
                if let url = store.selectedSkill?.primarySourceURL {
                    store.revealInFinder(url: url)
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.selectedSkill?.primarySourceURL == nil)
        }
    }
}
