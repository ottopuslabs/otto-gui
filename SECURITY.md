# Security

**English** · Türkçe aşağıda

Please do not report security problems in public issues. Use
[private vulnerability reporting](https://github.com/ottopuslabs/otto-gui/security/advisories/new)
on this repository. You will get an answer within a week.

Especially relevant: anything that sends files to an AI agent despite `otto.ai false`,
`.ottoignore` or the built-in deny list, and anything that loses work without a way back.

Only the latest release gets security fixes.

### What an AI agent receives

Otto uses the one you choose in Settings: an agent installed on your Mac, a model running on it, or a server or
service you connect with a key ([all of them](docs/AI_PROVIDERS.md)). It gets only what the feature needs, such as the
staged diff, the conflict regions with their context, or the changes to review. Installed agents run in an empty
directory. Claude Code, OpenCode, GitHub Copilot and Grok get no tools that open files. Codex runs in its read-only
sandbox, which can't change files but may still read them. An API key you enter in Settings is kept in the macOS
Keychain and sent only to the provider it is for.

Files matching `.env*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`, `secrets/**`, `.npmrc` and `.netrc`
are never sent. Add your own patterns, one per line, in a `.ottoignore` file at the repository root.
`git config otto.ai false` turns AI off for one repository.

---

## Güvenlik

Güvenlik sorunlarını herkese açık issue olarak bildirme. Bu repodaki
[gizli zafiyet bildirimi](https://github.com/ottopuslabs/otto-gui/security/advisories/new) formunu kullan.
Bir hafta içinde yanıt alırsın.

Özellikle önemli olanlar: `otto.ai false`, `.ottoignore` ya da yerleşik engel listesine rağmen
bir AI agent'ına dosya gönderen her şey ve geri dönüş yolu olmadan iş kaybettiren her şey.

Güvenlik düzeltmeleri yalnızca son sürüme gelir.

### AI agent'ına ne gider

Otto, Ayarlar'da seçtiğini kullanır: Mac'inde kurulu bir agent, Mac'inde çalışan bir model ya da anahtarla bağlandığın
bir sunucu veya servis ([hepsi](docs/AI_PROVIDERS.md)). Yalnızca özelliğin ihtiyaç duyduğu şey gider: örneğin staged
diff, bağlamıyla birlikte conflict bölgeleri ya da incelenecek değişiklikler. Kurulu agent'lar boş bir dizinde çalışır.
Claude Code, OpenCode, GitHub Copilot ve Grok'a dosya açan araç verilmez. Codex salt okunur sandbox'ında çalışır, dosya
değiştiremez ama okuyabilir. Ayarlar'da girdiğin API anahtarı macOS Keychain'de saklanır ve yalnızca ait olduğu
sağlayıcıya gönderilir.

`.env*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`, `secrets/**`, `.npmrc` ve `.netrc` ile eşleşen
dosyalar asla gönderilmez. Kendi kalıplarını, satır başına bir tane olmak üzere, repo kökündeki `.ottoignore`
dosyasına ekle. `git config otto.ai false` tek bir repoda AI'yı kapatır.
