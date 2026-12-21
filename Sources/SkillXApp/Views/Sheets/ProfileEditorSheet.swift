import SwiftUI
import SkillXCore

/// Sheet to create a new profile, save current SkillX mounts as a profile, or rename an existing profile (Red-Team F6).
struct ProfileEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var captureCurrentMounts: Bool = true

    private var isEditingExisting: Bool { store.editingProfile != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "person.2.crop.square.stack")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                Text(isEditingExisting ? "Rename Profile" : "New Skill Profile")
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Profile Name")
                    .font(.subheadline.weight(.medium))
                TextField("e.g., Frontend Focus, Minimal, Research", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            if !isEditingExisting {
                Toggle("Capture current SkillX Library symlink mounts into this profile", isOn: $captureCurrentMounts)
                    .font(.subheadline)
                Text("Profiles only mount or unmount SkillX-managed symlinks. AgentKit (ak) and external CLI skills are never modified.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(isEditingExisting ? "Rename" : "Create Profile") {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    if let existing = store.editingProfile {
                        store.renameProfile(existing, newName: trimmed)
                    } else {
                        store.saveNewProfile(name: trimmed, captureCurrentMounts: captureCurrentMounts)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if let existing = store.editingProfile {
                name = existing.name
            }
        }
    }
}
