<p align="center">
  <img src="docs/images/icon.png" width="120" alt="Otto: kolları branch olan tek gözlü bir ahtapot">
</p>
<h1 align="center">Otto</h1>
<p align="center">AI kodlama agent'larıyla birlikte çalışmak için yapılmış, hızlı ve native bir Mac Git istemcisi.</p>
<p align="center"><a href="README.md">English</a> · <b>Türkçe</b></p>

![Commit grafiğiyle geçmiş; altında değişen dosyalar, AI'ın yazdığı commit mesajı ve diff](docs/images/hero.png)

Agent'lar kısa sürede çok kod yazar. Otto o koda baktığın, iyisini tutup gerisini geri aldığın yer:

- **Hızlı incele.** ↑ ve ↓ ile tüm değişiklikleri dosya dosya gez; hunk ya da tek satır stage'le.
- **Her şeyi geri al.** Commit, merge, reset, hatta discard edilen değişiklikler ⌥⌘Z ile geri gelir. Bir
  agent'ı çalıştırmadan önce checkpoint al.
- **Hep güncel.** Agent repoda çalışırken pencere onu izler.
- **Zaten kullandığın AI.** Commit mesajları ve conflict önerileri kurulu `claude` ya da `codex` CLI'ı ve onun
  oturumu üzerinden çalışır. Girilecek bir API anahtarı yok.

### Her conflict için bir öneri

Otto iki tarafı ve AI'ın birleştirmesini, gerekçesi ve ne kadar emin olduğuyla birlikte gösterir. Sen
bakmadan hiçbir şey stage edilmez.

![İki tarafı, ortada AI'ın sonucu ve altında açıklamasıyla bir merge conflict'i](docs/images/conflict.png)

### İki düzen, açık ve koyu

Geçmiş, dosyaların ve diff'in üstünde ya da yanlarında bir sütunda durur.

![Açık temada geçmiş solda bir sütunda, bir commit'in diff'i sağda](docs/images/columns.png)

## Kurulum

> **Otto yeni.** 0.1.0 sürümü hazırlanıyor. [Releases](https://github.com/ottopuslabs/otto-gui/releases)
> sayfasında görünene kadar [kaynaktan derleyebilirsin](#kaynaktan-derleme).

```sh
brew install --cask ottopuslabs/tap/otto           # son sürüm
brew install --cask ottopuslabs/tap/otto@beta      # release candidate'ler dahil en yeni derleme
brew install --cask ottopuslabs/tap/otto@0.1.0     # belirli bir sürüm
```

Ya da [Releases](https://github.com/ottopuslabs/otto-gui/releases) sayfasından `Otto-<sürüm>.dmg`
dosyasını indirip Otto'yu Applications klasörüne sürükle. Her sürümün kendi release sayfası ve
cask'i kalır, yani eski sürümler her zaman kurulabilir.

Gereksinimler: macOS 14 veya üstü, git. AI özellikleri için oturum açılmış Claude Code ya da Codex CLI.

> **İmzasız derlemeler.** Sürümler Developer ID ile notarize edilene kadar macOS uygulamayı ilk
> açılışta engeller. Homebrew cask'i karantina işaretini senin yerine kaldırır. DMG ile kurduysan
> uygulamayı bir kez aç, sonra **Sistem Ayarları → Gizlilik ve Güvenlik → Yine de Aç**'ı seç.

## Özellikler

- **Değişiklikler:** staged / unstaged / untracked dosyalar, diff görüntüleyici; dosyanın tamamını,
  tek bir hunk'ı ya da seçili satırları stage, unstage ve discard etme
- **Commit:** mesaj kutusu (⌘↩), amend; hook'lar ve imzalama ayarlandığı gibi çalışır
- **Tek ekran:** üstte commit grafiğiyle geçmiş; altında working tree (dosyalar, commit kutusu, diff) ya da
  seçili commit (mesaj, yazar, parent'lar, dosyalar, diff). ↑/↓ ile geçmişte gezilir, ⌥⌘↩ geçmişi gizler
- **Diff:** unified ya da split (Auto yer varsa split'i seçer), değişen kelimeler vurgulu, satır kaydırma,
  satır numaraları yerinde kalarak yana kaydırma; 20 000 satırlık diff'lerde de akıcı
- **Tam değişiklik:** bir commit'e çift tıkla, dosyaları ve diff'i tüm pencereyi kaplasın; Esc geri döndürür
- **Repo'lar:** repo adına tıkla, başka bir repo'ya geç ya da yenisini ekle: klasör, clone ya da Mac'inde bulunanlar
- **Stash:** değişiklikleri kenara al (⇧⌘S), kenar çubuğunda incele, geri getir ya da sil; hepsi geri alınabilir
- **İki yerleşim:** geçmiş, dosyaların ve diff'in üstünde ya da yanında bir sütunda dursun (Ayarlar)
- **Kendi editörün:** dosyaların hangi uygulamada açılacağını Ayarlar'dan, repo'ya özel olanı profilden seç
- **Commit aksiyonları (history'de sağ tık):** bir ya da birden çok seçili commit'i cherry-pick et, branch'i
  bir commit'e reset et (değişiklikler staged kalsın, unstaged kalsın ya da atılsın), commit'ten yeni branch.
  Bir commit'in dosyasına sağ tıklayıp yalnızca o dosyanın değişikliğini uygula ya da dosyayı o haline döndür
- **Değişiklikler arasında gezinme (↑/↓):** önce dosyanın içinde, bitince sonraki dosyada. F7 / ⇧F7 ve diff
  başlığındaki oklar da aynısını yapar; dosya listesinde ⌥↑/⌥↓ doğrudan dosya atlar
- **Profil (sol alt):** git adın ve e-postan (global ya da bu repoya özel), remote'lar, repo ayarları
- **Arama (araç çubuğu, ⌘F):** commit'leri hash, yazar, mesaj ya da branch'e göre bulur (`sha:` `author:` `msg:`
  `branch:` ile daraltılır); kenar çubuğu yazdıkça süzülür
- **Geçmiş kapsamı (kenar çubuğu):** tüm branch'ler, yalnız local branch'ler ya da mevcut branch
- **Branch'ler:** local, remote (remote başına gruplu) ve tag'ler; checkout (remote branch'ler için takip eden
  branch açılır), oluşturma, silme; ahead/behind. Bir branch'i local bir branch'in üstüne sürükleyip merge
  ya da rebase et
- **Senkronizasyon:** fetch, pull (senin `pull.rebase` / `pull.ff` ayarınla), push (ilk push'ta upstream
  ayarlanır, force with lease)
- **Geri al (⌥⌘Z):** push ve fetch dışındaki her işlem; discard da geri alınabilir
- **Checkpoint'ler (⇧⌘K):** bir agent'ı çalıştırmadan önce working tree'nin anlık görüntüsünü al,
  istediğin zaman geri yükle
- **AI commit mesajı (⌥⌘G):** staged diff'ten, reponun kendi üslubuyla yazılır
- **AI conflict çözümü:** her conflict bölgesi için açıklama ve güven düzeyiyle bir öneri; her dosyayı
  stage edilmeden önce sen gözden geçirirsin. "Resolve All" tüm dosyalar için öneri hazırlar.
- **Merge ve rebase:** branch menüsünden başlatılır; conflict'ler bölge bölge gösterilir, Continue / Abort
- **Worktree'ler:** toolbar'daki Worktrees menüsünden her agent görevi için ayrı checkout; her biri kendi
  penceresinde açılır, pencereler sekmelere birleşebilir
- **Ayarlar (⌘,):** tercih edilen agent, commit-graph bakımı; Repository menüsü: AI aç/kapat, `.ottoignore`
- **Canlı yenileme:** arayüz dosya ve ref değişikliklerini izler (örneğin repoda çalışan bir AI agent);
  build çıktısı gibi git'in yok saydığı dosyalar atlanır

## AI ve gizlilik

Otto kurulu **Claude Code** (`claude`) ya da **Codex** (`codex`) CLI'ını arka planda çalıştırır,
yani zaten oturum açtığın hesabı kullanır. API anahtarı yok, uygulama hiçbir token okumaz.
İstekler boş bir dizinde çalışır ve yalnızca özelliğin ihtiyaç duyduğunu alır: staged diff ya da
bağlamıyla birlikte conflict bölgeleri. Claude Code araçsız çalışır, yani hiçbir dosyayı açamaz;
Codex salt okunur sandbox'ında çalışır, dosya değiştiremez ama okuyabilir. Senin onayın olmadan
hiçbir şey stage edilmez.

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
cargo test                     # core testleri (macOS, Linux, Windows)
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
