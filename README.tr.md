<p align="center">
  <img src="docs/images/icon.png" width="120" alt="Otto: kolları branch olan tek gözlü bir ahtapot">
</p>
<h1 align="center">Otto</h1>
<p align="center">AI kodlama agent'larıyla birlikte çalışmak için yapılmış, hızlı ve native bir Mac Git istemcisi.</p>
<p align="center"><a href="https://ottogui.app/tr"><b>ottogui.app</b></a></p>
<p align="center"><a href="README.md">English</a> · <b>Türkçe</b></p>

![Commit grafiğiyle geçmiş; altında değişen dosyalar, AI'ın yazdığı commit mesajı ve diff](docs/images/hero.png)

Agent'lar kısa sürede çok kod yazar. Otto o koda baktığın, iyisini tutup gerisini geri aldığın yer:

- **Hızlı incele.** ↑ ve ↓ ile tüm değişiklikleri dosya dosya gez; hunk ya da tek satır stage'le.
- **Her şeyi geri al.** Commit, merge, reset, hatta discard edilen değişiklikler ⌥⌘Z ile geri gelir. Bir
  agent'ı çalıştırmadan önce checkpoint al, sonra o andan beri neyin değiştiğine bak, istersen özetini iste.
- **AI ile review.** Öneriler ilgili satırların altında görünür. İyi olanları tut ve onlarla pull request aç;
  remote'un GitHub, GitLab ya da başka bir yerde olabilir.
- **Hep güncel.** Agent repoda çalışırken pencere onu izler.
- **Zaten kullandığın AI.** Review, özet, commit mesajı ve conflict önerileri kurulu `claude` ya da `codex` CLI'ı ve onun
  oturumu üzerinden çalışır. API anahtarı gerekmez; istersen girebilirsin. Modeli ve ne kadar düşüneceğini sen seçersin.

### Conflict'ler için ayrı bir editör

İki taraf üstte, düzenleyebileceğin sonuç altta durur. Bir tarafı ya da ikisini birden al, istersen AI'ından
gerekçesi ve ne kadar emin olduğuyla birlikte bir öneri iste. Sen bakmadan hiçbir şey stage edilmez.

![Yanda conflict'li dosyalar, üstte birinin mevcut ve gelen hali, altta elle çözülmüş bir conflict'le sonuç](docs/images/conflict.png)

### İki düzen, açık ve koyu

Geçmiş, dosyaların ve diff'in üstünde ya da yanlarında bir sütunda durur.

![Açık temada geçmiş solda bir sütunda, bir commit'in diff'i sağda](docs/images/columns.png)

Yapabildiklerinin tamamı, kısayollarıyla birlikte [sürüm notlarında](CHANGELOG.md) (İngilizce).

## Kurulum

[Releases](https://github.com/ottopuslabs/otto-gui/releases) sayfasından `Otto-<sürüm>.dmg` dosyasını
indirip Otto'yu Applications klasörüne sürükle. Homebrew ile:

```sh
brew install --cask ottopuslabs/tap/otto           # son sürüm
brew install --cask ottopuslabs/tap/otto@beta      # release candidate'ler dahil en yeni derleme
brew install --cask ottopuslabs/tap/otto@0.1.1     # belirli bir sürüm
```

Her sürümün kendi release sayfası ve cask'i kalır, yani eski sürümler her zaman kurulabilir.

Gereksinimler: macOS 14 veya üstü, git. AI özellikleri için oturum açılmış Claude Code ya da Codex CLI.

> **İmzasız derlemeler.** Sürümler Developer ID ile notarize edilene kadar macOS uygulamayı ilk
> açılışta engeller. Homebrew cask'i karantina işaretini senin yerine kaldırır. DMG ile kurduysan
> uygulamayı bir kez aç, sonra **Sistem Ayarları → Gizlilik ve Güvenlik → Yine de Aç**'ı seç.

## AI ve gizlilik

Otto kurulu **Claude Code** (`claude`) ya da **Codex** (`codex`) CLI'ını arka planda çalıştırır,
yani zaten oturum açtığın hesabı kullanır. Ayarlar’dan modeli, ne kadar düşüneceğini ve istersen bu hesap yerine bir API anahtarı seçebilirsin. Anahtar macOS Keychain’de saklanır.
İstekler boş bir dizinde çalışır ve yalnızca özelliğin ihtiyaç duyduğunu alır: staged diff, bağlamıyla
birlikte conflict bölgeleri ya da review edilecek veya özetlenecek değişiklikler. Claude Code araçsız çalışır, yani hiçbir dosyayı açamaz;
Codex salt okunur sandbox'ında çalışır, dosya değiştiremez ama okuyabilir. Senin onayın olmadan
hiçbir şey stage edilmez, sen tıklamadan hiçbir şey push edilmez.

Kodu AI'dan uzak tutmak için:

```sh
git config otto.ai false      # tek bir repoda AI'yı kapat
```

`.env*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`, `secrets/**`, `.npmrc`, `.netrc`
ile eşleşen dosyalar asla gönderilmez. Kendi kalıplarını, satır başına bir tane olmak üzere, repo
kökündeki `.ottoignore` dosyasına ekleyebilirsin. Otto'da telemetri yok.

## Kaynaktan derleme

Rust (stable) ve Xcode 26+ gerekir.

```sh
./scripts/build-core.sh        # Rust core → App/OttoCoreFFI.xcframework + Swift bağlamaları
swift run --package-path App   # ya da: open App/Package.swift
cargo test                     # core testleri
./scripts/package.sh           # build/Otto.app + build/Otto-<sürüm>.dmg
```

Gerçek AI çağrısı yapan testler (Claude oturumunu kullanır) isteğe bağlıdır:
`cargo test -p otto-core real_claude -- --ignored --nocapture`

## Dahası

[Katkı](CONTRIBUTING.tr.md) · [Değişiklikler](CHANGELOG.md) · [Tasarım](docs/DESIGN.md) ·
[Branch ve sürüm akışı](docs/RELEASING.md) (İngilizce) · [Güvenlik](SECURITY.md)

## Lisans

[Functional Source License 1.1, Apache 2.0 Future License](LICENSE.md) (FSL-1.1-ALv2).
Rakip bir ürün sunmak dışında, iş dahil her kullanım serbest; her sürüm yayımlandıktan iki yıl
sonra Apache-2.0 olur.
