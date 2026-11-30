import SwiftUI

// Passwordless on iOS (docs/features/passwordless.md): the window choice, the new device's number,
// and the cards a signed-in iPhone answers (new devices, recoveries, contacts it vouches for).

// MARK: - Session window

/// How long this iPhone stays signed in; Indefinitely needs the typed sentence.
struct SessionWindowPicker: View {
    @Binding var window: SessionWindow
    @Binding var acknowledgement: String

    var body: some View {
        Picker("Stay signed in", selection: $window) {
            ForEach(SessionWindow.presets, id: \.self) { Text($0.title).tag($0) }
        }
        if window == .indefinitely {
            VStack(alignment: .leading, spacing: 6) {
                Label("Staying signed in indefinitely", systemImage: "exclamationmark.shield.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.Tint.warning)
                Text("If this iPhone is lost or stolen, it keeps full access to your synced data until you sign it out from another device. Anyone who can use it unlocked can read your items, approve new devices and delete your account.")
                    .font(.footnote)
                Text("To continue, type: **\(SessionWindow.acknowledgement)**")
                    .font(.footnote)
            }
            TextField(SessionWindow.acknowledgement, text: $acknowledgement)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !acknowledgement.isEmpty && !SessionWindow.isAcknowledged(acknowledgement) {
                Text("Type it exactly as shown.").font(.footnote).foregroundStyle(Theme.Tint.warning)
            }
        } else {
            Text("After that, this iPhone signs out by itself and removes everything it synced.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

// MARK: - The new device's side

/// The big number to find on the other device, with a countdown.
struct DeviceLoginWaitingSection: View {
    @Environment(AppModel.self) private var model
    let progress: DeviceLoginProgress

    var body: some View {
        Section("Waiting for Approval") {
            if progress.isWaiting {
                VStack(spacing: 12) {
                    Text("On a Mac or iPhone that's already signed in, open Settings and pick this number:")
                        .multilineTextAlignment(.center)
                    BigNumber(number: progress.number)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, Int(progress.expiresAt.timeIntervalSince(context.date)))
                        Text("\(left / 60):\(String(format: "%02d", left % 60)) left · stays signed in \(progress.window.title.lowercased())")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ProgressView()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                Button("Cancel", role: .cancel) { model.cancelDeviceLogin() }
            } else {
                Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(Theme.Tint.warning)
                Button("Start Again") { model.cancelDeviceLogin() }
            }
        }
    }

    private var message: String {
        switch progress.status {
        case .waiting: ""
        case .denied: "The request was declined on your other device."
        case .mismatch: "The wrong number was picked on your other device, so this iPhone wasn't let in."
        case .expired: "Nobody approved it in time. Start again and approve it within 5 minutes."
        case .cancelled: "The request was cancelled."
        case .failed(let why): why
        }
    }
}

/// The recovering iPhone's side: the number for the contacts, and when the server lets go.
struct RecoveryWaitingSection: View {
    @Environment(AppModel.self) private var model
    let progress: RecoveryProgress

    var body: some View {
        Section("Recovering Your Account") {
            if progress.status == .waiting {
                VStack(spacing: 12) {
                    Text("Tell your recovery contacts this number. They pick it in Settings on their device:")
                        .multilineTextAlignment(.center)
                    BigNumber(number: progress.number)
                    Text("Approved by \(progress.approvals) of \(progress.needed) · ready \(progress.releaseAt.formatted(date: .abbreviated, time: .shortened)) at the earliest")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Your other devices (if any) are told and can stop this. You can close the app; the recovery continues.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                Button("Stop Recovery", role: .destructive) { model.cancelRecoveryHere() }
            } else {
                Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(Theme.Tint.warning)
                Button("OK") { model.dismissRecovery() }
            }
        }
    }

    private var message: String {
        switch progress.status {
        case .waiting: ""
        case .denied: "A recovery contact declined."
        case .mismatch: "A contact picked the wrong number, so the recovery stopped. Start again."
        case .cancelled: "The recovery was cancelled, from one of your devices or here."
        case .expired: "The recovery expired. Start again."
        case .failed(let why): why
        }
    }
}

private struct BigNumber: View {
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(Theme.Font.heroNumber)
            .monospacedDigit()
            .foregroundStyle(Theme.brandGradient)
            .padding(.horizontal, Theme.Space.xl)
            .padding(.vertical, Theme.Space.xs)
            .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
            .accessibilityLabel("Number \(number)")
    }
}

// MARK: - The signed-in iPhone's side

/// New devices, recoveries of this account, and contacts' recoveries and invitations.
struct SecurityAlertsSection: View {
    let security: SecurityCenter

    var body: some View {
        if !security.accountRecoveries.isEmpty || !security.deviceRequests.isEmpty || !security.helpRequests.isEmpty
            || security.invitations.contains(where: { !$0.accepted }) {
            Section("Needs Your Attention") {
                ForEach(security.accountRecoveries) { AccountRecoveryBanner(security: security, recovery: $0) }
                ForEach(security.deviceRequests) { DeviceRequestCard(security: security, request: $0) }
                ForEach(security.helpRequests) { RecoveryHelpCard(security: security, help: $0) }
                ForEach(security.invitations.filter { !$0.accepted }) { RecoveryInvitationRow(security: security, invitation: $0) }
            }
        }
    }
}

/// Runs a card's action, showing its error under it.
private struct CardAction {
    var busy: Binding<Bool>
    var error: Binding<String?>

    func run(_ operation: @escaping () async throws -> Void) {
        busy.wrappedValue = true
        error.wrappedValue = nil
        Task {
            do { try await operation() } catch { self.error.wrappedValue = error.localizedDescription }
            busy.wrappedValue = false
        }
    }
}

private struct DeviceRequestCard: View {
    let security: SecurityCenter
    let request: PendingDeviceRequest
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let action = CardAction(busy: $busy, error: $error)
        VStack(alignment: .leading, spacing: 8) {
            Label("“\(request.deviceName ?? "Unnamed device")” wants to sign in", systemImage: "iphone.and.arrow.forward")
                .font(.headline)
            Text("\(PasswordlessText.platform(request.platform)) · \(PasswordlessText.location(country: request.country, city: request.city) ?? "Location unknown") · \(Date(syncMillis: request.createdAt).formatted(date: .omitted, time: .shortened)) · stays signed in \(SessionWindow(milliseconds: request.windowMs).title.lowercased())")
                .font(.footnote).foregroundStyle(.secondary)
            if request.newCountry == true {
                Label("New location: this account has never signed in from there.", systemImage: "globe")
                    .font(.footnote).foregroundStyle(Theme.Tint.warning)
            }
            Text("Only approve if you are signing in yourself right now. Pick the number shown on that device:")
                .font(.callout)
            NumberMatchButtons(correct: PasswordlessCrypto.matchNumber(requestId: request.id, devicePublicKey: request.devicePublicKey)) { pick in
                action.run { try await security.approve(request, picked: pick) }
            }
            .disabled(busy)
            HStack {
                Button("Not Now") { action.run { try await security.deny(request, block: false) } }
                Spacer()
                Button("This Wasn't Me", role: .destructive) { action.run { try await security.deny(request, block: true) } }
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning) }
        }
        .padding(.vertical, 4)
    }
}

private struct AccountRecoveryBanner: View {
    let security: SecurityCenter
    let recovery: AccountRecovery
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let action = CardAction(busy: $busy, error: $error)
        VStack(alignment: .leading, spacing: 8) {
            Label("Someone is recovering your account", systemImage: "exclamationmark.octagon.fill")
                .font(.headline).foregroundStyle(.red)
            Text("On “\(recovery.deviceName ?? "a device")” (\(PasswordlessText.location(country: recovery.country, city: recovery.city) ?? "location unknown")), started \(Date(syncMillis: recovery.createdAt).formatted(date: .abbreviated, time: .shortened)). \(recovery.approvals) of \(recovery.needed) contacts approved. It completes \(Date(syncMillis: recovery.releaseAt).formatted(date: .abbreviated, time: .shortened)) unless you stop it.")
                .font(.callout)
            Button("Cancel Recovery", role: .destructive) { action.run { try await security.cancel(recovery) } }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning) }
        }
        .padding(.vertical, 4)
    }
}

private struct RecoveryHelpCard: View {
    let security: SecurityCenter
    let help: RecoveryHelpRequest
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let action = CardAction(busy: $busy, error: $error)
        VStack(alignment: .leading, spacing: 8) {
            Label("\(help.name) is recovering their account", systemImage: "person.badge.key.fill").font(.headline)
            Text("On “\(help.deviceName ?? "a device")”, \(PasswordlessText.location(country: help.country, city: help.city) ?? "location unknown"). Call or meet \(help.name) and ask for the number on their new device. Never approve because of a message alone.")
                .font(.callout)
            NumberMatchButtons(correct: PasswordlessCrypto.matchNumber(requestId: help.id, devicePublicKey: help.devicePublicKey)) { pick in
                action.run { try await security.approve(help, picked: pick) }
            }
            .disabled(busy)
            Button("Decline", role: .destructive) { action.run { try await security.deny(help) } }
                .buttonStyle(.borderless)
                .disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning) }
        }
        .padding(.vertical, 4)
    }
}

private struct RecoveryInvitationRow: View {
    let security: SecurityCenter
    let invitation: RecoveryInvitation
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let action = CardAction(busy: $busy, error: $error)
        VStack(alignment: .leading, spacing: 8) {
            Label("\(invitation.name) asked you to be their recovery contact", systemImage: "person.badge.shield.checkmark")
                .font(.headline)
            Text("If \(invitation.name) loses every device, you help them back in by picking a number they tell you. You can't open their account yourself.")
                .font(.callout)
            HStack {
                Button("Decline") { action.run { try await security.decline(invitation) } }
                Spacer()
                Button("Accept") { action.run { try await security.accept(invitation) } }
                    .buttonStyle(.borderedProminent)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning) }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Contacts

/// Contacts, requests both ways, adding by username, and who you vouch for.
struct ContactsView: View {
    @Environment(AppModel.self) private var model
    @State private var username = ""
    @State private var working = false
    @State private var error: String?

    private var security: SecurityCenter { model.security }
    private var contacts: [MobileSpace] {
        model.store.state.spaces.filter(\.isContact).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.send)
                        .onSubmit { add() }
                    Button("Add") { add() }
                        .disabled(working || username.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning) }
            } header: {
                Text("Add a contact")
            } footer: {
                Text("They see your request and accept it. Then you can send each other items, and vouch for each other's recovery.")
            }

            if !security.contactRequests.incoming.isEmpty {
                Section("Requests") {
                    ForEach(security.contactRequests.incoming) { request in
                        HStack {
                            Label(request.name, systemImage: "person.crop.circle.badge.plus")
                            Spacer()
                            Button("Decline") { run { try await security.dismiss(request) } }
                            Button("Accept") {
                                run {
                                    try await security.accept(request)
                                    await model.syncNow()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            if !security.contactRequests.outgoing.isEmpty {
                Section("Waiting for them") {
                    ForEach(security.contactRequests.outgoing) { request in
                        HStack {
                            Label(request.name, systemImage: "clock")
                            Spacer()
                            Button("Cancel") { run { try await security.dismiss(request) } }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            Section("Contacts") {
                if contacts.isEmpty {
                    Text("No contacts yet.").foregroundStyle(.secondary)
                }
                ForEach(contacts) { contact in
                    Label(contact.name, systemImage: "person.crop.circle")
                }
            }
            if !security.vouchingFor.isEmpty {
                Section {
                    ForEach(security.vouchingFor) { Label($0.name, systemImage: "person.badge.shield.checkmark") }
                } header: {
                    Text("You vouch for")
                } footer: {
                    Text("When one of them recovers their account, their request shows in Settings with a number to pick.")
                }
            }
        }
        .navigationTitle("Contacts")
        .refreshable { await security.refresh() }
        .task { await security.refresh() }
    }

    private func add() {
        let name = username
        run {
            do {
                try await security.requestContact(username: name)
                username = ""
            } catch {
                throw ContactError(message: SecurityCenter.contactError(error, name: name))
            }
        }
    }

    private struct ContactError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        working = true
        error = nil
        Task {
            do { try await operation() } catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
