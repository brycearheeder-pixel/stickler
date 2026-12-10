// Stickler (Rufus for Mac) — image scanning (port of the Windows-ISO checks in Rufus' iso.c / wue.c PopulateWindowsVersion).
import Foundation

struct WimImageInfo { var index = 0; var name = ""; var arch = ""; var build = 0; var major = 0; var lang = "" }

final class ImageReport {
    let url: URL
    var isISO = false
    var mountPoint: String?          // where hdiutil mounted the ISO
    var volumeLabel = ""
    var isWindows = false
    var installRel: String?          // e.g. "sources/install.wim"
    var installSize: Int64 = 0
    var bootWimRel: String?
    var bootWimImages = 0
    var efiBootRel: String?          // efi/boot/bootx64.efi
    var hasBootmgr = false
    var hasPantherUnattend = false
    var setupExeRel: String?
    var appraiserRel: String?
    var editions: [WimImageInfo] = []
    var build: Int { editions.first?.build ?? 0 }
    var arch: String { editions.first?.arch ?? "" }
    var language: String { editions.first?.lang ?? "en-US" }
    var isWin11: Bool { isWindows && build >= 22000 }
    var totalBytes: Int64 = 0
    var fileCount = 0
    var otherBigFiles: [String] = []  // >= 4 GiB files other than install.wim (can't go on FAT32)
    var isHybrid = false              // ISO has an MBR (isohybrid) so it can be written in DD mode
    var fileSize: Int64 = 0

    init(url: URL) { self.url = url }

    var windowsName: String {
        guard isWindows else { return "" }
        let ver = isWin11 ? "Windows 11" : (build >= 10240 ? "Windows 10" : "Windows")
        let rel: String = [26200: "25H2", 26100: "24H2", 22631: "23H2", 22621: "22H2", 22000: "21H2", 19045: "22H2", 19044: "21H2"][build] ?? "build \(build)"
        return "\(ver) \(rel) (\(arch == "x86_64" ? "x64" : arch))"
    }
    /// unattend.xml processorArchitecture (Rufus xml_arch_names)
    var unattendArch: String {
        switch arch.lowercased() { case "x86_64", "amd64": return "amd64"; case "arm64", "aarch64": return "arm64"; case "arm": return "arm"; default: return "x86" }
    }
    var installIsSplitNeeded: Bool { installSize >= 4 * 1024 * 1024 * 1024 }

    func path(_ rel: String) -> String { (mountPoint ?? "") + "/" + rel }

    /// Case-insensitive lookup of a relative path inside the mounted ISO.
    func find(_ rel: String) -> String? {
        guard let mp = mountPoint else { return nil }
        var cur = ""
        for comp in rel.split(separator: "/") {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: mp + "/" + cur),
                  let hit = items.first(where: { $0.lowercased() == comp.lowercased() }) else { return nil }
            cur = cur.isEmpty ? hit : cur + "/" + hit
        }
        return cur
    }

    var ownsMount = false              // only detach what we attached ourselves (the ISO may also be open in Finder)
    func unmount() {
        guard let mp = mountPoint else { return }
        if ownsMount, let r = try? runTool(HDIUTIL, ["detach", mp]), r.status != 0 { _ = try? runTool(HDIUTIL, ["detach", mp, "-force"]) }
        mountPoint = nil
    }

    /// Mount point of this image if it's already attached (e.g. double-clicked in Finder).
    static func existingMount(_ path: String) -> String? {
        guard let info = plistTool(HDIUTIL, ["info", "-plist"]), let images = info["images"] as? [[String: Any]] else { return nil }
        let real = (path as NSString).resolvingSymlinksInPath
        for img in images where ((img["image-path"] as? String).map { ($0 as NSString).resolvingSymlinksInPath } == real) {
            if let mp = (img["system-entities"] as? [[String: Any]])?.compactMap({ $0["mount-point"] as? String }).first { return mp }
        }
        return nil
    }

    /// Mounts and scans the image. Throws on unreadable images.
    static func scan(_ url: URL) throws -> ImageReport {
        let r = ImageReport(url: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        r.fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        // isohybrid check: 0x55AA boot signature in the first sector
        if let h = FileHandle(forReadingAtPath: url.path) {
            let d = h.readData(ofLength: 512); try? h.close()
            if d.count == 512 && d[510] == 0x55 && d[511] == 0xAA { r.isHybrid = true }
        }
        let ext = url.pathExtension.lowercased()
        guard ext == "iso" || ext == "udf" else { return r }      // .img etc: raw disk image (DD mode)
        r.isISO = true
        uprintf("Scanning image '\(url.lastPathComponent)'...")
        if let mp = existingMount(url.path) {
            r.mountPoint = mp; r.ownsMount = false
            uprintf("The image is already open (\(mp)); using it as is")
        } else {
            let res = try runTool(HDIUTIL, ["attach", "-readonly", "-nobrowse", "-noverify", "-noautoopen", "-plist", url.path])
            guard res.status == 0, let d = res.output.data(using: .utf8),
                  let pl = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
                  let ents = pl["system-entities"] as? [[String: Any]],
                  let mp = ents.compactMap({ $0["mount-point"] as? String }).first else {
                throw RufusError("Could not open the image. Is it a complete ISO file?\n\(res.output.prefix(300))")
            }
            r.mountPoint = mp; r.ownsMount = true
        }
        let mp = r.mountPoint!
        r.volumeLabel = URL(fileURLWithPath: mp).lastPathComponent
        uprintf("ISO label: '\(r.volumeLabel)', mounted at \(mp)")

        // Walk the tree: size, file count, big files
        let fm = FileManager.default
        if let en = fm.enumerator(at: URL(fileURLWithPath: mp), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let f as URL in en {
                guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
                let s = Int64(v.fileSize ?? 0)
                r.totalBytes += s; r.fileCount += 1
                if s >= 4 * 1024 * 1024 * 1024 {
                    let rel = String(f.path.dropFirst(mp.count + 1))
                    if !["sources/install.wim", "sources/install.esd"].contains(rel.lowercased()) { r.otherBigFiles.append(rel) }
                }
            }
        }
        // Windows detection (Rufus: install.wim/esd/swm in /sources + bootmgr or EFI loader)
        for n in ["sources/install.wim", "sources/install.esd", "sources/install.swm"] {
            if let rel = r.find(n) { r.installRel = rel; break }
        }
        r.bootWimRel = r.find("sources/boot.wim")
        r.efiBootRel = r.find("efi/boot/bootx64.efi") ?? r.find("efi/boot/bootaa64.efi")
        r.hasBootmgr = r.find("bootmgr") != nil
        r.setupExeRel = r.find("setup.exe")
        r.appraiserRel = r.find("sources/appraiserres.dll")
        r.hasPantherUnattend = r.find("sources/$OEM$/$$/Panther/unattend.xml") != nil
        if let inst = r.installRel, r.bootWimRel != nil, (r.efiBootRel != nil || r.hasBootmgr) {
            r.isWindows = true
            r.installSize = ((try? fm.attributesOfItem(atPath: r.path(inst)))?[.size] as? NSNumber)?.int64Value ?? 0
            r.editions = wimInfo(r.path(inst))
            if let b = r.bootWimRel { r.bootWimImages = wimInfo(r.path(b)).count }
            uprintf("Detected \(r.windowsName): \(r.editions.count) edition(s), install image \(sizeString(r.installSize))")
            for e in r.editions { uprintf("  • \(e.index): \(e.name) [\(e.arch), build \(e.build), \(e.lang)]") }
        } else {
            uprintf("Not a Windows installation image\(r.isHybrid ? " (ISOHybrid: can be written in DD mode)" : "")")
        }
        return r
    }

    /// Parses `wimlib-imagex info` output (one entry per image).
    static func wimInfo(_ path: String) -> [WimImageInfo] {
        guard let res = try? runTool(wimlibPath, ["info", path]), res.status == 0 else {
            uprintf("WARNING: could not read WIM information from \(path)")
            return []
        }
        var out: [WimImageInfo] = []; var cur: WimImageInfo?
        for line in res.output.components(separatedBy: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "Index": if let c = cur { out.append(c) }; cur = WimImageInfo(index: Int(parts[1]) ?? 0)
            case "Name": cur?.name = parts[1]
            case "Architecture": cur?.arch = parts[1]
            case "Build": cur?.build = Int(parts[1]) ?? 0
            case "Major Version": cur?.major = Int(parts[1]) ?? 0
            case "Default Language": cur?.lang = parts[1]
            default: break
            }
        }
        if let c = cur { out.append(c) }
        return out
    }
}
