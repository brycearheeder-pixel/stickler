// Stickler (Rufus for Mac) — entry point. With no arguments it opens the app window; the flags below are for testing and for
// the administrator helper used by DD mode.
import Foundation
import AppKit

let args = CommandLine.arguments
func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

if args.count >= 6 && args[1] == "--dd-write" {
    exit(Writer.ddHelper(src: args[2], disk: args[3], progress: args[4], verify: args[5] == "1"))
}

if args.contains("--cli") {
    Log.shared.echo = true
    let images = args.contains("--allow-disk-images")
    if args.contains("--list") {
        for d in Drives.list(includeHardDrives: args.contains("--hdd"), includeDiskImages: images) { print(d.id, "|", d.label, "|", d.busProtocol) }
        exit(0)
    }
    guard let img = arg("--image") else { print("usage: --cli --image X.iso [--xml | --device diskN --yes] [--scheme GPT|MBR] [--label L] [--no-verify] [--wue default|none|all]"); exit(2) }
    var scanned: ImageReport?
    do {
        let r = try ImageReport.scan(URL(fileURLWithPath: img))
        scanned = r
        var o = WUEOptions()
        switch arg("--wue") ?? "default" {
        case "none": o = WUEOptions(bypassHardware: false, noOnlineAccount: false)
        case "all": o.setUser = true; o.username = arg("--user") ?? "User"; o.duplicateLocale = true; o.noDataCollection = true; o.disableBitlocker = true; o.qol = true
        default: break
        }
        if !r.isWin11 { o.bypassHardware = false }
        if r.build < 22500 { o.noOnlineAccount = false }
        if args.contains("--xml") { print(Unattend.create(arch: r.unattendArch, o: o, imageLanguage: r.language)); r.unmount(); exit(0) }
        guard let dev = arg("--device") else { print("missing --device"); r.unmount(); exit(2) }
        let isoDisk = Drives.wholeDisk(of: img)
        guard let drive = Drives.list(includeHardDrives: true, includeDiskImages: images, excluding: isoDisk).first(where: { $0.id == dev }) else {
            print("Device \(dev) is not an allowed target (external USB drives only)"); r.unmount(); exit(3)
        }
        guard args.contains("--yes") else { print("Refusing to erase \(drive.label) without --yes"); r.unmount(); exit(4) }
        let w = Writer()
        var lastPct = -1
        w.onProgress = { p, s in let pct = Int(p * 100); if pct != lastPct { lastPct = pct; print(String(format: "%3d%%  %@", pct, s)); fflush(stdout) } }
        if r.isWindows {
            let res = try w.writeWindows(drive: drive, image: r, scheme: Scheme(rawValue: arg("--scheme") ?? "GPT") ?? .gpt,
                                         label: Writer.fatLabel(arg("--label") ?? r.volumeLabel), wue: o.any ? o : nil, verify: !args.contains("--no-verify"))
            res.summary.forEach { print("✔︎", $0) }
        } else {
            try w.writeDD(drive: drive, image: r, verify: !args.contains("--no-verify"))
        }
        r.unmount()
        print("OK")
        exit(0)
    } catch {
        scanned?.unmount()
        print("ERROR:", error.localizedDescription); exit(1)
    }
}

if let out = arg("--snapshot") {
    Snapshot.render(to: out, demo: arg("--demo") ?? "main")
    exit(0)
}

RufusApp.main()
