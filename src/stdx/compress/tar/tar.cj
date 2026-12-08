/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.compress.tar

import std.fs.{Path, File, FileInfo, Directory, SymbolicLink, HardLink, OpenMode, remove, exists, canonicalize}
import std.io.{InputStream, OutputStream, copy}

public class Tar {
    private init() {} // static class

    public static func archive(fromDir!: String, destFile!: String, includeBaseDirectory!: Bool): Unit {
        try (file = File(destFile, OpenMode.Write)) {
            Tar.archive(fromDir: Path(fromDir), destStream: file, includeBaseDirectory: includeBaseDirectory)
        }
    }

    public static func archive(fromDir!: Path, destFile!: Path, includeBaseDirectory!: Bool): Unit {
        try (file = File(destFile, OpenMode.Write)) {
            Tar.archive(fromDir: fromDir, destStream: file, includeBaseDirectory: includeBaseDirectory)
        }
    }

    public static func archive<T>(fromDir!: String, destStream!: T, includeBaseDirectory!: Bool): Unit where T <: OutputStream {
        Tar.archive(fromDir: Path(fromDir), destStream: destStream, includeBaseDirectory: includeBaseDirectory)
    }

    public static func archive<T>(fromDir!: Path, destStream!: T, includeBaseDirectory!: Bool): Unit where T <: OutputStream {
        Tar.archive(fromDir: fromDir, filter: {_ => true}, destStream: destStream,
            includeBaseDirectory: includeBaseDirectory)
    }

    public static func archive(fromDir!: String, filter!: (String) -> Bool, destFile!: String,
        includeBaseDirectory!: Bool): Unit {
        try (file = File(destFile, OpenMode.Write)) {
            Tar.archive(fromDir: Path(fromDir), filter: {p: Path => filter(p.toString())}, destStream: file,
                includeBaseDirectory: includeBaseDirectory)
        }
    }

    public static func archive(fromDir!: Path, filter!: (Path) -> Bool, destFile!: Path, includeBaseDirectory!: Bool): Unit {
        try (file = File(destFile, OpenMode.Write)) {
            Tar.archive(fromDir: fromDir, filter: filter, destStream: file, includeBaseDirectory: includeBaseDirectory)
        }
    }

    protected static func archive<T>(fromDir!: Path, filter!: (Path) -> Bool, destStream!: T,
        includeBaseDirectory!: Bool): Unit where T <: OutputStream {
        if (!exists(fromDir)) {
            throw TarException("Source directory does not exist: '${fromDir}'.")
        }
        if (!FileInfo(fromDir).isDirectory()) {
            throw TarException("Source path is not a directory: '${fromDir}'.")
        }
        let fromDirCanonicalized = canonicalize(fromDir)
        if (isRootPath(fromDirCanonicalized.toString())) {
            throw TarException("Cannot archive root directory: '${fromDir}'.")
        }
        let fromDirNormalized = fromDirCanonicalized.normalizePath()
        let fromDirNormalizedPath = Path(fromDirNormalized)
        let tarWriter = TarWriter(destStream)
        let prefixLength: Int64
        if (includeBaseDirectory) {
            tarWriter.write(path: fromDirNormalized, entryName: fromDirNormalizedPath.fileName)
            prefixLength = fromDirNormalizedPath.parent.toString().size + 1
        } else {
            prefixLength = fromDirNormalized.size + 1
        }
        Directory.walkRecursively(Path(fromDirNormalized)) {
            fileInfo, targetType =>
                if (!filter(fileInfo.path)) {
                    return
                }
                var entryName = fileInfo.path.toString()[prefixLength..]
                if (targetType == TargetType.Directory) {
                    entryName += "/"
                }
                tarWriter.write(fileInfo, entryName: entryName)
        }
        tarWriter.finish()
    }

    public static func extract(fromTar!: String, destDir!: String, overwrite!: Bool): Unit {
        try (file = File(fromTar, OpenMode.Read)) {
            Tar.extract(fromStream: file, destDir: Path(destDir), overwrite: overwrite)
        }
    }

    public static func extract(fromTar!: Path, destDir!: Path, overwrite!: Bool): Unit {
        try (file = File(fromTar, OpenMode.Read)) {
            Tar.extract(fromStream: file, destDir: destDir, overwrite: overwrite)
        }
    }

    public static func extract<T>(fromStream!: T, destDir!: String, overwrite!: Bool): Unit where T <: InputStream {
        Tar.extract(fromStream: fromStream, destDir: Path(destDir), overwrite: overwrite)
    }

    public static func extract<T>(fromStream!: T, destDir!: Path, overwrite!: Bool): Unit where T <: InputStream {
        if (!exists(destDir)) {
            Directory.create(destDir, recursive: true)
        }
        let destAbsoluteDir = canonicalize(destDir)

        let tarReader = TarReader(fromStream)
        for (entry in tarReader) {
            let entryPath = destAbsoluteDir.join(entry.name)

            if (!isPathWithinDirectory(entryPath.normalize(), destAbsoluteDir)) {
                throw TarException("Zip slip detected: '${entry.name}'.")
            }

            let parentDir = entryPath.parent
            // Resolve and validate the parent directory before performing any file system
            // mutation. This must happen before remove(entryPath): if an existing ancestor
            // of parentDir is a symbolic link pointing outside the extraction root, the
            // resolved parentDir escapes destDir and removing entryPath through that
            // symlinked parent would delete a file outside destDir.
            ensureRegularFileParentWithinDirectory(parentDir, destAbsoluteDir, entry.name)

            if (exists(entryPath)) {
                if (!overwrite) {
                    throw TarException("File '${entryPath}' already exists and overwrite is disabled.")
                }
                if (!FileInfo(entryPath).isDirectory()) {
                    remove(entryPath)
                }
            }

            if (!parentDir.isEmpty() && !exists(parentDir)) {
                Directory.create(parentDir, recursive: true)
            }
            // Re-validate the parent directory after Directory.create(parentDir, recursive: true).
            // Under normal circumstances the newly created directory is still within the root,
            // but performing a canonicalize check on the complete parentDir ensures the final
            // actual parent directory has not been redirected before proceeding with the
            // creation of the entry. This applies to regular files, directories as well as
            // symlink and hard link entries.
            ensureRegularFileParentWithinDirectory(parentDir, destAbsoluteDir, entry.name)

            match (entry.entryType) {
                case TarEntryType.Directory =>
                    if (!exists(entryPath)) {
                        Directory.create(entryPath, recursive: true)
                    }
                case TarEntryType.RegularFile | TarEntryType.V7RegularFile | TarEntryType.ContiguousFile =>
                    if (let Some(stream) <- entry.stream) {
                        try (outputFile = File(entryPath.toString(), OpenMode.Write)) {
                            copy(stream, to: outputFile)
                        }
                    }
                case TarEntryType.Symlink =>
                    checkSymbolicLinkTarget(entry.linkName, entryPath, destAbsoluteDir)
                    SymbolicLink.create(entryPath, to: Path(entry.linkName))
                case TarEntryType.HardLink =>
                    let hardLinkTarget = checkHardLinkTarget(entry.linkName, destAbsoluteDir)
                    HardLink.create(entryPath, to: hardLinkTarget)
                case _ => continue
            }
            if (entry.entryType != TarEntryType.Symlink && !isSymbolicLinkEntry(entryPath)) {
                Native.setFileAttributes(entryPath, entry)
            }
        }
    }

    private static func isSymbolicLinkEntry(path: Path): Bool {
        try {
            return FileInfo(path).isSymbolicLink()
        } catch (_: Exception) {
            return false
        }
    }

    static func isWindowsDrivePrefix(path: String): Bool {
        return path.size >= 2 && path[0].isAsciiLetter() && path[1] == b':'
    }

    @When[os == "Windows"]
    private static func hasDisallowedDrivePrefix(path: String): Bool {
        return isWindowsDrivePrefix(path)
    }

    @When[os != "Windows"]
    private static func hasDisallowedDrivePrefix(_: String): Bool {
        return false
    }

    private static func checkSymbolicLinkTarget(linkName: String, linkPath: Path, destDir: Path) {
        if (hasDisallowedDrivePrefix(linkName)) {
            throw TarException("Symbolic link target points outside destination directory.")
        }
        var linkTarget = Path(linkName)
        if (linkTarget.isRelative()) {
            let linkParent = linkPath.parent
            if (!linkParent.isEmpty()) {
                linkTarget = linkParent.join(linkTarget).normalize()
            }
        }
        if (!isPathWithinDirectory(linkTarget, destDir)) {
            throw TarException("Symbolic link target points outside destination directory.")
        }
    }

    private static func checkHardLinkTarget(linkName: String, destDir: Path): Path {
        if (hasDisallowedDrivePrefix(linkName)) {
            throw TarException("Hard link target points outside destination directory.")
        }
        var linkTarget = Path(linkName)
        if (linkTarget.isRelative()) {
            linkTarget = destDir.join(linkTarget).normalize()
        } else {
            throw TarException("Hard link target is an absolute path outside destination directory.")
        }
        if (!isPathWithinDirectory(linkTarget, destDir)) {
            throw TarException("Hard link target points outside destination directory.")
        }
        ensureRegularFileParentWithinDirectory(linkTarget.parent, destDir, linkName)
        if (isSymbolicLinkEntry(linkTarget)) {
            let resolvedTarget = try {
                canonicalize(linkTarget)
            } catch (_: Exception) {
                throw TarException("Hard link target resolves outside destination directory.")
            }
            if (!isPathWithinDirectory(resolvedTarget, destDir)) {
                throw TarException("Hard link target resolves outside destination directory.")
            }
        } else if (exists(linkTarget)) {
            let resolvedTarget = canonicalize(linkTarget)
            if (!isPathWithinDirectory(resolvedTarget, destDir)) {
                throw TarException("Hard link target resolves outside destination directory.")
            }
        }
        return linkTarget
    }

    /**
     * Check whether a path is within the directory.
     */
    private static func isPathWithinDirectory(path: Path, dir: Path): Bool {
        let normalizedPath = path.normalize().toString()
        let normalizedDir = dir.normalize().toString()

        if (normalizedPath == normalizedDir) {
            return true
        }

        if (normalizedDir.endsWith(Path.Separator)) {
            return normalizedPath.startsWith(normalizedDir)
        }

        return normalizedPath.startsWith("${normalizedDir}${Path.Separator}")
    }

    /**
     * Ensure the parentDir is within the target directory
     */
    private static func ensureRegularFileParentWithinDirectory(parentDir: Path, destDir: Path, entryName: String): Unit {
        if (parentDir.isEmpty()) {
            return
        }

        var nearestExistingAncestor = parentDir
        while (!nearestExistingAncestor.isEmpty() && !exists(nearestExistingAncestor)) {
            nearestExistingAncestor = nearestExistingAncestor.parent
        }

        if (nearestExistingAncestor.isEmpty()) {
            throw TarException("Cannot resolve parent path for tar entry: '${entryName}'.")
        }

        let resolvedAncestor = canonicalize(nearestExistingAncestor)
        if (!isPathWithinDirectory(resolvedAncestor, destDir)) {
            throw TarException("Resolved parent path escapes destination directory for tar entry: '${entryName}'.")
        }

        if (exists(parentDir)) {
            let resolvedParentDir = canonicalize(parentDir)
            if (!isPathWithinDirectory(resolvedParentDir, destDir)) {
                throw TarException("Resolved parent path escapes destination directory for tar entry: '${entryName}'.")
            }
        }
    }
}
