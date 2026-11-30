import Foundation

// Saved folders changed on the iPhone: renamed, or deleted the Mac's way (nothing in it is lost:
// its items and subfolders move up a level).

extension MobileStore {
    func renameFolder(_ id: String, to name: String, now: Date = .now) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { state in
            guard let index = state.folders.firstIndex(where: { $0.id == id }), state.folders[index].payload.name != trimmed else { return }
            state.folders[index].payload.name = trimmed
            state.folders[index].payload.updatedAt = now.syncMillis
            state.markChanged(folderAt: index, now: now)
        }
    }

    /// Deletes a folder; what was in it goes to its parent (or the top of Saved). Returns how many
    /// items moved.
    @discardableResult
    func deleteFolder(_ id: String, now: Date = .now) -> Int {
        update { state in
            guard let folder = state.folders.first(where: { $0.id == id }) else { return 0 }
            let parent = folder.payload.parent
            var moved = 0
            for index in state.clips.indices where state.clips[index].payload.folder == id {
                state.clips[index].payload.folder = parent
                state.clips[index].updatedAt = max(now.syncMillis, state.clips[index].updatedAt + 1)
                state.clips[index].needsPush = true
                moved += 1
            }
            for index in state.folders.indices where state.folders[index].payload.parent == id {
                state.folders[index].payload.parent = parent
                state.folders[index].payload.updatedAt = now.syncMillis
                state.markChanged(folderAt: index, now: now)
            }
            state.deletes.append(PendingDelete(id: id, spaceId: folder.spaceId, at: max(now.syncMillis, folder.updatedAt + 1)))
            state.folders.removeAll { $0.id == id }
            return moved
        }
    }
}

nonisolated extension MobileState {
    mutating func markChanged(folderAt index: Int, now: Date) {
        folders[index].updatedAt = max(now.syncMillis, folders[index].updatedAt + 1)
        folders[index].needsPush = true
    }
}
