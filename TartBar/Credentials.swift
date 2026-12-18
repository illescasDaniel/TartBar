import AppKit
import Foundation
import Security

struct VNCCredentials: Codable, Equatable, Sendable {
    var user: String
    var password: String?
}

/// Per-VM Screen Sharing credentials. The default implementation uses the macOS Keychain;
/// nothing is ever stored in preferences or in the repo.
protocol CredentialsStore: Sendable {
    func load(vm: String) -> VNCCredentials?
    func save(_ credentials: VNCCredentials, vm: String) throws
    func delete(vm: String)
}

enum VNCURL {
    /// `vnc://user:password@ip`, or `vnc://ip` when nothing is stored (Screen Sharing then prompts).
    static func make(ip: String, credentials: VNCCredentials?) -> URL? {
        var c = URLComponents()
        c.scheme = "vnc"
        c.host = ip
        if let credentials, !credentials.user.isEmpty {
            c.user = credentials.user
            if let p = credentials.password, !p.isEmpty { c.password = p }
        }
        return c.url
    }
}

protocol URLOpener: Sendable {
    @MainActor func open(_ url: URL)
}

struct WorkspaceURLOpener: URLOpener {
    @MainActor func open(_ url: URL) { NSWorkspace.shared.open(url) }
}

struct KeychainCredentialsStore: CredentialsStore {
    var service = "dev.tartbar.vnc"

    private func query(_ vm: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: vm]
    }

    func load(vm: String) -> VNCCredentials? {
        var q = query(vm)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(VNCCredentials.self, from: data)
    }

    func save(_ credentials: VNCCredentials, vm: String) throws {
        let data = try JSONEncoder().encode(credentials)
        let status = SecItemUpdate(query(vm) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(vm)
            add[kSecValueData as String] = data
            let s = SecItemAdd(add as CFDictionary, nil)
            guard s == errSecSuccess else { throw TartError.commandFailed("Keychain error \(s)") }
        } else if status != errSecSuccess {
            throw TartError.commandFailed("Keychain error \(status)")
        }
    }

    func delete(vm: String) { SecItemDelete(query(vm) as CFDictionary) }
}
