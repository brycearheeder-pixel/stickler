// Stickler (Rufus for Mac) — device enumeration (port of the "only show removable media" rules of Rufus' dev.c).
import Foundation

struct USBDrive: Identifiable, Hashable {
    let id: String            // BSD name, e.g. "disk4"
    let name: String          // media name, e.g. "SanDisk Ultra"
    let size: Int64
    let isDiskImage: Bool
    let busProtocol: String
    let removable: Bool
    let volumeNames: [String]
    var readOnly = false
    var label: String {
        let vol = volumeNames.first.map { "\($0) — " } ?? ""
        return "\(vol)\(name) (\(id)) [\(sizeString(size))]\(readOnly ? " — READ-ONLY" : "")"
    }
}

enum Drives {
    /// Lists external drives that Rufus would show.
    /// - includeHardDrives: like Rufus' "List USB Hard Drives" (otherwise big, non-removable USB disks are hidden).
    /// - includeDiskImages: test mode only (virtual disks made with hdiutil).
    static let readOnlyHelp = "This USB drive is write-protected (read-only), so nothing can be written to it.\n\nMost USB sticks have no lock switch: when a stick (SanDisk ones especially) detects that its memory is wearing out, it locks itself read-only for good to protect your data. It can't be unlocked, on a Mac or on a PC.\n\nPlease use another USB drive of 8 GB or more."
    static let goneHelp = "The USB drive disconnected while Stickler was working, so nothing usable was written.\n\nPlug it in firmly (straight into the Mac, not through a hub) and try again. If it keeps disconnecting, the stick is probably failing: use another USB drive of 8 GB or more."

    static func list(includeHardDrives: Bool = false, includeDiskImages: Bool = false, excluding excludedDisk: String? = nil) -> [USBDrive] {
        guard let p = plistTool(DISKUTIL, ["list", "-plist", "external"]),
              let disks = p["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
        var out: [USBDrive] = []
        for d in disks {
            guard let id = d["DeviceIdentifier"] as? String, let info = plistTool(DISKUTIL, ["info", "-plist", id]) else { continue }
            let isInternal = info["Internal"] as? Bool ?? true
            let proto = info["BusProtocol"] as? String ?? ""
            let virtual = (info["VirtualOrPhysical"] as? String ?? "") == "Virtual"
            let isImage = proto == "Disk Image"
            if isInternal && !isImage { continue }                   // never internal disks
            if virtual && !(isImage && includeDiskImages) { continue } // APFS containers, ISO mounts, etc.
            if isImage && !includeDiskImages { continue }
            if (info["WholeDisk"] as? Bool ?? false) == false { continue }
            if id == excludedDisk { continue }
            if let mp = info["MountPoint"] as? String, mp == "/" { continue }
            let size = (info["TotalSize"] as? Int64) ?? Int64((info["TotalSize"] as? Int) ?? 0)
            if size <= 0 { continue }                              // empty card reader
            let removable = (info["Removable"] as? Bool ?? false) || (info["RemovableMedia"] as? Bool ?? false)
            if !includeHardDrives && !isImage && !removable && size > 256_000_000_000 { continue }
            // Read-only media stays in the list (marked), so a write-protected or worn-out stick gets a clear explanation
            let readOnly = (info["WritableMedia"] as? Bool) == false
            var vols: [String] = []
            for part in (d["Partitions"] as? [[String: Any]] ?? []) + (d["APFSVolumes"] as? [[String: Any]] ?? []) {
                if let v = part["VolumeName"] as? String, !v.isEmpty, v != "EFI" { vols.append(v) }
            }
            let name = (info["MediaName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (info["IORegistryEntryName"] as? String ?? "USB drive")
            out.append(USBDrive(id: id, name: name.trimmingCharacters(in: .whitespaces), size: size, isDiskImage: isImage,
                                busProtocol: proto, removable: removable, volumeNames: vols, readOnly: readOnly))
        }
        return out
    }

    /// Whole-disk BSD name that holds a file (so the ISO's own drive can never be picked).
    static func wholeDisk(of path: String) -> String? {
        var st = statfs()
        guard statfs(path, &st) == 0 else { return nil }
        let from = withUnsafePointer(to: &st.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        guard from.hasPrefix("/dev/") else { return nil }
        guard let info = plistTool(DISKUTIL, ["info", "-plist", from]) else { return nil }
        // APFS volumes live in a synthesized container: follow it back to the physical store
        if let store = (info["APFSPhysicalStores"] as? [[String: Any]])?.first?["APFSPhysicalStore"] as? String,
           let sinfo = plistTool(DISKUTIL, ["info", "-plist", store]) { return sinfo["ParentWholeDisk"] as? String }
        return info["ParentWholeDisk"] as? String
    }
}
