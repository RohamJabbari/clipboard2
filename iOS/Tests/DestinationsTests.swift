import Foundation
import Testing
@testable import Clipboard2iOS

// Save into personal and group folders, Send to contacts and groups: the lists, their search,
// and where each copy goes (docs/features/ios.md → Share extension).

@MainActor
struct DestinationsTests {
    let personal = "personal-space"
    let family = MobileSpace(id: "g-family", kind: .group, name: "Family", canSend: true)
    let work = MobileSpace(id: "g-work", kind: .group, name: "Work Team", canSend: true)
    let readOnly = MobileSpace(id: "g-news", kind: .group, name: "Announcements", canSend: false)
    let sam = MobileSpace(id: "d-sam", kind: .direct, name: "Sam", canSend: true)
    let alex = MobileSpace(id: "d-alex", kind: .direct, name: "Álex", canSend: true)

    func folder(_ id: String, _ name: String, in spaceId: String, parent: String? = nil) -> MobileFolder {
        MobileFolder(id: id, spaceId: spaceId, payload: FolderPayload(name: name, parent: parent, createdAt: 1, updatedAt: 1), updatedAt: 1)
    }

    var folders: [MobileFolder] {
        [folder("p-work", "Work", in: personal),
         folder("p-clients", "Clients", in: personal, parent: "p-work"),
         folder("p-recipes", "Recipes", in: personal),
         folder("f-recipes", "Recipes", in: family.id),
         folder("f-cakes", "Cakes", in: family.id, parent: "f-recipes"),
         folder("n-old", "Old", in: readOnly.id)]
    }

    var spaces: [MobileSpace] { [work, sam, readOnly, family, alex] }

    // MARK: Folder paths

    @Test func folderPathsFollowParents() {
        let paths = Destinations.folderPaths(folders.filter { $0.spaceId == personal })
        #expect(paths["p-clients"] == ["Work", "Clients"])
        #expect(paths["p-work"] == ["Work"])
    }

    @Test func unknownParentsAndCyclesReadAsTopLevel() {
        let odd = [folder("a", "A", in: personal, parent: "b"), folder("b", "B", in: personal, parent: "a"),
                   folder("c", "C", in: personal, parent: "missing")]
        let paths = Destinations.folderPaths(odd)
        #expect(paths["a"] == ["A"])
        #expect(paths["b"] == ["B"])
        #expect(paths["c"] == ["C"])
    }

    @Test func tooDeepReadsAsTopLevel() {
        let chain = (0..<10).map { folder("f\($0)", "L\($0)", in: personal, parent: $0 == 0 ? nil : "f\($0 - 1)") }
        let paths = Destinations.folderPaths(chain)
        #expect(paths["f7"]?.count == 8)
        #expect(paths["f9"] == ["L9"])
    }

    // MARK: Save destinations

    @Test func saveDestinationsCoverPersonalAndSendableGroups() {
        let titles = Destinations.saveDestinations(personalSpaceId: personal, folders: folders, spaces: spaces).map(\.title)
        #expect(titles == ["Saved", "Recipes", "Work", "Work ▸ Clients",
                           "Family", "Family ▸ Recipes", "Family ▸ Recipes ▸ Cakes",
                           "Work Team"])
    }

    @Test func groupDestinationsKnowTheirSpaceAndFolder() throws {
        let all = Destinations.saveDestinations(personalSpaceId: personal, folders: folders, spaces: spaces)
        let cakes = try #require(all.first { $0.title == "Family ▸ Recipes ▸ Cakes" })
        #expect(cakes.spaceId == family.id)
        #expect(cakes.folderId == "f-cakes")
        #expect(cakes.isGroup)
        let root = try #require(all.first { $0.title == "Family" })
        #expect(root.folderId == nil)
        #expect(all.first?.isGroup == false)
    }

    @Test func searchMatchesFoldersGroupsAndGroupFolders() {
        let all = Destinations.saveDestinations(personalSpaceId: personal, folders: folders, spaces: spaces)
        func search(_ query: String) -> [String] { Destinations.filter(all, query: query).map(\.title) }
        #expect(search("recipes") == ["Recipes", "Family ▸ Recipes", "Family ▸ Recipes ▸ Cakes"])
        #expect(search("fam") == ["Family", "Family ▸ Recipes", "Family ▸ Recipes ▸ Cakes"])
        #expect(search("family cake") == ["Family ▸ Recipes ▸ Cakes"])
        #expect(search("Family ▸ Recipes") == ["Family ▸ Recipes", "Family ▸ Recipes ▸ Cakes"])
        #expect(search("CLIENTS") == ["Work ▸ Clients"])
        #expect(search("saved") == ["Saved"])
        #expect(search("nothing like this").isEmpty)
        #expect(search("  ").count == all.count)
    }

    // MARK: Send targets

    @Test func sendTargetsAreContactsThenGroupsYouMaySendTo() {
        let names = Destinations.sendTargets(spaces).map(\.name)
        #expect(names == ["Álex", "Sam", "Family", "Work Team"])
    }

    @Test func sendTargetSearch() {
        let targets = Destinations.sendTargets(spaces)
        #expect(Destinations.filter(targets, query: "alex").map(\.name) == ["Álex"])
        #expect(Destinations.filter(targets, query: "team").map(\.name) == ["Work Team"])
        #expect(Destinations.filter(targets, query: "group").map(\.name) == ["Family", "Work Team"])
        #expect(Destinations.filter(targets, query: "contact").map(\.name) == ["Álex", "Sam"])
        #expect(Destinations.filter(targets, query: "").count == 4)
    }

    @Test func sendSummary() {
        let targets = Destinations.sendTargets(spaces)
        #expect(SendTargetPicker.summary(of: [], in: targets) == nil)
        #expect(SendTargetPicker.summary(of: [sam.id], in: targets) == "Sam")
        #expect(SendTargetPicker.summary(of: [sam.id, family.id], in: targets) == "Sam and Family")
        #expect(SendTargetPicker.summary(of: [sam.id, family.id, work.id], in: targets) == "Sam and 2 more")
        #expect(Destinations.sentText(to: ["Sam", "Family", "Work"]) == "Sent to 3 contacts and groups")
    }

    // MARK: Where copies go

    func target(_ space: MobileSpace) -> SendTarget { SendTarget(space: space) }

    @Test func plainShareGoesToCopies() {
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(), destination: nil, targets: [])
        #expect(placements == [ClipPlacement(spaceId: personal, options: SaveOptions())])
    }

    @Test func savingIntoAPersonalFolder() {
        let destination = SaveDestination(spaceId: personal, folderId: "p-work", path: ["Work"], isGroup: false)
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(save: true, label: "Note"),
                                                 destination: destination, targets: [])
        #expect(placements == [ClipPlacement(spaceId: personal, options: SaveOptions(save: true, label: "Note", folderId: "p-work"))])
    }

    @Test func savingIntoAGroupFolderStoresItInTheGroup() {
        let destination = SaveDestination(spaceId: family.id, folderId: "f-cakes", path: ["Family", "Recipes", "Cakes"], isGroup: true)
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(save: true, label: "Torte"),
                                                 destination: destination, targets: [])
        #expect(placements == [
            ClipPlacement(spaceId: personal, options: SaveOptions()),
            ClipPlacement(spaceId: family.id, options: SaveOptions(save: true, label: "Torte", folderId: "f-cakes")),
        ])
    }

    @Test func aDestinationIsIgnoredWithoutSave() {
        let destination = SaveDestination(spaceId: family.id, folderId: "f-cakes", path: ["Family"], isGroup: true)
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(save: false, label: "x"),
                                                 destination: destination, targets: [])
        #expect(placements == [ClipPlacement(spaceId: personal, options: SaveOptions(save: false, label: "x", folderId: nil))])
    }

    @Test func sendingToContactsAndGroupsLikeTheMac() {
        let destination = SaveDestination(spaceId: personal, folderId: "p-work", path: ["Work"], isGroup: false)
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(save: true, label: "Note"),
                                                 destination: destination,
                                                 targets: [target(sam), target(work), target(readOnly)])
        #expect(placements == [
            ClipPlacement(spaceId: personal, options: SaveOptions(save: true, label: "Note", folderId: "p-work")),
            // A contact gets a plain copy, without your label.
            ClipPlacement(spaceId: sam.id, options: SaveOptions()),
            // A group keeps the label and Save, at its top level (your folder is yours).
            ClipPlacement(spaceId: work.id, options: SaveOptions(save: true, label: "Note", folderId: nil)),
            // No Send access: left out.
        ])
    }

    @Test func oneCopyPerSpace() {
        let destination = SaveDestination(spaceId: family.id, folderId: "f-recipes", path: ["Family", "Recipes"], isGroup: true)
        let placements = Destinations.placements(personalSpaceId: personal, save: SaveOptions(save: true),
                                                 destination: destination, targets: [target(family), target(family)])
        #expect(placements.map(\.spaceId) == [personal, family.id])
        #expect(placements[1].options.folderId == "f-recipes")
    }

    // MARK: Spaces from the server

    @Test func spacesAreNamedLikeOnTheMac() throws {
        let key = SyncCrypto.randomBytes(32)
        let sealed = try SyncCrypto.encryptGroupName("Family", spaceKey: key, spaceId: "g1")
        func remote(_ id: String, _ kind: String, name: Data? = nil, members: [MemberName]? = nil, canSend: Bool? = nil) -> RemoteSpace {
            RemoteSpace(id: id, kind: kind, role: "member", ownerUid: "other", wrappedKey: Data(), encryptedName: name,
                        memberCount: 2, createdAt: 0, members: members, canSend: canSend)
        }
        #expect(MobileSpace.make(remote("g1", "group", name: sealed), uid: "me", spaceKey: key)
                == MobileSpace(id: "g1", kind: .group, name: "Family", canSend: true, isOwner: false, canSeeSecrets: true, memberCount: 2))
        #expect(MobileSpace.make(remote("g2", "group", canSend: false), uid: "me", spaceKey: key)?.name == "Group")
        #expect(MobileSpace.make(remote("g2", "group", canSend: false), uid: "me", spaceKey: key)?.canSend == false)
        let direct = MobileSpace.make(remote("d1", "direct", members: [MemberName(uid: "me", name: "roham"), MemberName(uid: "u2", name: "sam")]),
                                      uid: "me", spaceKey: key)
        #expect(direct == MobileSpace(id: "d1", kind: .direct, name: "sam", canSend: true))
        #expect(MobileSpace.make(remote("p", "personal"), uid: "me", spaceKey: key) == nil)
        #expect(MobileSpace.make(remote("a", "authenticator"), uid: "me", spaceKey: key) == nil)
    }

    @Test func thePlatformIsIOS() {
        #expect(SyncConfig.platform == "ios")
    }
}
