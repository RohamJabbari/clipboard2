#if DEBUG
import SwiftUI

/// Sample data for screenshots and design work, never real user data (Debug builds only).
///
/// Launch with `-demo`; also `-demoTab copies|saved|auth|settings`, `-demoLocked` (Auth stays
/// locked), `-demoFirstSync` (the first-sync screen), `-demoSignIn` (the sign-in sheet),
/// `-demoEmpty` (no items), `-demoSignedOut` and `-demoFiles <folder>` (each file in it as a clip,
/// for trying what other apps do with it). The session never syncs: there's no server.
struct DemoData {
    var tab: RootView.Tab
    var locked: Bool
    var empty: Bool
    var signedOut: Bool
    var showsSignIn: Bool
    var showsFirstSync: Bool

    static let launch: DemoData? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-demo") else { return nil }
        let tab = args.firstIndex(of: "-demoTab").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        return DemoData(tab: tab.flatMap(RootView.Tab.init(rawValue:)) ?? .copies,
                        locked: args.contains("-demoLocked"),
                        empty: args.contains("-demoEmpty"),
                        signedOut: args.contains("-demoSignedOut"),
                        showsSignIn: args.contains("-demoSignIn"),
                        showsFirstSync: args.contains("-demoFirstSync"))
    }()

    static let personalSpace = "demo-personal"

    var session: MobileSession? {
        guard !signedOut else { return nil }
        return MobileSession(uid: "demo-user", email: "alex@example.com", token: "", accountKey: Data(), privateKey: Data(),
                             personalSpaceId: Self.personalSpace, username: "alex")
    }

    var firstSync: AppModel.FirstSync? {
        guard showsFirstSync else { return nil }
        var progress = SyncProgress()
        progress.begin(cursors: [Self.personalSpace: 0], heads: [Self.personalSpace: 1000])
        progress.page(spaceId: Self.personalSpace, items: 640, nextSince: 640, hasMore: true)
        return AppModel.FirstSync(progress: progress)
    }

    func model() -> AppModel {
        let url = FileManager.default.temporaryDirectory.appending(path: "demo-items.json")
        try? FileManager.default.removeItem(at: url)
        let store = MobileStore(url: url)
        let space = signedOut ? MobileState.localSpaceId : Self.personalSpace
        if !empty { store.update { $0 = Self.state(space: space) } }
        let vault = MobileVault(keychain: nil)
        if !empty { vault.update { $0 = Self.vault } }
        let codes = SignInCodeStore(keychain: nil, defaults: UserDefaults(suiteName: "demo") ?? .standard)
        if !empty {
            codes.save(message: "G-482913 is your Google verification code.", sender: "22000", now: .now.addingTimeInterval(-50))
            codes.save(message: "Your sign-in code is 730 215. Don't share it.", sender: "+43 660 0000000", now: .now.addingTimeInterval(-120))
        }
        let lock = AuthLock(authenticate: { [locked] _ in !locked })
        return AppModel(store: store, vault: vault, codes: codes, authLock: lock)
    }

    // MARK: Sample items

    private static func ago(_ seconds: TimeInterval) -> Int64 { Int64((Date.now.timeIntervalSince1970 - seconds) * 1000) }

    private static func clip(_ id: String, _ kind: ClipKind = .text, text: String? = nil, source: String?, ago seconds: TimeInterval,
                             space: String, configure: (inout ClipPayload) -> Void = { _ in }) -> MobileClip {
        let time = ago(seconds)
        var payload = ClipPayload(kind: kind.rawValue, text: text, preview: text.map { TextPreview.make($0) }, createdAt: time,
                                  lastCopiedAt: time, contentHash: "demo:\(id)")
        payload.sourceName = source
        configure(&payload)
        return MobileClip(id: id, spaceId: space, payload: payload, updatedAt: time, fingerprint: "demo")
    }

    private static func saved(_ payload: inout ClipPayload, label: String? = nil, folder: String? = nil, ago seconds: TimeInterval) {
        payload.isPinned = true
        payload.pinnedAt = ago(seconds)
        payload.label = label
        payload.folder = folder
    }

    static func state(space: String) -> MobileState {
        var state = MobileState()
        let hour: TimeInterval = 3600
        state.clips = [
            clip("c1", text: "Meeting moved to 3 pm, room Danube. Bring the Q4 numbers and the new roadmap draft.",
                 source: "Messages", ago: 90, space: space),
            clip("c2", text: "https://developer.apple.com/design/human-interface-guidelines/color", source: "Safari",
                 ago: 8 * 60, space: space) { saved(&$0, ago: 30 * 60) },
            clip("c3", .image, source: "Photos", ago: 25 * 60, space: space) {
                $0.thumbBlob = thumbnail()
                $0.imageWidth = 4032
                $0.imageHeight = 3024
            },
            clip("c4", text: "#3B82F6", source: "Figma", ago: 52 * 60, space: space),
            clip("c5", text: "git switch -c ios-design origin/main", source: "Terminal", ago: 2 * hour, space: space),
            clip("c6", .file, source: "Files", ago: 3 * hour, space: space) {
                $0.fileBlobs = [FileBlob(name: "Quarterly Report.pdf", blob: "demo-f1", size: 2_480_000),
                                FileBlob(name: "Budget 2027.xlsx", blob: "demo-f2", size: 96_000)]
                $0.byteCount = 2_576_000
            },
            clip("c7", text: "AKIAIOSFODNN7EXAMPLE", source: "Notes", ago: 5 * hour, space: space),
            clip("c8", text: #"{"id": 42, "name": "Clipboard2", "platforms": ["macOS", "iOS"], "sync": true}"#,
                 source: "Xcode", ago: 26 * hour, space: space),
            clip("c9", text: "hello@example.com", source: "Mail", ago: 28 * hour, space: space),
            clip("c10", text: "+43 660 1234567", source: "Contacts", ago: 3 * 24 * hour, space: space),
            clip("c11", text: "Guest-Network-2026", source: "Notes", ago: 6 * 24 * hour, space: space) {
                saved(&$0, label: "Wi-Fi for guests", folder: "f-home", ago: 6 * 24 * hour)
            },
            clip("c12", text: "Yesterday: shipped the share sheet. Today: iOS design pass. Blocked: nothing.",
                 source: "Slack", ago: 9 * 24 * hour, space: space) {
                saved(&$0, label: "Standup template", folder: "f-work", ago: 9 * 24 * hour)
            },
            clip("c13", text: "Thank you for reaching out! I'll get back to you within one business day.",
                 source: "Mail", ago: 12 * 24 * hour, space: space) { saved(&$0, label: "Auto reply", ago: 12 * 24 * hour) },
        ]
        state.clips += [
            clip("c14", text: "Lunch with Sam, 14 May 2027 at 12:30, Praterstraße 11, 1020 Wien", source: "Messages",
                 ago: 26 * hour, space: space),
            clip("c15", text: "1Z999AA10123456784", source: "Mail", ago: 27 * hour, space: space),
        ]
        state.clips += fileClips(space: space)
        // Copied on the Mac, and contents on this device, so the full preview opens offline.
        for index in state.clips.indices {
            switch state.clips[index].id {
            case "c1", "c2", "c5": state.clips[index].payload.stampCopied(on: DeviceIdentity(id: "demo-mac", name: "Alex’s MacBook Pro"))
            case "c3": state.clips[index].localImage = thumbnail()
            case "c6": state.clips[index].localFiles = demoFiles()
            default: break
            }
        }
        let created = ago(30 * 24 * hour)
        state.folders = [
            MobileFolder(id: "f-work", spaceId: space, payload: FolderPayload(name: "Work", label: "Office", createdAt: created, updatedAt: created), updatedAt: created),
            MobileFolder(id: "f-home", spaceId: space, payload: FolderPayload(name: "Home", createdAt: created, updatedAt: created), updatedAt: created),
            MobileFolder(id: "f-recipes", spaceId: space, payload: FolderPayload(name: "Recipes", createdAt: created, updatedAt: created), updatedAt: created),
            MobileFolder(id: "f-snippets", spaceId: space, payload: FolderPayload(name: "Snippets", parent: "f-work", createdAt: created, updatedAt: created), updatedAt: created),
            MobileFolder(id: "g-trips", spaceId: "demo-family", payload: FolderPayload(name: "Trips", createdAt: created, updatedAt: created), updatedAt: created),
        ]
        state.spaces = [
            MobileSpace(id: "demo-family", kind: .group, name: "Family", canSend: true),
            MobileSpace(id: "demo-sam", kind: .direct, name: "Sam", canSend: true),
        ]
        state.lastSync = .now.addingTimeInterval(-40)
        return state
    }

    private static func fileClips(space: String) -> [MobileClip] {
        let args = ProcessInfo.processInfo.arguments
        guard let folder = args.firstIndex(of: "-demoFiles").flatMap({ args.indices.contains($0 + 1) ? args[$0 + 1] : nil }),
              let files = try? FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: nil)
        else { return [] }
        return files.compactMap { file in
            var clip = try? ClipImporter.makeClip(.files([file]), spaceId: space, options: SaveOptions())
            clip?.needsPush = false
            return clip
        }
    }

    static var vault: VaultState {
        let created = ago(60 * 24 * 3600)
        func otp(_ id: String, issuer: String, account: String, secret: String, urls: [String]? = nil) -> MobileOTP {
            var payload = OTPPayload(issuer: issuer, account: account, secret: secret, algorithm: "SHA1", digits: 6, period: 30,
                                     createdAt: created, updatedAt: created)
            payload.urls = urls
            return MobileOTP(id: id, spaceId: personalSpace, payload: payload)
        }
        var vault = VaultState()
        vault.secrets = [
            MobileSecret(id: "s1", spaceId: personalSpace, payload: SecretPayload(name: "GitHub", value: "correct-horse-battery",
                                                                                   createdAt: created, username: "alex@example.com", urls: ["github.com"])),
            MobileSecret(id: "s2", spaceId: personalSpace, payload: SecretPayload(name: "Example Bank", value: "staple-orbit-77",
                                                                                   createdAt: created, username: "alex", urls: ["bank.example.com"])),
            MobileSecret(id: "s3", spaceId: "demo-family", payload: SecretPayload(name: "Home Wi-Fi", value: "sunny-garden-42",
                                                                                   createdAt: created)),
        ]
        vault.otps = [
            otp("o1", issuer: "GitHub", account: "alex@example.com", secret: "JBSWY3DPEHPK3PXP", urls: ["github.com"]),
            otp("o2", issuer: "Google", account: "alex@example.com", secret: "GEZDGNBVGY3TQOJQ"),
            otp("o3", issuer: "Cloudflare", account: "alex", secret: "MFRGGZDFMZTWQ2LK"),
        ]
        vault.origins = [
            MobileOrigin(id: "n1", spaceId: personalSpace,
                         payload: OriginPayload(name: "github.com", domains: ["github.com"],
                                                notes: [OriginPayload.Note(id: "n1a", text: "Recovery codes are in the safe",
                                                                           createdAt: created, updatedAt: created)],
                                                createdAt: created, updatedAt: created)),
        ]
        return vault
    }

    /// A three-page PDF and the landscape as a photo, as the file clip's files.
    private static func demoFiles() -> [LocalFile] {
        let folder = SharedContainer.filesDirectory.appending(path: "demo-c6", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdf = folder.appending(path: "Quarterly Report.pdf")
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        try? UIGraphicsPDFRenderer(bounds: page).writePDF(to: pdf) { context in
            for number in 1...3 {
                context.beginPage()
                ("Quarterly Report\n\nPage \(number) of 3" as NSString)
                    .draw(in: page.insetBy(dx: 72, dy: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 28, weight: .semibold)])
            }
        }
        let photo = folder.appending(path: "Site photo.png")
        try? FileManager.default.removeItem(at: photo)
        try? FileManager.default.copyItem(at: SharedContainer.blobsDirectory.appending(path: thumbnail()), to: photo)
        return [pdf, photo].map { url in
            LocalFile(name: url.lastPathComponent, path: "demo-c6/\(url.lastPathComponent)",
                      size: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// A made-up picture (a gradient landscape), written once as the image clip's thumbnail.
    private static func thumbnail() -> String {
        let name = "demo-thumb.png"
        let url = SharedContainer.blobsDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: url.path) else { return name }
        let size = CGSize(width: 480, height: 360)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let colors = [UIColor(red: 0.98, green: 0.62, blue: 0.40, alpha: 1).cgColor,
                          UIColor(red: 0.55, green: 0.36, blue: 0.85, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            UIColor(white: 1, alpha: 0.9).setFill()
            cg.fillEllipse(in: CGRect(x: 320, y: 70, width: 70, height: 70))
            UIColor(red: 0.20, green: 0.16, blue: 0.38, alpha: 1).setFill()
            let hills = UIBezierPath()
            hills.move(to: CGPoint(x: 0, y: 360))
            hills.addLine(to: CGPoint(x: 0, y: 250))
            hills.addCurve(to: CGPoint(x: 480, y: 230), controlPoint1: CGPoint(x: 140, y: 160), controlPoint2: CGPoint(x: 300, y: 320))
            hills.addLine(to: CGPoint(x: 480, y: 360))
            hills.fill()
        }
        try? image.pngData()?.write(to: url)
        return name
    }
}
#endif
