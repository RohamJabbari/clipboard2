import Foundation
import Observation

/// Groups on the iPhone, as the Mac manages them (Settings → Sync → Groups there): create, rename,
/// members and their access, invite codes, joining with a code, leaving and deleting. The same
/// server calls and key handling as the Mac's `SyncAccount`; nothing new on the server.
@Observable
final class GroupCenter {
    /// The sync client to act with; nil while signed out or signed out by the server.
    @ObservationIgnored var context: () -> MobileSync? = { nil }
    /// After a change: sync, so lists and names follow.
    @ObservationIgnored var onChange: () -> Void = {}

    /// A typed invite code, opened: which group it is.
    struct InvitePreview: Equatable {
        var inviteId: String
        var spaceId: String
        var name: String
        var memberCount: Int
        var spaceKey: Data
    }

    enum GroupError: LocalizedError, Equatable {
        case notSignedIn, invalidCode, notFound, alreadyMember(String), contactCode

        var errorDescription: String? {
            switch self {
            case .notSignedIn: "Sign in to manage groups."
            case .invalidCode: "This code isn't valid. Check it and try again."
            case .notFound: "This code is unknown, already used or expired. Ask for a new one."
            case .alreadyMember(let name): "You're already in “\(name)”."
            case .contactCode: "This is a contact code. Add it under Settings → Contacts."
            }
        }
    }

    private func client() throws -> MobileSync {
        guard let sync = context() else { throw GroupError.notSignedIn }
        return sync
    }

    var uid: String? { context()?.session.uid }

    // MARK: Groups

    func create(named name: String) async throws {
        let sync = try client()
        let id = SyncCrypto.newID()
        let key = SyncCrypto.randomBytes(32)
        _ = try await sync.api.createGroup(
            id: id,
            encryptedName: try SyncCrypto.encryptGroupName(name, spaceKey: key, spaceId: id),
            wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: sync.session.uid,
                                                   memberPublicKey: try SyncCrypto.publicKey(of: sync.session.privateKey)))
        sync.adopt(key, for: id)
        onChange()
    }

    func rename(_ group: MobileSpace, to name: String) async throws {
        let sync = try client()
        let key = try await sync.key(for: group.id)
        try await sync.api.renameGroup(id: group.id, encryptedName: try SyncCrypto.encryptGroupName(name, spaceKey: key, spaceId: group.id))
        onChange()
    }

    /// Owner: deletes it for everyone. Member: leaves it.
    func leaveOrDelete(_ group: MobileSpace) async throws {
        let sync = try client()
        if group.owns {
            try await sync.api.deleteGroup(id: group.id)
        } else {
            try await sync.api.removeMember(groupId: group.id, uid: sync.session.uid)
        }
        onChange()
    }

    // MARK: Members

    func members(of group: MobileSpace) async throws -> [RemoteMember] {
        try await client().api.members(groupId: group.id)
    }

    /// Owner only: Send or Secrets on or off (nil leaves it). Returns the member as the server has
    /// them now, keeping what was set where an older server leaves fields out.
    func setAccess(of member: RemoteMember, in group: MobileSpace, canSend: Bool? = nil,
                   canSeeSecrets: Bool? = nil) async throws -> RemoteMember {
        var updated = try await client().api.setMemberAccess(groupId: group.id, uid: member.uid, canSend: canSend,
                                                             canSeeSecrets: canSeeSecrets)
        updated.canSend = updated.canSend ?? canSend ?? member.canSend
        updated.canSeeSecrets = updated.canSeeSecrets ?? canSeeSecrets ?? member.canSeeSecrets
        return updated
    }

    func remove(_ member: RemoteMember, from group: MobileSpace) async throws {
        try await client().api.removeMember(groupId: group.id, uid: member.uid)
        onChange()
    }

    // MARK: Invites

    /// A new code with the group key sealed to it, formatted to read out. Shown once: the server
    /// only keeps its hash.
    func createInviteCode(for group: MobileSpace) async throws -> String {
        let sync = try client()
        let key = try await sync.key(for: group.id)
        let code = SyncCrypto.Invite.newCode()
        try await sync.api.createInvite(groupId: group.id, inviteId: SyncCrypto.Invite.id(code),
                                        sealedKey: try SyncCrypto.Invite.sealSpaceKey(key, code: code, spaceId: group.id))
        return SyncCrypto.Invite.format(code)
    }

    func invites(for group: MobileSpace) async throws -> [PendingInvite] {
        try await client().api.invites(groupId: group.id)
    }

    func revoke(_ invite: PendingInvite, in group: MobileSpace) async throws {
        try await client().api.revokeInvite(groupId: group.id, inviteId: invite.inviteId)
    }

    /// Looks a typed code up and opens the group key and name it carries.
    func preview(code typed: String, knownGroups: [MobileSpace]) async throws -> InvitePreview {
        guard let code = SyncCrypto.Invite.parse(typed) else { throw GroupError.invalidCode }
        let sync = try client()
        let id = SyncCrypto.Invite.id(code)
        guard let details = try await sync.api.invite(id: id) else { throw GroupError.notFound }
        guard let key = try? SyncCrypto.Invite.openSpaceKey(details.sealedKey, code: code, spaceId: details.spaceId) else {
            throw GroupError.invalidCode
        }
        if details.isContactCode { throw GroupError.contactCode }
        let name = details.encryptedName.flatMap { try? SyncCrypto.decryptGroupName($0, spaceKey: key, spaceId: details.spaceId) }
            ?? "Group"
        if knownGroups.contains(where: { $0.id == details.spaceId }) { throw GroupError.alreadyMember(name) }
        return InvitePreview(inviteId: id, spaceId: details.spaceId, name: name, memberCount: details.memberCount, spaceKey: key)
    }

    /// Joins with the group key wrapped to this account's own key.
    func join(_ invite: InvitePreview) async throws {
        let sync = try client()
        let wrapped = try SyncCrypto.wrapSpaceKey(invite.spaceKey, spaceId: invite.spaceId, memberUid: sync.session.uid,
                                                 memberPublicKey: try SyncCrypto.publicKey(of: sync.session.privateKey))
        do {
            _ = try await sync.api.acceptInvite(id: invite.inviteId, wrappedKey: wrapped)
        } catch let error as SyncAPIError where error.code == "conflict" {
            throw GroupError.alreadyMember(invite.name)
        } catch let error as SyncAPIError where error.status == 404 {
            throw GroupError.notFound
        }
        sync.adopt(invite.spaceKey, for: invite.spaceId)
        onChange()
    }

    /// "Owner · 3 members".
    static func caption(_ group: MobileSpace) -> String {
        let count = group.memberCount ?? 1
        return "\(group.owns ? "Owner" : "Member") · \(count) \(count == 1 ? "member" : "members")"
    }

    /// What a member can't do, from their own row (the Mac's note).
    static func accessNote(for me: RemoteMember?) -> String? {
        guard let me else { return nil }
        switch (me.sendAllowed, me.secretsAllowed) {
        case (true, true): return nil
        case (false, true): return "You can't send to this group."
        case (true, false): return "You can't see this group's secrets."
        case (false, false): return "You can't send to this group or see its secrets."
        }
    }
}
