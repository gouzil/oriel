import Foundation

enum WindowPrivacy {
  // Bundle IDs cover localized apps. Names also cover the older catalog format.
  private static let privateBundleIDs: Set<String> = [
    "com.apple.passwords", "com.apple.keychainaccess", "com.1password.1password",
    "com.agilebits.onepassword7", "com.agilebits.onepassword-osx", "com.bitwarden.desktop",
    "org.keepassxc.keepassxc", "com.dashlane.dashlanephonefinal", "com.lastpass.lastpass",
    "ch.protonmail.proton-pass", "in.sinew.enpass-desktop",
  ]
  private static let privateNames: Set<String> = [
    "passwords", "密码", "密碼", "keychain access", "钥匙串访问", "1password", "1password 7",
    "bitwarden", "keepassxc", "keepassium", "strongbox", "dashlane", "lastpass", "enpass",
    "proton pass",
  ]

  static func allows(application: String, bundleID: String?, hidden: Bool) -> Bool {
    let name = application.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return !hidden && !privateBundleIDs.contains(bundleID?.lowercased() ?? "")
      && !privateNames.contains(name)
  }
}
