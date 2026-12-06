import Foundation

/// Names a folder by its git repository, reading `.git` files directly instead of running git.
public enum ProjectResolver {
    public static func resolve(_ directory: String, home: String = NSHomeDirectory()) -> Project {
        let fm = FileManager.default
        var dir = directory
        while dir != "/" && dir != home && !dir.isEmpty {
            let dotGit = (dir as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                return project(directory: directory, root: dir, dotGit: dotGit, isDirectory: isDir.boolValue)
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return Project(name: (directory as NSString).lastPathComponent, root: directory, subpath: nil, branch: nil, worktree: nil)
    }

    private static func project(directory: String, root: String, dotGit: String, isDirectory: Bool) -> Project {
        var gitDir = dotGit
        var name = (root as NSString).lastPathComponent
        var worktree: String?

        if !isDirectory {
            // Linked worktree or submodule: `.git` is a file that points at the real git dir.
            guard let contents = try? String(contentsOfFile: dotGit, encoding: .utf8),
                  let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else {
                return Project(name: name, root: root, subpath: subpath(directory, root), branch: nil, worktree: nil)
            }
            var target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.hasPrefix("/") { target = (root as NSString).appendingPathComponent(target) }
            target = URL(fileURLWithPath: target).standardized.path
            gitDir = target
            if let common = commonDirectory(ofWorktree: target) {
                name = repositoryName(common)
                worktree = (root as NSString).lastPathComponent
            }
        }

        return Project(name: name, root: root, subpath: subpath(directory, root), branch: branch(gitDir: gitDir), worktree: worktree)
    }

    /// The shared repository a linked worktree's own git dir belongs to, or nil when `gitDir` is not a worktree's.
    /// Git names it in the worktree's `commondir` file (`../..`). Without one, only `<repo>/.git/worktrees/<name>`
    /// counts: a submodule inside a worktree keeps its git dir at `.git/worktrees/<name>/modules/<path>`, and it is
    /// a repository of its own.
    private static func commonDirectory(ofWorktree gitDir: String) -> String? {
        let file = (gitDir as NSString).appendingPathComponent("commondir")
        if let contents = try? String(contentsOfFile: file, encoding: .utf8) {
            let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                let path = line.hasPrefix("/") ? line : (gitDir as NSString).appendingPathComponent(line)
                return URL(fileURLWithPath: path).standardized.path
            }
        }
        let parent = (gitDir as NSString).deletingLastPathComponent
        guard (parent as NSString).lastPathComponent == "worktrees" else { return nil }
        let common = (parent as NSString).deletingLastPathComponent
        return (common as NSString).lastPathComponent == ".git" ? common : nil
    }

    /// A repository's name from its git dir: the folder holding `.git` or a hidden bare repository such as `.bare`,
    /// or a bare repository's own name without `.git` (`shop.git` is `shop`).
    private static func repositoryName(_ common: String) -> String {
        let last = (common as NSString).lastPathComponent
        if last.hasPrefix(".") { return ((common as NSString).deletingLastPathComponent as NSString).lastPathComponent }
        return last.hasSuffix(".git") && last.count > 4 ? String(last.dropLast(4)) : last
    }

    public static func branch(gitDir: String) -> String? {
        let head = (gitDir as NSString).appendingPathComponent("HEAD")
        guard let contents = try? String(contentsOfFile: head, encoding: .utf8) else { return nil }
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("ref: refs/heads/") { return String(line.dropFirst("ref: refs/heads/".count)) }
        if line.count >= 7, !line.hasPrefix("ref:") { return String(line.prefix(7)) }
        return nil
    }

    private static func subpath(_ directory: String, _ root: String) -> String? {
        guard directory.count > root.count, directory.hasPrefix(root + "/") else { return nil }
        return String(directory.dropFirst(root.count + 1))
    }
}
