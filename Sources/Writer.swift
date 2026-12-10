// Stickler (Rufus for Mac) — writing the drive.
// Windows ISOs follow Rufus' FAT32 path: one FAT32 partition, every ISO file copied, a >4 GB install.wim split into
// 4094 MB .swm parts (Rufus iso.c / WimSplitFile), then ApplyWindowsCustomization() (wue.c), then a full read-back check.
import Foundation
import AppKit

enum Scheme: String, CaseIterable, Identifiable { case gpt = "GPT", mbr = "MBR"; var id: String { rawValue } }

final class Writer {
    var onProgress: ((Double, String) -> Void)?
    private(set) var cancelled = false
    private var current: Process?
    private var done: Double = 0, total: Double = 1
    private var lastReport = Date.distantPast

    func cancel() { cancelled = true; current?.terminate() }
    private func check() throws { if cancelled { throw RufusError("Cancelled. The USB drive is incomplete: run START again before using it.") } }

    private func status(_ s: String) { uprintf(s); onProgress?(min(done / total, 1), s) }
    private func advance(_ units: Double, _ s: String, force: Bool = false) {
        done += units
        if force || Date().timeIntervalSince(lastReport) > 0.15 { lastReport = Date(); onProgress?(min(done / total, 1), s) }
    }

    @discardableResult
    private func tool(_ exe: String, _ args: [String], _ what: String, onLine: ((String) -> Void)? = nil) throws -> String {
        try check()
        let r = try runTool(exe, args, onOutput: onLine, process: { self.current = $0 })
        current = nil
        try check()
        guard r.status == 0 else {
            uprintf("ERROR: \(what) failed (exit \(r.status)): \((exe as NSString).lastPathComponent) \(args.joined(separator: " "))")
            for l in r.output.components(separatedBy: .newlines) where !l.isEmpty { uprintf("  > \(l)") }
            throw RufusError("\(what) failed:\n\(r.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))")
        }
        return r.output
    }

    /// FAT32 volume label, same rules as Rufus' ToValidLabel for FAT: upper case, 11 characters, no special characters.
    static func fatLabel(_ s: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        var l = String(s.uppercased().map { allowed.contains($0) ? $0 : "_" }.prefix(11))
        while l.hasSuffix("_") { l.removeLast() }
        return l.isEmpty ? "WINSTALL" : l
    }

    // MARK: - Partitioning

    /// Erases the disk with one FAT32 data partition (GPT also gets the small EFI partition macOS always creates).
    /// Returns (partition BSD name, mount point).
    private func format(_ drive: USBDrive, scheme: Scheme, label: String, fs: String = "FAT32") throws -> (String, String) {
        status("Formatting \(drive.id) as \(fs) (\(scheme.rawValue))...")
        try release(drive)
        try tool(DISKUTIL, ["eraseDisk", fs, label, scheme == .gpt ? "GPT" : "MBR", "/dev/\(drive.id)"], "Formatting the drive") { uprintf("  \($0)") }
        func partitions() -> [[String: Any]] {
            (plistTool(DISKUTIL, ["list", "-plist", drive.id])?["AllDisksAndPartitions"] as? [[String: Any]])?.first?["Partitions"] as? [[String: Any]] ?? []
        }
        if scheme == .gpt {
            // macOS always adds an EFI System Partition on GPT. Rufus deliberately never leaves a real ESP on install media:
            // "lest the Microsoft Windows installer errors out at 'Copying Windows Files' because it just can't handle
            // 2 ESPs on one system" (Rufus drive.c). So remove it, leaving one Microsoft Basic Data partition like Rufus.
            for p in partitions() where (p["Content"] as? String) == "EFI" {
                if let esp = p["DeviceIdentifier"] as? String {
                    uprintf("Removing the EFI System Partition macOS added (\(esp)), as Rufus does not use one")
                    try tool(DISKUTIL, ["eraseVolume", "free", "none", esp], "Removing the extra EFI partition")
                }
            }
        }
        let parts = partitions()
        guard parts.count == 1, let part = parts[0]["DeviceIdentifier"] as? String else {
            throw RufusError("Unexpected partition layout on \(drive.id) (\(parts.count) partitions). Nothing was copied; please try again.")
        }
        let content = parts[0]["Content"] as? String ?? ""
        uprintf("Partition layout: 1 partition, \(content)")
        if fs == "FAT32" && !(content == "Microsoft Basic Data" || content.contains("FAT")) {
            throw RufusError("Unexpected partition type '\(content)' on \(drive.id)")
        }
        let mp = try mount(part)
        uprintf("Partition \(part) mounted at \(mp)")
        return (part, mp)
    }

    /// Makes sure the chosen drive is still plugged in, then gets macOS to let go of it (Rufus does the same on Windows:
    /// retry, then force). If something keeps a file open on it, say which app.
    private func release(_ drive: USBDrive) throws {
        try check()
        guard let info = plistTool(DISKUTIL, ["info", "-plist", drive.id]),
              ((info["TotalSize"] as? Int64) ?? Int64((info["TotalSize"] as? Int) ?? 0)) == drive.size else {
            throw RufusError("The USB drive '\(drive.name)' is not connected any more (it may have been unplugged, ejected, or swapped for another one).\n\nPlug it back in, choose it again under Device, and press START.")
        }
        if (info["WritableMedia"] as? Bool) == false { uprintf("The drive reports read-only media"); throw RufusError(Drives.readOnlyHelp) }
        let parts = ((plistTool(DISKUTIL, ["list", "-plist", drive.id])?["AllDisksAndPartitions"] as? [[String: Any]])?.first?["Partitions"] as? [[String: Any]]) ?? []
        let mounts = parts.compactMap { $0["MountPoint"] as? String }.filter { !$0.isEmpty }
        var last = ""
        let deadline = Date().addingTimeInterval(120)
        var attempt = 0
        while true {
            try check()
            attempt += 1
            let r = try runTool(DISKUTIL, attempt == 1 ? ["unmountDisk", "/dev/\(drive.id)"] : ["unmountDisk", "force", "/dev/\(drive.id)"])
            if r.status == 0 { uprintf("Unmounted \(drive.id)\(attempt > 1 ? " (attempt \(attempt))" : "")"); return }
            last = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if attempt == 1 || attempt % 5 == 0 { uprintf("Unmount attempt \(attempt) failed: \(last)") }
            if Date() > deadline { break }
            // A failing stick often drops off the bus or flips to read-only while we wait
            guard let now = plistTool(DISKUTIL, ["info", "-plist", drive.id]) else { uprintf("The drive disconnected"); throw RufusError(Drives.goneHelp) }
            if (now["WritableMedia"] as? Bool) == false { uprintf("The drive switched to read-only"); throw RufusError(Drives.readOnlyHelp) }
            // storagekitd (Disk Utility's service) blocks unmounting while Disk Utility is open, or while macOS is still
            // checking a stick that was just plugged in (common for FAT sticks pulled from a PC without ejecting).
            let du = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.DiskUtility").isEmpty
            let left = Int(deadline.timeIntervalSinceNow)
            onProgress?(0, du ? "Quit Disk Utility to continue (\(left)s)..." : "Waiting for macOS to finish with the USB drive (\(left)s)...")
            for p in parts { if let id = p["DeviceIdentifier"] as? String { _ = try? runTool(DISKUTIL, ["unmount", "force", id]) } }
            Thread.sleep(forTimeInterval: 2)
        }
        // Who is holding it?
        var users = Set<String>()
        for mp in mounts {
            if let r = try? runTool("/usr/sbin/lsof", ["-Fc", mp]) {
                for l in r.output.components(separatedBy: "\n") where l.hasPrefix("c") { users.insert(String(l.dropFirst())) }
            }
        }
        if !users.isEmpty { uprintf("Files on the drive are open in: \(users.sorted().joined(separator: ", "))") }
        throw RufusError("macOS would not release the USB drive, so nothing was written.\n\n" +
            (users.isEmpty ? "" : "These apps have files open on it: \(users.sorted().joined(separator: ", ")). Quit them first.\n\n") +
            (last.contains("storagekitd") ? "macOS's disk service (storagekitd) kept the drive busy for over 2 minutes. Quit Disk Utility if it's open, wait a minute, then press START again. If it still fails, eject the drive in Finder, unplug it, plug it back in and try again.\n\n" :
             "Close any Finder window showing the drive, then press START again. If it still fails, unplug the drive, plug it back in, and try again.\n\n") + "(diskutil: \(last))")
    }

    private func mount(_ part: String) throws -> String {
        for attempt in 0..<10 {
            if let i = plistTool(DISKUTIL, ["info", "-plist", part]), let mp = i["MountPoint"] as? String, !mp.isEmpty { return mp }
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
            _ = try? runTool(DISKUTIL, ["mount", part])
        }
        throw RufusError("macOS did not mount the USB partition \(part). Unplug the drive, plug it back in and try again.")
    }

    // MARK: - Windows installation media

    struct Result { var summary: [String] = [] }

    func writeWindows(drive: USBDrive, image r: ImageReport, scheme: Scheme, label: String, wue: WUEOptions?, verify: Bool) throws -> Result {
        cancelled = false; done = 0
        guard let iso = r.mountPoint, let installRel = r.installRel else { throw RufusError("The image is not mounted.") }
        if !r.otherBigFiles.isEmpty {
            throw RufusError("This ISO image contains a file larger than 4 GB, which is more than the maximum size allowed for a FAT or FAT32 file system:\n" + r.otherBigFiles.joined(separator: "\n"))
        }
        let need = r.totalBytes + 64 * 1024 * 1024
        guard drive.size > need else { throw RufusError("The drive is too small: this image needs at least \(sizeString(need)).") }
        let split = r.installIsSplitNeeded
        let copyBytes = Double(r.totalBytes - (split ? r.installSize : 0))
        total = 1 + copyBytes + (split ? Double(r.installSize) : 0) + (verify ? Double(r.totalBytes) : 0) + Double(r.totalBytes) * 0.02

        var res = Result()
        uprintf("Drive: \(drive.label)\nImage: \(r.url.path) — \(r.windowsName)\nScheme: \(scheme.rawValue) · FAT32 · label '\(label)'")
        var (part, usb) = try format(drive, scheme: scheme, label: label)
        advance(Double(r.totalBytes) * 0.01, "Formatted", force: true)
        FileManager.default.createFile(atPath: usb + "/.metadata_never_index", contents: nil)   // keep Spotlight off the stick

        // 1. Copy every file (except a >4 GB install.wim, which gets split below)
        status("Copying ISO files...")
        let fm = FileManager.default
        guard let en = fm.enumerator(at: URL(fileURLWithPath: iso), includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else { throw RufusError("Could not read the ISO") }
        var copied: [String] = []
        for case let f as URL in en {
            try check()
            let rel = String(f.path.dropFirst(iso.count + 1))
            let isDir = (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { try fm.createDirectory(atPath: usb + "/" + rel, withIntermediateDirectories: true); continue }
            if split && rel == installRel { uprintf("Will split '\(rel)' (\(sizeString(r.installSize))) into 4094 MB parts"); continue }
            try copyFile(f.path, usb + "/" + rel, label: rel)
            copied.append(rel)
        }
        uprintf("Copied \(copied.count) files")

        // 2. Split install.wim → install.swm, install2.swm, ... (Rufus: wimlib_split, 4094 MB parts)
        if split {
            let srcWim = iso + "/" + installRel
            let dst = usb + "/" + (installRel as NSString).deletingPathExtension + ".swm"
            status("Splitting \(installRel) (\(sizeString(r.installSize)))...")
            let startDone = done
            let dir = (dst as NSString).deletingLastPathComponent
            let watcher = DispatchSource.makeTimerSource(queue: .global())
            watcher.schedule(deadline: .now(), repeating: 0.5)
            watcher.setEventHandler { [weak self] in
                guard let self = self else { return }
                let written = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.lowercased().hasPrefix("install") && $0.lowercased().hasSuffix(".swm") }
                    .reduce(Int64(0)) { $0 + (((try? fm.attributesOfItem(atPath: dir + "/" + $1))?[.size] as? NSNumber)?.int64Value ?? 0) }
                self.done = startDone + Double(min(written, r.installSize))
                self.onProgress?(min(self.done / self.total, 1), "Splitting \(installRel): \(sizeString(written)) of \(sizeString(r.installSize))")
            }
            watcher.resume()
            defer { watcher.cancel() }
            try tool(wimlibPath, ["split", srcWim, dst, "4094"], "Splitting install.wim")
            watcher.cancel()
            done = startDone + Double(r.installSize)
            let parts = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.lowercased().hasSuffix(".swm") }.sorted()
            uprintf("Created \(parts.joined(separator: ", "))")
            res.summary.append("install.wim split into \(parts.count) parts (\(parts.joined(separator: ", ")))")
        }

        // 3. Windows User Experience (port of ApplyWindowsCustomization)
        var unattendXML: String?
        var replaced: [String: String] = [:]   // usb rel path → expected source (for verification)
        if let o = wue, o.any {
            status("Applying Windows customization...")
            let xml = Unattend.create(arch: r.unattendArch, o: o, imageLanguage: r.language)
            unattendXML = xml
            let tmp = NSTemporaryDirectory() + "stickler-unattend-\(getpid()).xml"
            try xml.write(toFile: tmp, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(atPath: tmp) }
            if o.winPE {
                // appraiserres.dll → .bak + empty placeholder (allows in-place upgrades without TPM/SB)
                let appr = r.appraiserRel ?? "sources/appraiserres.dll"
                let bak = (appr as NSString).deletingPathExtension + ".bak"
                if fm.fileExists(atPath: usb + "/" + appr) {
                    try? fm.removeItem(atPath: usb + "/" + bak)
                    try fm.moveItem(atPath: usb + "/" + appr, toPath: usb + "/" + bak)
                    uprintf("Renamed '\(appr)' → '\(bak)'")
                }
                fm.createFile(atPath: usb + "/" + appr, contents: Data())
                uprintf("Created '\(appr)' placeholder")
                // 24H2+: Rufus' setup.exe wrapper for in-place upgrades (original renamed to setup.dll)
                if r.build >= 26000, let setup = r.setupExeRel, let d = fm.contents(atPath: usb + "/" + setup) {
                    let m = peMachine(d)
                    if let wrapper = resourcePath(m == 0xAA64 ? "setup_arm64.exe" : "setup_x64.exe"), m == 0x8664 || m == 0xAA64 {
                        let dll = (setup as NSString).deletingPathExtension + ".dll"
                        try fm.moveItem(atPath: usb + "/" + setup, toPath: usb + "/" + dll)
                        try copyFile(wrapper, usb + "/" + setup, label: setup, count: false)   // plain copy: no Mac metadata files
                        replaced[dll] = setup; replaced[setup] = wrapper
                        uprintf("Renamed '\(setup)' → '\(dll)' and added Rufus' setup.exe bypass wrapper")
                    } else { uprintf("WARNING: Unsupported arch 0x\(String(m, radix: 16)) -- in-place upgrade wrapper will not be added") }
                }
                // The answer file goes into boot.wim as \Autounattend.xml (Setup is image 2 of boot.wim)
                guard let bootRel = r.bootWimRel else { throw RufusError("sources/boot.wim is missing") }
                var idx = 2
                if r.bootWimImages < 2 {
                    uprintf("WARNING: This image appears to be an UNOFFICIAL Windows ISO! Using boot.wim image 1.")
                    idx = 1
                }
                uprintf("Updating '\(bootRel)[\(idx)]'...")
                try tool(wimlibPath, ["update", usb + "/" + bootRel, String(idx), "--command=add \(tmp) /Autounattend.xml"], "Adding Autounattend.xml to boot.wim")
                uprintf("Added 'Autounattend.xml' to '\(bootRel)'")
                res.summary.append("Windows 11 checks removed (TPM, Secure Boot, RAM) via Autounattend.xml in boot.wim")
            } else {
                // No windowsPE pass: Setup only carries the file over from $OEM$ (Rufus issue #1981)
                let dir = usb + "/sources/$OEM$/$$/Panther"
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try copyFile(tmp, dir + "/unattend.xml", label: "unattend.xml", count: false)
                uprintf("Created 'sources/$OEM$/$$/Panther/unattend.xml'")
            }
            advance(Double(r.totalBytes) * 0.01, "Customization applied", force: true)
        }

        // 4. Flush and check
        sync()
        if verify {
            status("Checking the USB drive (reading everything back)...")
            try tool(DISKUTIL, ["unmount", part], "Unmounting for the check")      // drops macOS' cache, so we read the real stick
            try tool(DISKUTIL, ["verifyVolume", part], "File system check") { uprintf("  \($0)") }
            usb = try mount(part)
            var bad: [String] = []
            for rel in copied {
                try check()
                let winPEApplied = unattendXML != nil && wue?.winPE == true
                let modified = (winPEApplied && (rel == r.bootWimRel || rel == r.appraiserRel)) || replaced[rel] != nil
                if modified { advance(Double(fileSize(iso + "/" + rel)), "Checking"); continue }
                if !(try sameContents(iso + "/" + rel, usb + "/" + rel)) { bad.append(rel) }
            }
            // modified files: compare with what they should be
            if let appr = r.appraiserRel, wue?.winPE == true {
                let bak = (appr as NSString).deletingPathExtension + ".bak"
                if fileSize(usb + "/" + appr) != 0 { bad.append(appr + " (should be empty)") }
                if !(try sameContents(iso + "/" + appr, usb + "/" + bak, count: false)) { bad.append(bak) }
            }
            for (usbRel, src) in replaced {
                let srcPath = src.hasPrefix("/") ? src : iso + "/" + src
                if !(try sameContents(srcPath, usb + "/" + usbRel, count: false)) { bad.append(usbRel) }
            }
            if let b = r.bootWimRel {
                status("Checking boot.wim...")
                try tool(wimlibPath, ["verify", usb + "/" + b], "boot.wim check")
                if let xml = unattendXML, wue?.winPE == true {
                    let out = NSTemporaryDirectory() + "stickler-check-\(getpid())"
                    try? fm.removeItem(atPath: out)
                    try tool(wimlibPath, ["extract", usb + "/" + b, r.bootWimImages < 2 ? "1" : "2", "/Autounattend.xml", "--dest-dir=\(out)", "--no-acls"], "Reading Autounattend.xml back")
                    let back = (try? String(contentsOfFile: out + "/Autounattend.xml", encoding: .utf8)) ?? ""
                    try? fm.removeItem(atPath: out)
                    if back != xml { bad.append(b + " (Autounattend.xml)") } else { uprintf("Autounattend.xml inside boot.wim matches") }
                }
            }
            if split {
                status("Checking the split install image (every file in it)...")
                let first = usb + "/" + (installRel as NSString).deletingPathExtension + ".swm"
                let glob = usb + "/" + (installRel as NSString).deletingPathExtension + "*.swm"
                let startDone = done
                try tool(wimlibPath, ["verify", first, "--ref=\(glob)"], "Install image check") { line in
                    if let m = line.range(of: #"\((\d+)%\)"#, options: .regularExpression),
                       let pct = Double(line[m].dropFirst().dropLast(2)) {
                        self.done = startDone + Double(r.installSize) * pct / 100
                        self.advance(0, "Checking install image: \(Int(pct))%")
                    }
                }
                done = startDone + Double(r.installSize)
                let n = Image_wimCount(first, ref: glob)
                if n != r.editions.count { bad.append("install.swm (\(n) of \(r.editions.count) editions)") }
                else { uprintf("Split install image OK: \(n) editions, all data checksums verified") }
            }
            if !bad.isEmpty { throw RufusError("The USB check found \(bad.count) problem(s) — the drive may be faulty:\n" + bad.prefix(10).joined(separator: "\n")) }
            uprintf("USB check passed: every file matches the ISO")
            res.summary.append("Checked: every file read back from the USB and matched the ISO")
        }

        // Leave nothing Mac-specific on the stick
        if let m = try? mount(part) {
            try? fm.removeItem(atPath: m + "/.metadata_never_index")
            if let en2 = fm.enumerator(atPath: m) {
                for case let rel as String in en2 where (rel as NSString).lastPathComponent.hasPrefix("._") { try? fm.removeItem(atPath: m + "/" + rel) }
            }
            for junk in [".fseventsd", ".Spotlight-V100", ".Trashes", ".DS_Store"] { try? fm.removeItem(atPath: m + "/" + junk) }
        }
        status("Ejecting...")
        sync()
        _ = try? runTool(DISKUTIL, ["eject", "/dev/\(drive.id)"])
        done = total
        onProgress?(1, "READY")
        uprintf("Finished.")
        _ = part
        return res
    }

    private func fileSize(_ p: String) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0 }

    /// Chunked copy with progress; bypasses the file cache on the stick so progress follows the real write speed.
    private func copyFile(_ src: String, _ dst: String, label: String, count: Bool = true) throws {
        let ifd = open(src, O_RDONLY); guard ifd >= 0 else { throw RufusError("Cannot read \(label)") }
        defer { close(ifd) }
        let ofd = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0o644); guard ofd >= 0 else { throw RufusError("Cannot create \(label) on the USB (\(String(cString: strerror(errno))))") }
        _ = fcntl(ofd, F_NOCACHE, 1)
        let size = 8 * 1024 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buf.deallocate() }
        while true {
            try check()
            let n = read(ifd, buf, size)
            if n < 0 { close(ofd); throw RufusError("Read error on \(label)") }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = write(ofd, buf + off, n - off)
                if w <= 0 { let e = String(cString: strerror(errno)); close(ofd); throw RufusError("Write error on \(label): \(e). The USB drive may be faulty or was unplugged.") }
                off += w
            }
            if count { advance(Double(n), "Copying: \(label)") }
        }
        if fsync(ofd) != 0 { close(ofd); throw RufusError("Could not flush \(label) to the USB") }
        close(ofd)
    }

    /// Byte-for-byte compare (counts towards the progress bar unless count == false).
    private func sameContents(_ a: String, _ b: String, count: Bool = true) throws -> Bool {
        guard fileSize(a) == fileSize(b) else { return false }
        let fa = open(a, O_RDONLY), fb = open(b, O_RDONLY)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return false }
        _ = fcntl(fb, F_NOCACHE, 1)
        let size = 8 * 1024 * 1024
        let ba = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096), bb = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { ba.deallocate(); bb.deallocate() }
        while true {
            try check()
            let na = read(fa, ba, size)
            var got = 0
            while got < na { let r = read(fb, bb + got, na - got); if r <= 0 { break }; got += r }
            if na < 0 || got != na { return false }
            if na == 0 { return true }
            if memcmp(ba, bb, na) != 0 { return false }
            if count { advance(Double(na), "Checking: \((b as NSString).lastPathComponent)") }
        }
    }

    private func peMachine(_ d: Data) -> UInt16 {
        guard d.count > 0x40 else { return 0 }
        let off = Int(d[0x3C]) | Int(d[0x3D]) << 8 | Int(d[0x3E]) << 16 | Int(d[0x3F]) << 24
        guard off + 6 < d.count, d[off] == 0x50, d[off + 1] == 0x45 else { return 0 }
        return UInt16(d[off + 4]) | UInt16(d[off + 5]) << 8
    }

    // MARK: - Non-bootable format

    func formatOnly(drive: USBDrive, scheme: Scheme, label: String, fs: String) throws {
        cancelled = false; done = 0; total = 1
        let (_, mp) = try format(drive, scheme: scheme, label: label, fs: fs)
        uprintf("Formatted \(drive.id) as \(fs), mounted at \(mp)")
        onProgress?(1, "READY")
    }

    // MARK: - DD image mode (Linux ISOs, .img) — needs administrator rights for raw disk access

    func writeDD(drive: USBDrive, image r: ImageReport, verify: Bool) throws {
        cancelled = false
        let prog = NSTemporaryDirectory() + "stickler-dd-\(getpid()).progress"
        FileManager.default.createFile(atPath: prog, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: prog) }
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let cmd = [exe, "--dd-write", r.url.path, drive.id, prog, verify ? "1" : "0"].map(q).joined(separator: " ")
        let admin = ProcessInfo.processInfo.environment["STICKLER_DD_NO_ADMIN"] == "1" ? "" : " with administrator privileges"   // test switch (disk images only)
        let script = "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" + admin
        status("Writing \(r.url.lastPathComponent) to \(drive.id) in DD mode (macOS will ask for your password)...")
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now(), repeating: 0.4)
        timer.setEventHandler { [weak self] in
            guard let s = try? String(contentsOfFile: prog, encoding: .utf8), let last = s.split(separator: "\n").last else { return }
            let p = last.split(separator: " ")
            if p.count >= 3, let a = Double(p[1]), let b = Double(p[2]), b > 0 { self?.onProgress?(a / b, "\(p[0] == "V" ? "Checking" : "Writing"): \(sizeString(Int64(a))) of \(sizeString(Int64(b)))") }
        }
        timer.resume()
        defer { timer.cancel() }
        let res = try runTool("/usr/bin/osascript", ["-e", script], process: { self.current = $0 })
        current = nil
        let log = (try? String(contentsOfFile: prog, encoding: .utf8)) ?? ""
        if let err = log.split(separator: "\n").first(where: { $0.hasPrefix("ERROR ") }) { throw RufusError(String(err.dropFirst(6))) }
        guard res.status == 0 else { throw RufusError(res.output.contains("-128") ? "Cancelled (no administrator password given)." : "Writing failed: \(res.output)") }
        guard log.contains("DONE") else { throw RufusError("Writing did not finish.") }
        _ = try? runTool(DISKUTIL, ["eject", "/dev/\(drive.id)"])
        onProgress?(1, "READY")
        uprintf("DD image written\(verify ? " and checked" : "").")
    }

    /// Runs as root (via the --dd-write flag). Writes progress lines "W done total" / "V done total", then "DONE".
    static func ddHelper(src: String, disk: String, progress: String, verify: Bool) -> Int32 {
        let out = FileHandle(forWritingAtPath: progress)
        func say(_ s: String) { out?.write((s + "\n").data(using: .utf8)!) }
        func fail(_ s: String) -> Int32 { say("ERROR " + s); return 1 }
        guard disk.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil else { return fail("Bad disk name") }
        _ = try? runTool(DISKUTIL, ["unmountDisk", "force", "/dev/\(disk)"])
        let ifd = open(src, O_RDONLY); guard ifd >= 0 else { return fail("Cannot read the image") }
        defer { close(ifd) }
        var st = stat(); fstat(ifd, &st); let total = Int64(st.st_size)
        let ofd = open("/dev/r\(disk)", O_RDWR); guard ofd >= 0 else { return fail("Cannot open /dev/r\(disk): \(String(cString: strerror(errno)))") }
        defer { close(ofd) }
        let size = 4 * 1024 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096), cmp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buf.deallocate(); cmp.deallocate() }
        var doneB: Int64 = 0, last = Date.distantPast
        while true {
            var n = read(ifd, buf, size)
            if n < 0 { return fail("Read error") }
            if n == 0 { break }
            let real = n
            if n % 512 != 0 { memset(buf + n, 0, 512 - n % 512); n += 512 - n % 512 }   // raw devices need whole sectors
            if write(ofd, buf, n) != n { return fail("Write error: \(String(cString: strerror(errno))). The drive may be faulty or was unplugged.") }
            doneB += Int64(real)
            if Date().timeIntervalSince(last) > 0.3 { last = Date(); say("W \(doneB) \(total)") }
        }
        fsync(ofd)
        if verify {
            lseek(ifd, 0, SEEK_SET); lseek(ofd, 0, SEEK_SET); doneB = 0
            while true {
                var n = read(ifd, buf, size)
                if n <= 0 { break }
                let real = n
                if n % 512 != 0 { memset(buf + n, 0, 512 - n % 512); n += 512 - n % 512 }
                if read(ofd, cmp, n) != n || memcmp(buf, cmp, n) != 0 { return fail("The check found a difference at \(doneB) bytes — the drive may be faulty.") }
                doneB += Int64(real)
                if Date().timeIntervalSince(last) > 0.3 { last = Date(); say("V \(doneB) \(total)") }
            }
        }
        say("DONE")
        return 0
    }
}

func Image_wimCount(_ path: String, ref: String) -> Int {
    // the first part of a split WIM holds the metadata of every image
    guard let r = try? runTool(wimlibPath, ["info", path]), r.status == 0 else { return 0 }
    return r.output.components(separatedBy: "\n").filter { $0.hasPrefix("Index:") }.count
}
