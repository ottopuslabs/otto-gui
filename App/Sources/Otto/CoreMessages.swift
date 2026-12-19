import Foundation

/// Words a core error in the user's language. The core sends a stable `code` and the values for the
/// placeholders; the text is the catalog entry "core.<code>". The core's English message stays the
/// fallback for codes the catalog doesn't know yet, so a newer core never shows an empty alert.
enum CoreMessages {
    static func text(code: String, args: [String], fallback: String, bundle: Bundle = .main) -> String {
        let key = "core." + code
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard format != key else { return fallback }
        return String(format: format, arguments: args)
    }
}
