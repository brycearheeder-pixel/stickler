// Stickler (Rufus for Mac) — the window (laid out like Rufus 4: Drive Properties / Format Options / Status).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum BootType: String, CaseIterable, Identifiable { case image = "Disk or ISO image (Please select)", nonBootable = "Non bootable"; var id: String { rawValue } }

final class Model: ObservableObject {
    @Published var drives: [USBDrive] = []
    @Published var driveID: String?
    @Published var listHardDrives = false { didSet { refreshDrives() } }
    @Published var bootType: BootType = .image
    @Published var image: ImageReport?
    @Published var scanning = false
    @Published var scheme: Scheme = .gpt
    @Published var label = ""
    @Published var plainFS = "FAT32"
    @Published var verify = true
    @Published var wue = WUEOptions()
    @Published var progress: Double = 0
    @Published var statusText = "READY"
    @Published var busy = false
    @Published var showWUE = false
    @Published var showConfirm = false
    @Published var showLog = false
    @Published var alert: AlertItem?
    @Published var logText = ""
    let allowImages = ProcessInfo.processInfo.environment["STICKLER_TEST_DISK_IMAGES"] == "1" || CommandLine.arguments.contains("--allow-disk-images")
    private var writer: Writer?
    private var timer: Timer?

    struct AlertItem: Identifiable { let id = UUID(); let title: String; let message: String }

    static weak var current: Model?
    init() {
        Model.current = self
        Log.shared.onLine = { [weak self] l in DispatchQueue.main.async { self?.logText += l + "\n" } }
        uprintf("Stickler 1.0.1 — a macOS port of Rufus 4.16 — macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if let d = UserDefaults.standard.data(forKey: "wue"), let o = try? JSONDecoder().decode(WUEOptions.self, from: d) { wue = o }
        refreshDrives()
        timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in self?.refreshDrives() }
    }

    var drive: USBDrive? { drives.first { $0.id == driveID } }
    var isWindows: Bool { bootType == .image && image?.isWindows == true }
    var isDD: Bool { bootType == .image && image != nil && image?.isWindows == false }
    var targetSystem: String { isDD ? "BIOS or UEFI" : "UEFI (non CSM)" }
    var imageOption: String { isWindows ? "Standard Windows installation" : (isDD ? "DD Image mode" : "") }
    var canStart: Bool { !busy && !scanning && drive != nil && (bootType == .nonBootable || image != nil) }

    var frozen = false   // screenshots only
    func refreshDrives() {
        guard !busy, !frozen else { return }
        let hdd = listHardDrives, imgs = allowImages, imgPath = image?.url.path
        DispatchQueue.global().async {
            let exclude = imgPath.flatMap { Drives.wholeDisk(of: $0) }
            let list = Drives.list(includeHardDrives: hdd, includeDiskImages: imgs, excluding: exclude)
            DispatchQueue.main.async {
                guard !self.busy, !self.frozen else { return }
                if list.map(\.id) != self.drives.map(\.id) || list.map(\.label) != self.drives.map(\.label) {
                    self.drives = list
                    if self.driveID == nil || !list.contains(where: { $0.id == self.driveID }) { self.driveID = list.first?.id }
                    if self.bootType == .nonBootable && self.label.isEmpty { self.label = "USB" }
                }
            }
        }
    }

    func selectImage() {
        let p = NSOpenPanel()
        p.allowedContentTypes = ["iso", "img", "udf"].compactMap { UTType(filenameExtension: $0) }
        p.allowsOtherFileTypes = true
        p.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        p.message = "Select a Windows 11 ISO (or another bootable image)"
        guard p.runModal() == .OK, let url = p.url else { return }
        load(url)
    }

    func load(_ url: URL) {
        image?.unmount(); image = nil
        bootType = .image
        scanning = true; statusText = "Analysing image..."; progress = 0
        DispatchQueue.global().async {
            do {
                let r = try ImageReport.scan(url)
                DispatchQueue.main.async {
                    self.scanning = false
                    if !r.isWindows && !r.isHybrid {
                        r.unmount()
                        self.statusText = "READY"
                        self.alert = AlertItem(title: "Unsupported image", message: "'\(url.lastPathComponent)' is not a Windows installation ISO, and it can't be written in DD mode either (no ISOHybrid boot record). This Mac version supports Windows ISOs and DD images (most Linux ISOs, .img files).")
                        return
                    }
                    self.image = r
                    self.label = r.isWindows ? Writer.fatLabel(r.volumeLabel) : ""
                    self.scheme = .gpt
                    self.statusText = "READY"
                    self.refreshDrives()
                }
            } catch {
                DispatchQueue.main.async { self.scanning = false; self.statusText = "READY"; self.alert = AlertItem(title: "Unable to open the image", message: error.localizedDescription) }
            }
        }
    }

    func start() {
        guard let d = drive else { return }
        if d.readOnly { alert = AlertItem(title: "This USB drive is read-only", message: Drives.readOnlyHelp); return }
        if let img = image, bootType == .image, Drives.wholeDisk(of: img.url.path) == d.id {
            alert = AlertItem(title: "Unsupported image location", message: "You cannot use an image that is located on the target drive, since that drive is going to be completely erased.")
            return
        }
        if isWindows, let r = image, r.build >= 10240, !r.hasPantherUnattend { showWUE = true } else { showConfirm = true }
    }

    func wueAccepted() {
        if let d = try? JSONEncoder().encode(wue) { UserDefaults.standard.set(d, forKey: "wue") }
        showWUE = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.showConfirm = true }
    }

    func run() {
        guard let d = drive else { return }
        busy = true; progress = 0; statusText = "Starting..."
        let w = Writer(); writer = w
        w.onProgress = { [weak self] p, s in DispatchQueue.main.async { self?.progress = p; self?.statusText = s } }
        let img = image, boot = bootType, scheme = scheme, label = label, verify = verify, fs = plainFS
        var o = wue
        if let r = img { if !r.isWin11 { o.bypassHardware = false }; if r.build < 22500 { o.noOnlineAccount = false }; if r.build < 26200 { o.skuSiPolicy = false }; if !r.isWin11 { o.qol = false; o.disableBitlocker = false } }
        DispatchQueue.global(qos: .userInitiated).async {
            let started = Date()
            do {
                var summary: [String] = []
                if boot == .nonBootable {
                    try w.formatOnly(drive: d, scheme: scheme, label: label.isEmpty ? "USB" : label, fs: fs)
                } else if let r = img, r.isWindows {
                    summary = try w.writeWindows(drive: d, image: r, scheme: scheme, label: Writer.fatLabel(label), wue: o.any ? o : nil, verify: verify).summary
                } else if let r = img {
                    try w.writeDD(drive: d, image: r, verify: verify)
                }
                let mins = Int(Date().timeIntervalSince(started) / 60), secs = Int(Date().timeIntervalSince(started)) % 60
                DispatchQueue.main.async {
                    self.busy = false; self.progress = 1; self.statusText = "READY"
                    let what = img.map { $0.isWindows ? "Your \($0.windowsName.components(separatedBy: " (").first ?? "Windows") USB is ready" : "Image written" } ?? "Drive formatted"
                    var msg = summary.map { "• " + $0 }.joined(separator: "\n")
                    if img?.isWindows == true {
                        msg += "\n\nThe drive has been ejected, so you can unplug it.\n\nTo install: plug it into the PC, switch the PC on and press its boot-menu key straight away (usually F12, F11, F8, Esc or F9), then pick the entry that starts with \"UEFI:\" and your USB's name."
                        if o.noOnlineAccount { msg += "\n\nTo skip the Microsoft account, keep the PC off the internet (no network cable, don't join Wi-Fi) during setup." }
                    }
                    msg += "\n\nTook \(mins)m \(secs)s."
                    self.alert = AlertItem(title: what, message: msg)
                    self.refreshDrives()
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false; self.progress = 0; self.statusText = "FAILED"
                    uprintf("FAILED: \(error.localizedDescription)")
                    self.alert = AlertItem(title: "Error", message: error.localizedDescription + "\n\nThe full details are in the Log (the page icon next to START).")
                    self.refreshDrives()
                }
            }
        }
    }

    func cancel() { writer?.cancel(); statusText = "Cancelling..." }
}



// MARK: - Views

struct SectionHeader: View {
    let title: String
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 17, weight: .semibold))
            Rectangle().fill(Color.secondary.opacity(0.35)).frame(height: 1)
        }.padding(.top, 6)
    }
}

struct FieldLabel: View {
    let t: String
    var body: some View { Text(t).font(.system(size: 12)).foregroundColor(.primary.opacity(0.85)) }
}

struct ContentView: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(title: "Drive Properties")
            FieldLabel(t: "Device")
            HStack(spacing: 6) {
                Picker("", selection: $m.driveID) {
                    if m.drives.isEmpty { Text("No USB drive found — plug one in").tag(String?.none) }
                    ForEach(m.drives) { d in Text(d.label).tag(Optional(d.id)) }
                }.labelsHidden().disabled(m.busy)
                Button { m.refreshDrives() } label: { Image(systemName: "arrow.clockwise") }.disabled(m.busy).help("Refresh the list of drives")
            }
            FieldLabel(t: "Boot selection")
            HStack(spacing: 6) {
                Picker("", selection: Binding(get: { m.bootType }, set: { m.bootType = $0; if $0 == .nonBootable { m.label = "USB" } })) {
                    Text(m.image.map { $0.url.lastPathComponent } ?? BootType.image.rawValue).tag(BootType.image)
                    Text(BootType.nonBootable.rawValue).tag(BootType.nonBootable)
                }.labelsHidden().disabled(m.busy)
                Button("SELECT") { m.selectImage() }.disabled(m.busy || m.scanning || m.bootType == .nonBootable).frame(width: 80)
            }
            if m.bootType == .image && m.image != nil {
                FieldLabel(t: "Image option")
                Picker("", selection: .constant(0)) { Text(m.imageOption).tag(0) }.labelsHidden().disabled(true)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel(t: "Partition scheme")
                    Picker("", selection: $m.scheme) { ForEach(Scheme.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().disabled(m.busy || m.isDD)
                }
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel(t: "Target system")
                    Picker("", selection: .constant(0)) { Text(m.targetSystem).tag(0) }.labelsHidden().disabled(true)
                }
            }
            DisclosureGroup("Show advanced drive properties") {
                Toggle("List USB Hard Drives", isOn: $m.listHardDrives).disabled(m.busy)
                    .help("Also show large external disks that are not flash drives. Be careful which one you pick.")
            }.font(.system(size: 12))

            SectionHeader(title: "Format Options")
            FieldLabel(t: "Volume label")
            TextField("", text: $m.label).textFieldStyle(.roundedBorder).disabled(m.busy || m.isDD)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel(t: "File system")
                    if m.bootType == .nonBootable {
                        Picker("", selection: $m.plainFS) { Text("FAT32").tag("FAT32"); Text("exFAT").tag("ExFAT") }.labelsHidden().disabled(m.busy)
                    } else {
                        Picker("", selection: .constant(0)) { Text(m.isDD ? "(from image)" : "FAT32 (Default)").tag(0) }.labelsHidden().disabled(true)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel(t: "Cluster size")
                    Picker("", selection: .constant(0)) { Text("Default").tag(0) }.labelsHidden().disabled(true)
                }
            }
            if m.bootType == .image {
                Toggle("Check the USB after writing (reads every file back)", isOn: $m.verify).disabled(m.busy).font(.system(size: 12))
            }

            SectionHeader(title: "Status")
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .controlBackgroundColor))
                    RoundedRectangle(cornerRadius: 3).fill(m.statusText == "FAILED" ? Color.red.opacity(0.75) : Color(red: 0.02, green: 0.69, blue: 0.27))
                        .frame(width: max(0, min(1, m.progress)) * g.size.width)
                    RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.45), lineWidth: 1)
                    Text(m.statusText).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 8).frame(maxWidth: .infinity)
                }
            }.frame(height: 28)
            HStack {
                Button { m.showLog = true } label: { Image(systemName: "doc.text.magnifyingglass") }.help("Log")
                if let r = m.image, m.bootType == .image {
                    Text(r.isWindows ? "\(r.windowsName) · \(sizeString(r.totalBytes))" : "\(r.url.lastPathComponent) · \(sizeString(r.fileSize))")
                        .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                if m.busy {
                    Button("CANCEL") { m.cancel() }.frame(width: 90)
                } else {
                    Button("START") { m.start() }.keyboardShortcut(.defaultAction).disabled(!m.canStart).frame(width: 90)
                }
                Button("CLOSE") { NSApp.terminate(nil) }.disabled(m.busy).frame(width: 90)
            }
            Text(m.drives.isEmpty ? "No USB drive found" : "\(m.drives.count) device\(m.drives.count == 1 ? "" : "s") found")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
        .padding(16)
        .frame(width: 470)
        .sheet(isPresented: $m.showWUE) { WUEView(m: m) }
        .sheet(isPresented: $m.showLog) { LogView(m: m) }
        .alert("WARNING", isPresented: $m.showConfirm) {
            Button("OK", role: .destructive) { m.run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ALL DATA ON DEVICE '\(m.drive?.label ?? "")' WILL BE DESTROYED.\nTo continue with this operation, click OK. To quit click CANCEL.")
        }
        .alert(item: $m.alert) { a in Alert(title: Text(a.title), message: Text(a.message), dismissButton: .default(Text("OK"))) }
        .onDrop(of: [.fileURL], isTargeted: nil) { items in
            _ = items.first?.loadObject(ofClass: URL.self) { url, _ in if let u = url { DispatchQueue.main.async { m.load(u) } } }
            return true
        }
    }
}

struct WUEView: View {
    @ObservedObject var m: Model
    var r: ImageReport? { m.image }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Windows User Experience").font(.headline)
            Text("Customize Windows installation?").font(.system(size: 13))
            VStack(alignment: .leading, spacing: 8) {
                if r?.isWin11 == true {
                    Toggle("Remove requirement for 4GB+ RAM, Secure Boot and TPM 2.0", isOn: $m.wue.bypassHardware)
                        .help("It is safe to leave this option enabled even if you have a TPM or more RAM, as this option only bypasses the setup requirements and does not actually prevent Windows from using all the hardware available.")
                }
                if (r?.build ?? 0) >= 22500 {
                    Toggle("Remove requirement for an online Microsoft account", isOn: $m.wue.noOnlineAccount)
                        .help("For this option to work, network/Internet MUST be disconnected during installation!")
                }
                HStack {
                    Toggle("Create a local account with username:", isOn: $m.wue.setUser)
                    TextField("", text: $m.wue.username).textFieldStyle(.roundedBorder).frame(width: 130).disabled(!m.wue.setUser)
                }.help("Automatically create a local account with the specified user name, using an empty password that will need to be changed on next logon.")
                Toggle("Set regional options to the same values as this user's", isOn: $m.wue.duplicateLocale)
                    .help("Duplicate the regional settings from this Mac (language region, time zone), instead of prompting the user.")
                Toggle("Disable data collection (Skip privacy questions)", isOn: $m.wue.noDataCollection)
                    .help("Automatically answer 'no' to the Windows setup questions relating to the sharing of data with Microsoft, instead of prompting the user.")
                if r?.isWin11 == true {
                    Toggle("Disable BitLocker automatic device encryption", isOn: $m.wue.disableBitlocker)
                        .help("Don't encrypt the system disk, unless explicitly requested by the user.")
                    Toggle("QoL improvements (Don't force Copilot, OneDrive, Outlook, Fast Startup, etc.)", isOn: $m.wue.qol)
                        .help("\"Quality of Life\" enhancements: Disable most of the unwanted features Microsoft is trying to force onto end users.")
                }
                if (r?.build ?? 0) >= 26200 {
                    Toggle("Apply SkuSiPolicy.p7b on installation (See KB5042562)", isOn: $m.wue.skuSiPolicy)
                }
            }.toggleStyle(.checkbox).font(.system(size: 12))
            if m.wue.setUser && m.wue.cleanUsername.isEmpty {
                Text("That user name isn't allowed by Windows; the option will be skipped.").font(.system(size: 11)).foregroundColor(.orange)
            }
            HStack { Spacer(); Button("Cancel") { m.showWUE = false }; Button("OK") { m.wueAccepted() }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 520)
    }
}

struct LogView: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(alignment: .leading) {
            Text("Log").font(.headline)
            ScrollView { Text(m.logText).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(width: 640, height: 380).background(Color(nsColor: .textBackgroundColor))
            HStack {
                Text(Log.shared.path).font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.logText, forType: .string) }
                Button("Close") { m.showLog = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(14)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Model.current?.busy == true {
            let a = NSAlert(); a.messageText = "Stickler is still writing the USB drive"
            a.informativeText = "If you quit now, the drive will be incomplete and won't boot."
            a.addButton(withTitle: "Keep going"); a.addButton(withTitle: "Quit anyway")
            if a.runModal() == .alertFirstButtonReturn { return .terminateCancel }
            Model.current?.cancel()
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { Model.current?.image?.unmount() }
}

struct RufusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var m = Model()
    var body: some Scene {
        WindowGroup("Stickler — Rufus for Mac") { ContentView(m: m) }
            .windowResizability(.contentSize)
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}

// MARK: - Snapshot (renders the window to a PNG for testing, no screen access needed)

enum Snapshot {
    static func render(to path: String, demo: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let m = Model()
        Thread.sleep(forTimeInterval: 1.5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if let iso = ProcessInfo.processInfo.environment["STICKLER_DEMO_ISO"] {
            m.load(URL(fileURLWithPath: iso))
            let end = Date().addingTimeInterval(60)
            while m.scanning && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        }
        if ProcessInfo.processInfo.environment["STICKLER_DEMO_FAKE_ISO"] == "1" {   // README screenshots: no real ISO needed
            let r = ImageReport(url: URL(fileURLWithPath: "/tmp/Win11_24H2_English_x64.iso"))
            r.isISO = true; r.isWindows = true; r.volumeLabel = "CCCOMA_X64FRE_EN-US_DV9"; r.totalBytes = 5_819_484_160
            r.editions = [WimImageInfo(index: 1, name: "Windows 11 Pro", arch: "x86_64", build: 26100, major: 10, lang: "en-US")]
            m.image = r; m.label = Writer.fatLabel(r.volumeLabel)
        }
        if ProcessInfo.processInfo.environment["STICKLER_DEMO_DRIVE"] == "1" {   // README screenshots only
            m.frozen = true
            m.drives = [USBDrive(id: "disk4", name: "SanDisk Cruzer Blade", size: 30_752_000_000, isDiskImage: false, busProtocol: "USB", removable: true, volumeNames: ["NO NAME"])]
            m.driveID = "disk4"
        }
        if demo == "busy" { m.busy = true; m.progress = 0.42; m.statusText = "Splitting sources/install.wim: 2.1 GB of 5.0 GB" }
        let root: AnyView = demo == "wue" ? AnyView(WUEView(m: m)) : AnyView(ContentView(m: m))
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        m.image?.unmount()
    }
}
