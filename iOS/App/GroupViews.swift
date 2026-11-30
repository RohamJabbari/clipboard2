import SwiftUI

// Settings → Groups: everything the Mac's group sheets do (GroupCenter).

/// Your groups, a new one, and joining one with a code.
struct GroupsView: View {
    @Environment(AppModel.self) private var model
    @State private var newName = ""
    @State private var joining = false
    @State private var work = Work()

    private var groups: [MobileSpace] {
        model.store.state.spaces.filter { $0.kind == .group }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                ForEach(groups) { group in
                    NavigationLink {
                        GroupDetailView(groupId: group.id)
                    } label: {
                        HStack(spacing: Theme.Space.m) {
                            ContentBadge(kind: .group, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name)
                                Text(GroupCenter.caption(group)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if groups.isEmpty {
                    Text("No groups yet. Create one to share items and secrets with other people.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Your groups")
            }
            Section {
                HStack {
                    TextField("Group name, e.g. Family", text: $newName)
                        .submitLabel(.done)
                        .onSubmit(create)
                    Button("Create", action: create)
                        .disabled(work.busy || newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Button("Join with an invite code…") { joining = true }
                WorkStatus(work: work)
            } header: {
                Text("New group")
            } footer: {
                Text("Items and secrets in a group are encrypted with a key only its members hold. To add someone, create an invite code in the group and send it to them.")
            }
        }
        .navigationTitle("Groups")
        .sheet(isPresented: $joining) { JoinGroupSheet() }
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        work.run {
            try await model.groups.create(named: name)
            newName = ""
            model.show("Created “\(name)”")
        }
    }
}

/// One group: rename (owner), members and their access, invite codes (owner), leave or delete.
struct GroupDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let groupId: String
    @State private var members: [RemoteMember] = []
    @State private var loading = true
    @State private var invites: [PendingInvite] = []
    @State private var newCode: String?
    @State private var name = ""
    @State private var work = Work()
    @State private var confirmingLeave = false
    @State private var removing: RemoteMember?

    private var group: MobileSpace? { model.store.state.space(groupId) }

    var body: some View {
        if let group {
            form(group)
        } else {
            EmptyState(symbol: "person.2.slash", tint: .secondary, title: "This group is gone",
                       message: "You left it, or its owner deleted it.")
        }
    }

    private func form(_ group: MobileSpace) -> some View {
        Form {
            if group.owns {
                Section("Name") {
                    HStack {
                        TextField("Name", text: $name).submitLabel(.done).onSubmit { rename(group) }
                        Button("Rename") { rename(group) }
                            .disabled(work.busy || name.trimmingCharacters(in: .whitespaces).isEmpty || name == group.name)
                    }
                }
            }
            membersSection(group)
            if group.owns { invitesSection(group) }
            Section {
                WorkStatus(work: work)
                Button(group.owns ? "Delete group…" : "Leave group…", role: .destructive) { confirmingLeave = true }
            }
        }
        .navigationTitle(group.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            name = group.name
            await load(group)
        }
        .refreshable { await load(group) }
        .confirmDelete($confirmingLeave, title: group.owns ? "Delete “\(group.name)”?" : "Leave “\(group.name)”?",
                       action: group.owns ? "Delete group" : "Leave group",
                       message: group.owns
                           ? "All items in the group are deleted for every member. This can't be undone."
                           : "The group's items are removed from this iPhone. The owner can invite you again.") {
            work.run {
                try await model.groups.leaveOrDelete(group)
                dismiss()
            }
        }
        .confirmDelete(Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                       title: "Remove \(removing?.displayName ?? "member")?", action: "Remove",
                       message: "They lose access to the group's items. You can invite them again.") {
            guard let member = removing else { return }
            work.run {
                try await model.groups.remove(member, from: group)
                members.removeAll { $0.uid == member.uid }
            }
        }
    }

    private func membersSection(_ group: MobileSpace) -> some View {
        Section {
            if loading && members.isEmpty { ProgressView() }
            ForEach(members) { member in
                MemberRow(member: member, group: group, isMe: member.uid == model.groups.uid) { canSend, canSeeSecrets in
                    setAccess(of: member, in: group, canSend: canSend, canSeeSecrets: canSeeSecrets)
                }
                .swipeActions {
                    if group.owns && member.role != "owner" {
                        Button("Remove", role: .destructive) { removing = member }
                    }
                }
                .contextMenu {
                    if group.owns && member.role != "owner" {
                        Button("Remove from group", systemImage: "person.badge.minus", role: .destructive) { removing = member }
                    }
                }
            }
        } header: {
            Text("Members")
        } footer: {
            if !group.owns, let note = GroupCenter.accessNote(for: members.first { $0.uid == model.groups.uid }) {
                Text(note)
            } else if group.owns {
                Text("Send: may add items. Secrets: may see the group's passwords and secrets.")
            }
        }
    }

    private func invitesSection(_ group: MobileSpace) -> some View {
        Section {
            if let newCode {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    Text(newCode)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    HStack {
                        Button("Copy", systemImage: "doc.on.doc") { model.copySensitive(newCode, label: "Code copied") }
                        Spacer()
                        ShareLink(item: "Join “\(group.name)” in Clipboard2 with this invite code: \(newCode)") {
                            Label("Send…", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(.borderless)
                    Text("Shown only once. Works for one person, for 7 days.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(invites) { invite in
                LabeledContent {
                    Text("expires \(Date(syncMillis: invite.expiresAt).formatted(.relative(presentation: .named)))")
                } label: {
                    Text("Code from \(Date(syncMillis: invite.createdAt).formatted(date: .abbreviated, time: .shortened))")
                }
                .swipeActions {
                    Button("Revoke", role: .destructive) { revoke(invite, in: group) }
                }
                .contextMenu {
                    Button("Revoke", systemImage: "xmark.circle", role: .destructive) { revoke(invite, in: group) }
                }
            }
            Button("Create invite code", systemImage: "person.badge.plus") {
                work.run {
                    newCode = try await model.groups.createInviteCode(for: group)
                    invites = try await model.groups.invites(for: group)
                }
            }
            .disabled(work.busy)
        } header: {
            Text("Invite people")
        } footer: {
            Text("Anyone with the code can join, so send it privately, for example to a contact. They enter it under Settings → Groups → Join with an invite code.")
        }
    }

    private func load(_ group: MobileSpace) async {
        loading = true
        do {
            members = try await model.groups.members(of: group)
            if group.owns { invites = try await model.groups.invites(for: group) }
        } catch {
            work.error = error.localizedDescription
        }
        loading = false
    }

    private func rename(_ group: MobileSpace) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != group.name else { return }
        work.run {
            try await model.groups.rename(group, to: trimmed)
            model.show("Renamed")
        }
    }

    private func revoke(_ invite: PendingInvite, in group: MobileSpace) {
        work.run {
            try await model.groups.revoke(invite, in: group)
            invites.removeAll { $0.inviteId == invite.inviteId }
        }
    }

    /// Flips at once; on failure it flips back and says why.
    private func setAccess(of member: RemoteMember, in group: MobileSpace, canSend: Bool?, canSeeSecrets: Bool?) {
        guard let index = members.firstIndex(where: { $0.uid == member.uid }) else { return }
        let before = members[index]
        if let canSend { members[index].canSend = canSend }
        if let canSeeSecrets { members[index].canSeeSecrets = canSeeSecrets }
        Task {
            do {
                let updated = try await model.groups.setAccess(of: member, in: group, canSend: canSend, canSeeSecrets: canSeeSecrets)
                if let i = members.firstIndex(where: { $0.uid == member.uid }) { members[i] = updated }
            } catch {
                if let i = members.firstIndex(where: { $0.uid == member.uid }) { members[i] = before }
                model.warn("Couldn't change \(member.displayName)'s access: \(error.localizedDescription)")
            }
        }
    }
}

/// A member: name and role, and their Send and Secrets access (switches for the owner).
private struct MemberRow: View {
    let member: RemoteMember
    let group: MobileSpace
    let isMe: Bool
    let setAccess: (_ canSend: Bool?, _ canSeeSecrets: Bool?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                SourceIcon(name: member.displayName, key: member.uid, size: 30)
                    .clipShape(Circle())
                Text(member.displayName + (isMe ? " (you)" : ""))
                Spacer()
                Text(member.role == "owner" ? "Owner" : "Member").font(.caption).foregroundStyle(.secondary)
            }
            if member.role != "owner" && (group.owns || isMe) {
                HStack(spacing: Theme.Space.s) {
                    AccessToggle(title: "Send", isOn: member.sendAllowed, editable: group.owns) { setAccess(!member.sendAllowed, nil) }
                    AccessToggle(title: "Secrets", isOn: member.secretsAllowed, editable: group.owns) {
                        setAccess(nil, !member.secretsAllowed)
                    }
                }
            }
        }
    }
}

/// One member permission as a pill (the Mac's `AccessPill`); a button for the owner.
private struct AccessToggle: View {
    let title: String
    let isOn: Bool
    let editable: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Label(title, systemImage: isOn ? "checkmark" : "xmark")
                .font(.caption.weight(.medium))
                .padding(.horizontal, Theme.Space.s)
                .padding(.vertical, 4)
                .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                .background(Capsule().fill(isOn ? AnyShapeStyle(Theme.accent.opacity(0.15)) : AnyShapeStyle(Theme.neutralFill)))
        }
        .buttonStyle(.borderless)
        .disabled(!editable)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// Paste an invite code, see which group it is, then join.
private struct JoinGroupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var preview: GroupCenter.InvitePreview?
    @State private var work = Work()

    var body: some View {
        NavigationStack {
            Form {
                if let preview {
                    Section {
                        Label("Join “\(preview.name)”?", systemImage: "person.2.fill").font(.headline)
                        Text("\(preview.memberCount) \(preview.memberCount == 1 ? "member" : "members"). Everything shared there will appear on this iPhone, and they'll see what you share.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        TextField("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX", text: $code)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.continue)
                            .onSubmit(look)
                    } footer: {
                        Text("Paste the group invite code you were sent.")
                    }
                }
                WorkStatus(work: work)
            }
            .navigationTitle("Join a group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if let preview {
                        Button("Join") {
                            work.run {
                                try await model.groups.join(preview)
                                model.show("Joined “\(preview.name)”")
                                dismiss()
                            }
                        }
                        .fontWeight(.semibold)
                        .disabled(work.busy)
                    } else {
                        Button("Continue", action: look)
                            .disabled(work.busy || code.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func look() {
        guard !code.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let groups = model.store.state.spaces.filter { $0.kind == .group }
        work.run { preview = try await model.groups.preview(code: code, knownGroups: groups) }
    }
}

/// A server call in progress, and why the last one failed.
@Observable
final class Work {
    private(set) var busy = false
    var error: String?

    /// Runs one call at a time; its error shows under the form (WorkStatus).
    func run(_ operation: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            do {
                try await operation()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

/// A form's progress and error line for its `Work`.
struct WorkStatus: View {
    let work: Work

    var body: some View {
        if work.busy {
            ProgressView()
        } else if let error = work.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(Theme.Tint.warning)
        }
    }
}
