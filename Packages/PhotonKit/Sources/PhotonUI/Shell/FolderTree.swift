import PhotonCore

/// One folder in the sidebar.
struct FolderNode: Identifiable, Hashable {
    var scope: BrowseScope
    var name: String
    var children: [FolderNode]?
    /// A folder the user added, which is where the sidebar offers Eject.
    var isRoot = false
    /// Hidden by the user, or inside a folder that is. Only built when hidden folders show.
    var isHidden = false
    var id: BrowseScope { scope }
}

enum FolderTree {
    /// Library roots with their folders below them. `folders` lists each root followed by its folders.
    /// This runs in a view body, so the cost stays linear in the folders. A drive can hold many thousands.
    ///
    /// - Parameters:
    ///   - hidden: Folders the user hid. Each takes everything below it along.
    ///   - showsHidden: Hidden folders stay in the tree, marked. Otherwise they're left out.
    static func build(
        _ folders: [BrowseFolder], hidden: Set<BrowseScope> = [], showsHidden: Bool = false,
        rootName: (BrowseFolder) -> String
    ) -> [FolderNode] {
        var groups: [(root: BrowseFolder, members: [BrowseFolder])] = []
        for folder in folders {
            if folder.isRoot {
                groups.append((folder, []))
            } else if !groups.isEmpty {
                groups[groups.count - 1].members.append(folder)
            }
        }
        return groups.compactMap { root, members in
            let scope = BrowseScope(volume: root.volume, path: root.path)
            let isRootHidden = hidden.contains { $0.contains(scope) }
            if isRootHidden, !showsHidden { return nil }
            var byParent: [String: [BrowseFolder]] = [:]
            // Members come in path order, so a parent comes before what's inside it.
            var hiddenPaths: Set<String> = isRootHidden ? [root.path] : []
            for folder in members {
                let parent = folder.path.lastIndex(of: "/").map { String(folder.path[..<$0]) } ?? ""
                if hidden.contains(BrowseScope(volume: folder.volume, path: folder.path))
                    || hiddenPaths.contains(parent)
                {
                    hiddenPaths.insert(folder.path)
                }
            }
            for folder in members where showsHidden || !hiddenPaths.contains(folder.path) {
                let parent = folder.path.lastIndex(of: "/").map { String(folder.path[..<$0]) } ?? ""
                byParent[parent, default: []].append(folder)
            }
            return FolderNode(
                scope: scope,
                name: root.path.split(separator: "/").last.map(String.init) ?? rootName(root),
                children: nodes(under: root.path, byParent: byParent, hidden: hiddenPaths), isRoot: true,
                isHidden: isRootHidden)
        }
    }

    private static func nodes(
        under parent: String, byParent: [String: [BrowseFolder]], hidden: Set<String>
    ) -> [FolderNode]? {
        guard let direct = byParent[parent] else { return nil }
        return direct.map { folder in
            FolderNode(
                scope: BrowseScope(volume: folder.volume, path: folder.path),
                name: folder.path.split(separator: "/").last.map(String.init) ?? folder.path,
                children: nodes(under: folder.path, byParent: byParent, hidden: hidden),
                isHidden: hidden.contains(folder.path))
        }
    }
}
