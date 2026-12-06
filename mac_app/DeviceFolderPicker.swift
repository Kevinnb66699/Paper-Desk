import SwiftUI

private struct FolderTree {
    static let root = "Document"
    static var rootName: String { tr("主目录", "Root Folder") }

    struct Row: Identifiable {
        let path: String
        let depth: Int
        let hasChildren: Bool

        var id: String { path }
        var name: String {
            path == FolderTree.root ? FolderTree.rootName : String(path.split(separator: "/").last ?? "")
        }
    }

    let folders: Set<String>
    private let children: [String: [String]]

    init(paths: [String]) {
        folders = Set(paths.filter { path in
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            return components.first == Substring(Self.root) && !components.contains {
                $0.isEmpty || $0 == "." || $0 == ".."
            }
        })
        var branches: [String: Set<String>] = [:]
        for path in folders {
            var child = path
            while let parent = Self.parent(of: child), branches[parent, default: []].insert(child).inserted {
                child = parent
            }
        }
        children = branches.mapValues { $0.sorted(by: Self.pathOrder) }
    }

    static func parent(of path: String) -> String? {
        path.lastIndex(of: "/").map { String(path[..<$0]) }
    }

    private static func pathOrder(_ lhs: String, _ rhs: String) -> Bool {
        let order = lhs.localizedStandardCompare(rhs)
        return order == .orderedSame ? lhs < rhs : order == .orderedAscending
    }

    func rows(expanded: Set<String>, filter: String, excluding unavailable: String?) -> [Row] {
        if !filter.isEmpty {
            return folders.filter { path in
                path != unavailable && (path.localizedStandardContains(filter)
                    || (path == Self.root && Self.rootName.localizedStandardContains(filter)))
            }.sorted(by: Self.pathOrder).map { Row(path: $0, depth: 0, hasChildren: false) }
        }
        guard !folders.isEmpty else { return [] }
        var rows: [Row] = []
        func append(_ path: String, depth: Int) {
            let subfolders = children[path] ?? []
            rows.append(Row(path: path, depth: depth, hasChildren: !subfolders.isEmpty))
            if expanded.contains(path) {
                for child in subfolders { append(child, depth: depth + 1) }
            }
        }
        append(Self.root, depth: 0)
        return rows
    }
}

struct DeviceFolderPicker: View {
    let title: String
    let paths: [String]
    var unavailable: String? = nil
    @Binding var selection: String
    @State private var query = ""

    var body: some View {
        let tree = FolderTree(paths: paths)
        let selectedPath = tree.folders.contains(selection) && selection != unavailable ? selection : nil
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer(minLength: 12)
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(tr("搜索文件夹", "Search Folders"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 188)
                    .onSubmit {
                        let rows = tree.rows(expanded: [], filter: filter, excluding: unavailable)
                        if !filter.isEmpty, rows.count == 1, let match = rows.first {
                            selection = match.path
                        }
                    }
            }
            DeviceFolderList(title: title, paths: paths, unavailable: unavailable, filter: filter, selection: $selection)
                .clipShape(.rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .frame(height: 176)
            Label(selectedPath.map { tr("已选 \($0)", "Selected \($0)") } ?? tr("请选择文件夹", "Select a folder"),
                  systemImage: selectedPath == nil ? "folder" : "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(selectedPath ?? tr("请选择文件夹", "Select a folder"))
        }
    }
}

struct DeviceFolderList: View {
    let title: String
    let paths: [String]
    var unavailable: String? = nil
    var filter = ""
    @Binding var selection: String
    @State private var expanded: Set<String> = [FolderTree.root]

    var body: some View {
        let tree = FolderTree(paths: paths)
        let rows = tree.rows(expanded: expanded, filter: filter, excluding: unavailable)
        let listSelection = Binding<String?>(
            get: { tree.folders.contains(selection) && selection != unavailable ? selection : nil },
            set: { path in
                if let path, path != unavailable, tree.folders.contains(path) { selection = path }
            }
        )
        List(selection: listSelection) {
            ForEach(rows) { row in
                folderRow(row, searchable: !filter.isEmpty)
                    .tag(row.path)
                    .selectionDisabled(row.path == unavailable || !tree.folders.contains(row.path))
            }
        }
        .listStyle(.plain)
        .accessibilityLabel(title)
        .overlay {
            if rows.isEmpty {
                Text(tr("没有匹配的文件夹", "No matching folders")).foregroundStyle(.secondary)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: selection, initial: true) {
            var parent = FolderTree.parent(of: selection)
            while let path = parent {
                expanded.insert(path)
                parent = FolderTree.parent(of: path)
            }
        }
    }

    private func folderRow(_ row: FolderTree.Row, searchable: Bool) -> some View {
        HStack(spacing: 8) {
            if row.hasChildren {
                let isExpanded = expanded.contains(row.path)
                Button {
                    if expanded.remove(row.path) == nil { expanded.insert(row.path) }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isExpanded ? tr("折叠\(row.name)", "Collapse \(row.name)") : tr("展开\(row.name)", "Expand \(row.name)"))
            } else if !searchable {
                Color.clear.frame(width: 18, height: 1).accessibilityHidden(true)
            }
            Image(systemName: row.path == FolderTree.root ? "internaldrive" : "folder")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if searchable && row.path != FolderTree.root {
                    Text(row.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(row.path == unavailable ? .secondary : .primary)
        .padding(.leading, CGFloat(min(row.depth, 7)) * 13)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help(row.path)
    }
}
