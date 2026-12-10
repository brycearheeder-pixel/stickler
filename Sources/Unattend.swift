// Stickler (Rufus for Mac) — port of CreateUnattendXml() from Rufus 4.16 wue.c (GPLv3, © Pete Batard).
// The XML produced here matches what Rufus writes, section for section.
import Foundation

struct WUEOptions: Equatable, Codable {
    var bypassHardware = true        // UNATTEND_SECUREBOOT_TPM_MINRAM  (Rufus default: on)
    var noOnlineAccount = true       // UNATTEND_NO_ONLINE_ACCOUNT       (Rufus default: on)
    var setUser = false              // UNATTEND_SET_USER
    var username = NSUserName()
    var duplicateLocale = false      // UNATTEND_DUPLICATE_LOCALE
    var noDataCollection = false     // UNATTEND_NO_DATA_COLLECTION
    var disableBitlocker = false     // UNATTEND_DISABLE_BITLOCKER
    var qol = false                  // UNATTEND_QOL_ENHANCEMENTS
    var skuSiPolicy = false          // UNATTEND_APPLY_SKUSIPOLICY (25H2 / build 26200+ only)

    var winPE: Bool { bypassHardware }
    var specialize: Bool { noOnlineAccount || qol }
    var shellSetup: Bool { noDataCollection || (setUser && !cleanUsername.isEmpty) || duplicateLocale || qol || skuSiPolicy }
    var oobe: Bool { shellSetup || duplicateLocale || disableBitlocker || skuSiPolicy || qol }
    var any: Bool { winPE || specialize || oobe }

    static let unallowed = ["Administrator", "Järjestelmänvalvoja", "Administrateur", "Rendszergazda", "Administrador", "Администратор",
                            "Administratör", "Guest", "DefaultAccount", "WDAGUtilityAccount", "HelpAssistant", "KRBTGT", "Local", "NONE", "SYSTEM"]
    /// Rufus: trim, refuse reserved names, replace USERNAME_INVALID_CHARS with '_'
    var cleanUsername: String {
        let t = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || WUEOptions.unallowed.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { return "" }
        let bad = Set("/\\[]:;|=,+*?<>%@&\"")
        return String(t.map { bad.contains($0) ? "_" : $0 })
    }
}

enum Unattend {
    static let bypassNames = ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck"]

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func component(_ name: String, _ arch: String) -> String {
        "    <component name=\"\(name)\" processorArchitecture=\"\(arch)\" language=\"neutral\" " +
        "xmlns:wcm=\"http://schemas.microsoft.com/WMIConfig/2002/State\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" " +
        "publicKeyToken=\"31bf3856ad364e35\" versionScope=\"nonSxS\">\n"
    }

    /// Builds the answer file. `imageLanguage` is the install image's default language (used for UI language fields).
    static func create(arch: String, o: WUEOptions, imageLanguage: String) -> String {
        var x = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<unattend xmlns=\"urn:schemas-microsoft-com:unattend\">\n"
        uprintf("Selected Windows User Experience options:")
        var commands: [String] = []

        if o.winPE {
            x += "  <settings pass=\"windowsPE\">\n"
            x += component("Microsoft-Windows-Setup", arch)
            // WinPE will complain if we don't provide a product key. *Any* product key. (Rufus)
            x += "      <UserData>\n        <AcceptEula>true</AcceptEula>\n        <ProductKey>\n          <Key />\n        </ProductKey>\n      </UserData>\n"
            if o.bypassHardware {
                uprintf("• Bypass SB/TPM/RAM")
                x += "      <RunSynchronous>\n"
                for (i, n) in bypassNames.enumerated() {
                    x += "        <RunSynchronousCommand wcm:action=\"add\">\n"
                    x += "          <Order>\(i + 1)</Order>\n"
                    x += "          <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v \(n) /t REG_DWORD /d 1 /f</Path>\n"
                    x += "        </RunSynchronousCommand>\n"
                }
                x += "      </RunSynchronous>\n"
            }
            x += "    </component>\n  </settings>\n"
        }

        if o.specialize {
            x += "  <settings pass=\"specialize\">\n"
            x += component("Microsoft-Windows-Deployment", arch)
            if o.noOnlineAccount {
                commands.append("reg add \"HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\OOBE\" /v BypassNRO /t REG_DWORD /d 1 /f")
                uprintf("• Bypass online account requirement")
            }
            if o.qol {
                uprintf("• QoL: Disable OneDrive and Outlook by default")
                commands.append("reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\OneDrive\" /v DisableFileSyncNGSC /t REG_DWORD /d 1 /f")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Remove-Item -Path $env:SystemRoot\\System32\\OneDriveSetup.exe -Force -Confirm:$false; Remove-Item -Path $env:SystemRoot\\SysWOW64\\OneDriveSetup.exe -Force -Confirm:$false;\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Get-AppxProvisionedPackage -Online | Where-Object {$_.PackageName -like '*Outlook*'} | Remove-AppxProvisionedPackage -Online\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Get-AppxPackage -AllUsers *Outlook* | Remove-AppxPackage -AllUsers\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Get-AppxProvisionedPackage -Online | Where-Object {$_.PackageName -like '*Teams*'} | Remove-AppxProvisionedPackage -Online\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Get-AppxPackage -AllUsers *Teams* | Remove-AppxPackage -AllUsers\"")
            }
            if !commands.isEmpty {
                x += "      <RunSynchronous>\n"
                for (i, c) in commands.enumerated() {
                    x += "        <RunSynchronousCommand wcm:action=\"add\">\n          <Order>\(i + 1)</Order>\n          <Path>\(c)</Path>\n        </RunSynchronousCommand>\n"
                }
                x += "      </RunSynchronous>\n"
            }
            x += "    </component>\n  </settings>\n"
            commands.removeAll()
        }

        if o.oobe {
            x += "  <settings pass=\"oobeSystem\">\n"
            if o.shellSetup {
                x += component("Microsoft-Windows-Shell-Setup", arch)
                if o.noDataCollection {
                    uprintf("• Disable data collection")
                    x += "      <OOBE>\n        <HideEULAPage>true</HideEULAPage>\n        <ProtectYourPC>3</ProtectYourPC>\n      </OOBE>\n"
                }
                if o.duplicateLocale, let tz = Locale_.windowsTimeZone() {
                    x += "      <TimeZone>\(tz)</TimeZone>\n"
                }
                if o.setUser {
                    let u = o.cleanUsername
                    if u.isEmpty {
                        uprintf("WARNING: '\(o.username)' is not allowed as local account name - Option ignored")
                    } else {
                        uprintf("• Use '\(u)' for local account name")
                        let e = xmlEscape(u)
                        x += "      <UserAccounts>\n        <LocalAccounts>\n          <LocalAccount wcm:action=\"add\">\n"
                        x += "            <Name>\(e)</Name>\n            <DisplayName>\(e)</DisplayName>\n            <Group>Administrators;Power Users</Group>\n"
                        // Empty password ("Password" in Base64 UTF-16, Microsoft's convention), changed at first logon
                        x += "            <Password>\n              <Value>UABhAHMAcwB3AG8AcgBkAA==</Value>\n              <PlainText>false</PlainText>\n            </Password>\n"
                        x += "          </LocalAccount>\n        </LocalAccounts>\n      </UserAccounts>\n"
                        commands.append("net user \"\(e)\" /logonpasswordchg:yes")
                        commands.append("net accounts /maxpwage:unlimited")
                    }
                }
                if o.skuSiPolicy {
                    uprintf("• Apply SkuSiPolicy.p7b")
                    commands.append("cmd /c mountvol S: /S &amp;&amp; copy %WINDIR%\\system32\\SecureBootUpdates\\SkuSiPolicy.p7b S:\\EFI\\Microsoft\\Boot &amp;&amp; mountvol S: /D")
                }
                if o.qol {
                    uprintf("• QoL: Disable Fast Startup, Copilot, Recommendations, News and Teams by default")
                    commands += [
                        "reg add \"HKLM\\System\\CurrentControlSet\\Control\\Session Manager\\Power\" /v HiberbootEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\" /v ShowCopilotButton /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\WindowsCopilot\" /v TurnOffWindowsCopilot /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search\" /v SearchboxTaskbarMode /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search\" /v SearchboxTaskbarModeCache /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\CloudContent\" /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\ContentDeliveryManager\" /v SystemPaneSuggestionsEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKCU\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Search\" /v BingSearchEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\Device Metadata\" /v PreventDeviceMetadataFromNetwork /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Dsh\" /v AllowNewsAndInterests /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\Windows Feeds\" /v EnableFeeds /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Communications\" /v ConfigureChatAutoInstall /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\CloudContent\" /v DisableCloudOptimizedContent /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Edge\" /v HideFirstRunExperience /t REG_DWORD /d 1 /f",
                    ]
                    uprintf("• QoL: More pins for the Start Menu and enable useful shortcuts")
                    commands.append("reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\" /v Start_Layout /t REG_DWORD /d 1 /f")
                    commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command \"Set-ItemProperty -Path 'Registry::HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Start' -Name 'VisiblePlaces' -Value $([convert]::FromBase64String('ztU0LVr6Q0WC8iLm6vd3PC+zZ+PeiVVDv85h83sYqTe8JIoUDNaJQqCAbtm7okiCRIF1/g0IrkKL2jTtl7ZjlEqwvXRK+WhPi9ZDmAcdqLyGCHNSqlFDQp97J3ZYRlnU')) -Type 'Binary'\"")
                    uprintf("• QoL: Restore classic context menu")
                    commands.append("reg add \"HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32\" /ve /t REG_SZ /d \"\" /f")
                }
                if !commands.isEmpty {
                    x += "      <FirstLogonCommands>\n"
                    for (i, c) in commands.enumerated() {
                        x += "        <SynchronousCommand wcm:action=\"add\">\n          <Order>\(i + 1)</Order>\n          <CommandLine>\(c)</CommandLine>\n        </SynchronousCommand>\n"
                    }
                    x += "      </FirstLogonCommands>\n"
                }
                x += "    </component>\n"
            }
            if o.duplicateLocale {
                uprintf("• Use the same regional options as this user's")
                let loc = Locale_.windowsLocaleName()
                x += component("Microsoft-Windows-International-Core", arch)
                x += "      <InputLocale>\(loc)</InputLocale>\n"
                x += "      <SystemLocale>\(loc)</SystemLocale>\n"
                x += "      <UserLocale>\(loc)</UserLocale>\n"
                // The Mac's UI language may not exist in this Windows image, so use the image's own language.
                x += "      <UILanguage>\(imageLanguage)</UILanguage>\n"
                x += "      <UILanguageFallback>\(imageLanguage)</UILanguageFallback>\n"
                x += "    </component>\n"
            }
            if o.disableBitlocker {
                uprintf("• Disable BitLocker")
                x += component("Microsoft-Windows-SecureStartup-FilterDriver", arch)
                x += "      <PreventDeviceEncryption>true</PreventDeviceEncryption>\n    </component>\n"
                x += component("Microsoft-Windows-EnhancedStorage-Adm", arch)
                x += "      <TCGSecurityActivationDisabled>1</TCGSecurityActivationDisabled>\n    </component>\n"
            }
            x += "  </settings>\n"
        }
        x += "</unattend>\n"
        return x
    }
}

/// Mac → Windows regional names (Rufus reads these from the Windows registry; on a Mac we map them).
enum Locale_ {
    static func windowsLocaleName() -> String {
        let l = Locale.current
        let lang = l.language.languageCode?.identifier ?? "en"
        if let region = l.region?.identifier, region.count == 2 { return "\(lang)-\(region)" }
        return lang == "en" ? "en-US" : lang
    }
    /// IANA → Windows time zone IDs (CLDR windowsZones, main zone of each Windows ID). Unknown zones are left out,
    /// in which case Windows simply asks during setup.
    static let tzMap: [String: String] = [
        "Africa/Johannesburg": "South Africa Standard Time", "Africa/Maputo": "South Africa Standard Time", "Africa/Harare": "South Africa Standard Time",
        "Africa/Windhoek": "Namibia Standard Time", "Africa/Lagos": "W. Central Africa Standard Time", "Africa/Nairobi": "E. Africa Standard Time",
        "Africa/Cairo": "Egypt Standard Time", "Africa/Casablanca": "Morocco Standard Time",
        "Europe/London": "GMT Standard Time", "Europe/Dublin": "GMT Standard Time", "Europe/Lisbon": "GMT Standard Time",
        "Europe/Berlin": "W. Europe Standard Time", "Europe/Amsterdam": "W. Europe Standard Time", "Europe/Rome": "W. Europe Standard Time",
        "Europe/Zurich": "W. Europe Standard Time", "Europe/Vienna": "W. Europe Standard Time", "Europe/Stockholm": "W. Europe Standard Time",
        "Europe/Paris": "Romance Standard Time", "Europe/Brussels": "Romance Standard Time", "Europe/Madrid": "Romance Standard Time",
        "Europe/Warsaw": "Central European Standard Time", "Europe/Prague": "Central Europe Standard Time", "Europe/Budapest": "Central Europe Standard Time",
        "Europe/Athens": "GTB Standard Time", "Europe/Bucharest": "GTB Standard Time", "Europe/Helsinki": "FLE Standard Time", "Europe/Kiev": "FLE Standard Time",
        "Europe/Kyiv": "FLE Standard Time", "Europe/Istanbul": "Turkey Standard Time", "Europe/Moscow": "Russian Standard Time",
        "Asia/Dubai": "Arabian Standard Time", "Asia/Riyadh": "Arab Standard Time", "Asia/Jerusalem": "Israel Standard Time",
        "Asia/Karachi": "Pakistan Standard Time", "Asia/Kolkata": "India Standard Time", "Asia/Calcutta": "India Standard Time",
        "Asia/Dhaka": "Bangladesh Standard Time", "Asia/Bangkok": "SE Asia Standard Time", "Asia/Jakarta": "SE Asia Standard Time",
        "Asia/Singapore": "Singapore Standard Time", "Asia/Kuala_Lumpur": "Singapore Standard Time", "Asia/Manila": "Singapore Standard Time",
        "Asia/Shanghai": "China Standard Time", "Asia/Hong_Kong": "China Standard Time", "Asia/Taipei": "Taipei Standard Time",
        "Asia/Tokyo": "Tokyo Standard Time", "Asia/Seoul": "Korea Standard Time",
        "Australia/Perth": "W. Australia Standard Time", "Australia/Adelaide": "Cen. Australia Standard Time", "Australia/Brisbane": "E. Australia Standard Time",
        "Australia/Sydney": "AUS Eastern Standard Time", "Australia/Melbourne": "AUS Eastern Standard Time", "Pacific/Auckland": "New Zealand Standard Time",
        "America/New_York": "Eastern Standard Time", "America/Toronto": "Eastern Standard Time", "America/Chicago": "Central Standard Time",
        "America/Denver": "Mountain Standard Time", "America/Phoenix": "US Mountain Standard Time", "America/Los_Angeles": "Pacific Standard Time",
        "America/Vancouver": "Pacific Standard Time", "America/Anchorage": "Alaskan Standard Time", "Pacific/Honolulu": "Hawaiian Standard Time",
        "America/Mexico_City": "Central Standard Time (Mexico)", "America/Sao_Paulo": "E. South America Standard Time",
        "America/Argentina/Buenos_Aires": "Argentina Standard Time", "America/Bogota": "SA Pacific Standard Time", "America/Lima": "SA Pacific Standard Time",
        "America/Santiago": "Pacific SA Standard Time", "UTC": "UTC", "Etc/UTC": "UTC", "GMT": "UTC",
    ]
    static func windowsTimeZone() -> String? { tzMap[TimeZone.current.identifier] }
}
