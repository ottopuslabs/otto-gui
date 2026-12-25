# Katkıda bulunmak

[English](CONTRIBUTING.md) · **Türkçe**

Hata bildirimleri, fikirler ve pull request'ler memnuniyetle karşılanır. Küçük bir düzeltmeden
büyük işler için önce bir issue aç, yaklaşım üzerinde anlaşalım.

## Kurulum

Otto, SwiftUI ile yazılmış bir uygulamanın altında bir Rust core'dan oluşur (okumalar gitoxide, yazmalar `git` CLI
ile). Rust (stable), Xcode 26+ ve git gerekir. Tasarım [docs/DESIGN.md](docs/DESIGN.md) içinde.

```sh
./scripts/build-core.sh          # bir kez, ve core/ altındaki her değişiklikten sonra
swift run --package-path App     # ya da: open App/Package.swift
```

## Branch'ler

Geliştirme release branch'leri üzerinde yapılır (bkz. [docs/RELEASING.md](docs/RELEASING.md)):

- Güncel `release/X.Y.Z` branch'inden `feature/<ad>` ya da `fix/<ad>` olarak dal aç.
- Pull request'i `main`'e değil, o release branch'ine aç. `main` yalnızca yayımlanmış sürümleri tutar.

## Pull request açmadan önce

```sh
cargo clippy --all-targets -- -D warnings
cargo test
./scripts/package.sh             # App/, scripts/ ya da packaging/ değiştiyse; uygulamayı ve DMG'yi build/ altına koyar
```

Gerçek bir AI agent'ını senin oturumunla çağıran testler isteğe bağlıdır:
`cargo test -p otto-core real_claude -- --ignored --nocapture`

- **Testler:** core'daki yeni davranış `core/tests/` altında bir testle gelir. Testler gerçek `git`
  CLI ile geçici repolar kurar. AI testleri sahte bir agent kullanır; varsayılan testlerde gerçek
  modele asla gidilmez.
- **Taşınabilirlik:** `core/` platformdan bağımsız kalmalı, ama şimdilik yalnız macOS derlenip test edilir.
- **Yazmalar:** her yazma `git` CLI ve geri alma kaydı (`write::mutate`) üzerinden geçer. İş kaybettirebilecek
  her işlem önce bir checkpoint alır.
- **Gizlilik:** `ai::guard` dosya filtresinden geçmeyen hiçbir yeni içerik AI agent'ına gidemez.
- **Commit'ler:** commit başına tek mantıksal değişiklik, 72 karakterden kısa, emir kipinde başlık.
- **Changelog:** kullanıcının göreceği değişiklikleri [CHANGELOG.md](CHANGELOG.md) içindeki `Unreleased`
  bölümüne ekle.

## Lisans

Katkıda bulunarak katkının projenin [FSL-1.1-ALv2](LICENSE.md) lisansıyla lisanslanmasını kabul edersin.
