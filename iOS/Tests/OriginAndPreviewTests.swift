import Foundation
import Testing
@testable import Clipboard2iOS

// Which device an item was copied on ("on Roham's MacBook Pro"), and which items get a picture
// in lists (docs/features/ios.md → Design).

@MainActor
struct OriginAndPreviewTests {
    func clip(_ kind: ClipKind = .text, source: String? = nil) -> MobileClip {
        var payload = ClipPayload(kind: kind.rawValue, text: "x", preview: "x", createdAt: 1, lastCopiedAt: 1, contentHash: "h")
        payload.sourceName = source
        return MobileClip(id: "c", spaceId: "p", payload: payload, updatedAt: 1)
    }

    @Test func namesAGenericiPhoneAfterItsOwner() {
        #expect(DeviceIdentity.name(system: "iPhone", model: "iPhone", username: "roham") == "Roham’s iPhone")
        #expect(DeviceIdentity.name(system: "iPhone", model: "iPhone", username: nil) == "iPhone")
        #expect(DeviceIdentity.name(system: "Work Phone", model: "iPhone", username: "roham") == "Work Phone")
    }

    @Test func showsTheOtherDevice() {
        var mac = clip(source: "Google Chrome")
        mac.payload.stampCopied(on: DeviceIdentity(id: "mac-1", name: "Roham’s MacBook Pro"))
        #expect(mac.origin == "Google Chrome on Roham’s MacBook Pro")

        var noApp = clip()
        noApp.payload.stampCopied(on: DeviceIdentity(id: "mac-1", name: "Office Mac"))
        #expect(noApp.origin == "On Office Mac")
    }

    @Test func saysNothingMoreForThisPhoneOrOlderApps() {
        var mine = clip(source: "iPhone")
        mine.payload.stampCopied(on: .thisPhone)
        #expect(mine.origin == "iPhone")
        #expect(clip(source: "Safari").origin == "Safari")
        #expect(clip().origin == nil)
    }

    @Test func newClipsAreStampedWithThisPhone() throws {
        let made = try ClipImporter.makeClip(.text("hello"), spaceId: "p", options: SaveOptions())
        #expect(made.payload.copiedOnId == DeviceIdentity.thisPhone.id)
        #expect(made.payload.copiedElsewhere(than: .thisPhone) == nil)
    }

    @Test func picturesForImagesAndVisualFiles() {
        var image = clip(.image)
        image.payload.thumbBlob = "t"
        #expect(ClipThumbnails.hasPicture(image))

        func file(_ name: String, size: Int) -> MobileClip {
            var file = clip(.file)
            file.payload.fileBlobs = [FileBlob(name: name, blob: "b", size: size)]
            return file
        }
        #expect(ClipThumbnails.hasPicture(file("WhatsApp Image.jpeg", size: 200_000)))
        #expect(ClipThumbnails.hasPicture(file("Invoice.pdf", size: 1_000_000)))
        #expect(!ClipThumbnails.hasPicture(file("Notes.txt", size: 100)))
        #expect(!ClipThumbnails.hasPicture(file("Huge.mov", size: ClipThumbnails.maxFileBytes + 1)))
        #expect(!ClipThumbnails.hasPicture(clip(.text)))
    }
}
