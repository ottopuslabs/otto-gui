# Otto: AI odaklı, hızlı, native macOS Git istemcisi

## Context
Hafif ve hızlı bir Git GUI. Kod çoğunlukla AI agent'larla (Claude Code, Codex) yazılacak, bu yüzden uygulama şunları iyi yapmalı:
- Agent'ın yaptığı değişiklikleri canlı göstermek ve hızlıca gözden geçirmek,
- Hunk düzeyinde stage / discard etmek,
- Geri almayı güvenli kılmak,
- Merge conflict'leri AI ile çözdürmek.

AI çağrıları **kullanıcının kurulu `claude` / `codex` CLI'larının mevcut login'i** ile yapılır, API key gerekmez. Proje açık kaynak olacak ve şirket işlerinde de kullanılacak.

**Kararlar (kullanıcı onaylı):** SwiftUI arayüz + Rust çekirdek (UniFFI), yalnızca macOS. AI, kurulu CLI'lar üzerinden çalışır. MVP, AI-agent odaklı çekirdek özelliklerle sınırlı.

Proje sıfırdan, mevcut workspace içinde `git init` ile oluşturulacak (workspace şu an boş).

---

## 1. Gereksinimler

**Fonksiyonel (MVP)**
- Repo açma, birden fazla repo sekmesi.
- Canlı working tree durumu (FSEvents).
- Diff görüntüleyici; hunk veya satır bazında stage, unstage ve discard.
- Commit oluşturma (AI ile mesaj önerisi), amend.
- Branch listesi, checkout, create, delete. Log ve commit grafiği.
- fetch, pull, push.
- **AI conflict çözümü:** merge, rebase ve cherry-pick sırasında hunk bazında öneri, ardından kullanıcı onayı.
- **Worktree paneli:** her agent görevi için ayrı worktree oluşturma, listeleme ve silme.
- **Undo / oplog** ve **checkpoint:** working tree'ye dokunmadan anlık snapshot.

**Fonksiyonel olmayan hedefler**

| Metrik | Hedef |
|---|---|
| Soğuk açılış | < 300 ms |
| 10k dosyalı repoda status yenileme | < 50 ms |
| 100k commit'lik log kaydırma | 120 fps (sayfalı, 500'lük bloklar) |
| Bellek | < 100 MB |
| `.app` boyutu | < 15 MB |
| Veri kaybı | Sıfır. Her yıkıcı işlemden önce snapshot alınır. |

**Kısıtlar**
- macOS 14+, Apple Silicon öncelikli.
- App Store sandbox'ı kullanılamaz (`git` ve `claude` çalıştırmak gerekiyor). Dağıtım, notarize edilmiş DMG ve Homebrew cask ile yapılır.
- Lisans **FSL-1.1-ALv2** (Functional Source License). Şirket içi kullanım serbest, yalnız rakip ürün yasak. Her sürüm 2 yıl sonra Apache-2.0 olur. Bağımlılıklar MIT/Apache, GPL yok.

## 2. Yüksek seviye mimari

```
┌──────────────── SwiftUI / AppKit shell (App/) ────────────────┐
│ Sidebar(repos, branches, worktrees) │ Changes │ Log │ Conflict│
│ Büyük listeler: NSTableView (NSViewRepresentable)             │
└───────────────▲──────────── UniFFI (async + callback) ────────┘
                │
┌───────────────┴──────────── Rust core (core/) ────────────────┐
│ repo   : gix ile okuma  → status, log/graph, diff, conflict    │
│ ops    : `git` CLI ile yazma → commit, checkout, merge, push…  │
│ watch  : notify(FSEvents) → 100 ms debounce → RepoChanged evt  │
│ ai     : enum Agent{Claude,Codex} → headless CLI süreç çağrısı │
│ oplog  : her yazmadan önce ref snapshot → .git/otto/oplog    │
└───────────────────────────────────────────────────────────────┘
```

**Okuma için `gix`, yazma için `git` CLI kullanılır.**
- Okumalar (status, log, diff) sık çalışır ve hızlı olmalı. gitoxide saf Rust'tır ve libgit2'den hızlıdır.
- **İstisna, diff:** dosya diff'i `git diff` çıktısından okunur. Böylece hunk'lar M2'de `git apply --cached` ile birebir stage edilebilir; CRLF ve filtre gibi kenar durumları git'te kalır. Okuma çağrıları `GIT_OPTIONAL_LOCKS=0` ile `index.lock` almaz.
- Yazmalarda doğruluk önemli. Hook'lar, GPG/SSH imzalama, credential helper, LFS filtreleri ve `includeIf` config'i git CLI'da bedavaya gelir. Yaygın Git istemcileri de yazma işlemlerinde aynı yolu izler. Bunları yeniden yazmak "hatasız" hedefinin tam tersi olur.

## 3. Dizin yapısı (minimum dosya)

```
otto/
  Cargo.toml              # workspace (tek üye: core)
  core/src/
    lib.rs                # UniFFI export'ları (#[uniffi::export])
    repo.rs               # gix okuma: status, log+graph layout, diff, conflict stages
    ops.rs                # git CLI wrapper + repo başına yazma kuyruğu
    watch.rs              # notify + debounce
    ai.rs                 # agent çağrısı, prompt, JSON parse, hunk splice
    oplog.rs              # snapshot/undo/checkpoint
  core/tests/             # geçici dizinde fixture repo kuran entegrasyon testleri
  App/                    # Xcode projesi (SwiftUI)
  scripts/build-core.sh   # cargo build → uniffi-bindgen-swift → XCFramework
  .github/workflows/ci.yml
  LICENSE.md (FSL-1.1-ALv2), README.md
```

## 4. Derin dalış

### 4.1 Rust ↔ Swift sınırı
- UniFFI proc-macro'ları kullanılır, UDL dosyası yok. Çekirdekte tek bir `tokio` runtime çalışır.
- Swift tarafı `RepoHandle` nesnesini tutar. `async` metotlar Swift'te `async throws` olarak görünür.
- Değişiklik bildirimi bir callback interface ile yapılır (`RepoObserver.on_change(kind)`). Swift tarafı yalnızca etkilenen görünümü yeniden çeker.
- Hatalar tek bir `enum CoreError { Git{stderr}, Locked, Agent{msg}, Io{msg} }` ile döner. git'in stderr çıktısı kullanıcıya olduğu gibi gösterilir.

### 4.2 Eşzamanlılık ve kilitler
- Okumalar kilitsizdir. gix her çağrıda taze snapshot okur.
- Yazmalar repo başına tek bir actor'dan (mpsc kuyruğu) sırayla geçer, böylece uygulama kendi içinde `index.lock` yarışına girmez.
- Harici agent aynı anda yazıyorsa ve `index.lock` alınamazsa: 3 kez 50, 150 ve 400 ms backoff ile denenir. Sonra kullanıcıya "Agent repo üzerinde çalışıyor" mesajı gösterilir. Kilit dosyası asla silinmez.

### 4.3 Canlı izleme (agent çalışırken)
- `notify` (FSEvents) değişiklikleri 100 ms debounce ile toplar. Etkilenen path'ler için `gix` status yeniden çalışır.
- `.git/` içindeki HEAD, refs ve index değişiklikleri ayrı bir event türü üretir ve branch, log ve status görünümlerini yeniler.
- Changes görünümünde son değişen dosya üstte durur ve kısa süre vurgulanır. Böylece agent'ın neye dokunduğu anında görülür.

### 4.4 Undo, oplog ve checkpoint (veri kaybı yok)
- Her yazma işleminden önce `{ts, op, HEAD, refs-diff, stash-sha?}` kaydı `.git/otto/oplog.jsonl` dosyasına eklenir. Undo, son kaydın ref'lerini geri yükler.
- **Discard ve checkout'tan önce otomatik checkpoint alınır:** `git stash create` + `git update-ref refs/otto/checkpoints/<ts> <sha>`. Working tree'ye dokunulmaz ama içerik saklanır. "Checkpoints" listesinden geri yüklenebilir.
- Agent çalıştırmadan önce elle checkpoint alma butonu da var.
- Ayrı bir DB yok. Ayarlar `~/Library/Application Support/Otto/settings.json` dosyasında tutulur.

### 4.5 AI alt sistemi

**Sağlayıcı**
```rust
enum Agent { Claude, Codex }   // iki somut varyant; trait/factory yok
```
- Uygulama kurulu CLI'ı headless çalıştırır. Prompt stdin'den gider, çıktı JSON olarak okunur:
  - Claude: `claude -p --output-format json` (araçsız mod)
  - Codex: `codex exec` (son mesaj dosyaya veya JSON'a yazılır)
- Kesin flag'ler implementasyon sırasında `--help` çıktısından doğrulanacak.
- Uygulama token okumaz ve saklamaz, oturum tamamen CLI'a aittir. Şirket kurulumunda CLI Bedrock, Vertex veya Enterprise hesabına yönlendirilmişse uygulama otomatik olarak onu kullanır.
- Zaman aşımı 120 s. İptal edilirse süreç öldürülür.

**Gizlilik koruması (güven sınırı)**
- Repo başına "AI kapalı" anahtarı var.
- `.ottoignore` ve varsayılan bir denylist (`.env*`, `*.pem`, `*.key`, `secrets/**`) ile eşleşen dosyalar asla prompt'a girmez.

**AI conflict çözümü (ana özellik)**
```
merge/rebase durur
  → gix: conflicted paths + index stage 1/2/3 (base/ours/theirs)
  → dosyayı hunk'lara böl (yalnız çakışan bölgeler + ±20 satır bağlam)
  → bağlam: iki tarafın bu dosyaya dokunan commit mesajları (merge-base..HEAD / ..MERGE_HEAD)
  → agent'a tek istek/dosya, dosyalar arası 4 paralel
      çıktı şeması: {hunks:[{id, resolution, explanation, confidence}]}
  → doğrulama:
      • JSON şemaya uyuyor mu
      • her hunk id'si döndü mü
      • sonuçta conflict marker (<<<<<<< ======= >>>>>>>) kalmadı mı
      • çakışmayan bölgeler byte-byte aynı mı (yalnız hunk'lar splice edilir)
      • opsiyonel repo kontrol komutu (örn. `cargo check`), kullanıcı tanımlı
  → UI: 3 panel (Ours | Result | Theirs), hunk başına öneri + açıklama
        Kabul / Reddet / Düzenle; "Hepsini AI ile çöz" toplu modu
  → kullanıcı onayı → `git add <path>` → merge/rebase --continue
```
- Kullanıcı onayı olmadan otomatik stage yapılmaz.
- Doğrulamadan geçemeyen hunk "AI çözemedi" olarak işaretlenir ve elle çözüm beklenir. Bu adım sessizce atlanmaz.
- Tüm dosya yerine hunk göndermek prompt'u küçültür, ilgisiz kodun bozulmasını yapısal olarak imkânsız kılar ve doğrulamayı kolaylaştırır.

**Diğer AI özellikleri (MVP)**
- **Commit mesajı:** staged diff ve repodaki son 20 commit mesajı (stil örneği) gönderilir, öneri commit kutusuna gelir.
- **v1.1:** "Değişiklikleri mantıksal commit'lere böl" (AI hunk'ları gruplar) ve "Bu commit'i açıkla".

### 4.6 Arayüz (macOS HIG)
- `NavigationSplitView` ile üç kolon: sidebar, liste ve detay. Native toolbar, `.searchable`, sistem SF Symbols, accent color, dark mode ve Dynamic Type kullanılır.
- Tam klavye kısayolları: ⌘1/2/3 görünüm değiştirir, ⌘↩ commit yapar, ⌘S hunk'ı stage eder.
- Performans gereken yerlerde AppKit kullanılır:
  - Log/graph ve büyük diff'ler için `NSTableView` (görünür satır sanallaştırma). SwiftUI `List` 100k satırda yetersiz kalıyor.
  - Graph şeridi Rust'ta hesaplanır (lane atama) ve satır başına küçük bir struct olarak gelir. Çizim Core Graphics ile yapılır.
- Syntax highlight MVP'de yok. Diff, ekleme ve silme renkleriyle düz metin olarak gösterilir. tree-sitter v1.1'de eklenecek.

### 4.7 Linux/Windows'a taşınabilirlik
Core baştan platformdan bağımsız yazılır. İleride Linux ve Windows için yalnızca ince bir UI shell eklenir. Bu shell, core'u doğrudan Rust crate'i olarak kullanır (GPUI, Slint veya Tauri), FFI gerekmez.

Kurallar:
- **`core/` içinde macOS'a özel kod olmaz.** `notify` zaten FSEvents, inotify ve ReadDirectoryChangesW'yi kapsıyor. git CLI ve agent CLI'ları üç platformda da var.
- **UI'dan bağımsız mantık core'da durur:** graph lane hesaplaması, hunk bölme ve splice, conflict doğrulama, view-model struct'ları (`ChangeRow`, `LogRow`, `ConflictHunk`). Swift tarafı yalnızca çizer ve olay iletir. Böylece ikinci shell sadece görünüm katmanından ibaret olur.
- **Path'ler `PathBuf` / gix path tipleriyle tutulur**, `/` varsayımı yapılmaz. CRLF dönüşümünü git'e bırakırız. Windows'ta agent ikili dosyası `claude.cmd` / `codex.cmd` olarak çözülür (`which` crate ile).
- **CI, core'u Linux'ta, uygulamayı macOS'ta sınar.** Core testleri `main`'de ve sürümlerde macOS'ta da çalışır. Windows gündeme gelince `windows-latest` eklenir.
- **Gerçekçi maliyet:** iş yükünün yaklaşık yarısı UI. İkinci platform, core'u değil UI shell'i yeniden yazmak demek.

## 5. Ölçek ve güvenilirlik
- **Büyük repolar:** gix, `commit-graph` dosyasını kullanır. Uygulama boşta iken arka planda `git commit-graph write --reachable` çalıştırır (opsiyonel, ayarlardan kapatılabilir). Log sayfalı yüklenir, graph hesaplaması da sayfa sayfa artırılır.
- **Hata görünürlüğü:** her git CLI çağrısı (komut, süre, exit code, stderr) uygulama içi "Activity" panelinde görünür ve `os_log` ile Console.app'e yazılır. Telemetri yok.
- **Çökme:** Rust panic'leri FFI sınırında `catch_unwind` ile `CoreError`'a çevrilir. Uygulama çökmez.

## 6. Trade-off'lar

| Karar | Kazanç | Bedel | Ne zaman yeniden bakılır |
|---|---|---|---|
| SwiftUI + Rust | Gerçek native görünüm, küçük binary | Yalnız macOS, iki dil, FFI build adımı | Linux/Windows talebi gelirse core aynen kalır, yalnız UI shell yazılır (GPUI/Tauri) |
| Yazmada git CLI | Hook, imza, credential, LFS doğruluğu | Süreç başlatma maliyeti (~5 ms/çağrı) | Toplu işlemlerde ölçülürse (gix write API olgunlaşınca) |
| AI = kurulu CLI | API key yok, mevcut hesap, şirket yönlendirmesi bedava | CLI kurulu olmalı, çıktı formatı CLI sürümüne bağlı | CLI'sız kullanıcı çoğalırsa API key varyantı eklenir |
| Hunk bazlı AI çözümü | Güvenli, doğrulanabilir, ucuz | Hunk'lar arası semantik bağları kaçırabilir | Kalite sorunu görülürse tüm dosya + hunk listesi gönderilir |
| DB yok (JSON/JSONL) | Sıfır bağımlılık | Sorgu yok | Oplog arama veya istatistik gerekirse SQLite |

**Bilerek MVP dışında bırakılanlar:** interactive rebase UI, stash UI (checkpoint büyük kısmını karşılıyor), submodule, LFS UI, PR entegrasyonu (`gh` ile v1.2), blame. Bunların hepsi ilgili ihtiyaç doğduğunda eklenecek.

## 7. Kilometre taşları
1. **M0 iskelet:** Cargo workspace, `core` + UniFFI, `build-core.sh` ile XCFramework, SwiftUI pencerede repo açılıp status listeleniyor.
2. **M1 okuma:** log + graph (NSTableView), diff görüntüleyici, FSEvents ile canlı yenileme.
3. **M2 yazma:** hunk ve satır stage/unstage/discard, commit/amend, branch işlemleri, fetch/pull/push, oplog + undo + checkpoint.
4. **M3 AI:** agent algılama (PATH'te `claude`/`codex`), commit mesajı, conflict çözüm akışı ve 3 panelli UI.
5. **M4:** worktree paneli, ayarlar, CI, notarize, DMG ve Homebrew cask, README.

## 8. Doğrulama
- **Rust entegrasyon testleri** (`cargo test`): her test geçici dizinde git CLI ile fixture repo kurar.
  - Status ve diff, `git status --porcelain` ve `git diff` çıktısıyla karşılaştırılır.
  - Hunk stage sonrası `git diff --cached` beklenen sonucu verir.
  - Undo ref'leri geri getirir. Checkpoint geri yükleme içeriği birebir döndürür.
- **AI testleri gerçek modele gitmez.** `OTTO_AGENT_CMD` ortam değişkeni sahte bir script'e (`core/tests/fake_agent.sh`) işaret eder ve sabit JSON döndürür. Bu script ile test edilen durumlar:
  - splice doğruluğu,
  - marker kalması → red,
  - eksik hunk → "AI çözemedi",
  - bozuk JSON → hata.
- **Gerçek uçtan uca test (elle):** iki branch'te aynı fonksiyonu değiştiren bir fixture repo hazırlanır. Uygulamada merge başlatılır, "Hepsini AI ile çöz" çalıştırılır (gerçek `claude`), öneriler kabul edilir, `git log`, `git status` ve build kontrol edilir.
- **Performans:** büyük bir açık kaynak repo (örn. `rust-lang/rust` klonu) üzerinde açılış, status ve log süreleri `os_signpost` + Instruments ile tablodaki hedeflere karşı ölçülür.
- **CI** (GitHub Actions):
  - `cargo test` ve `cargo clippy -D warnings`: Linux'ta; testler `main`'de ve sürümlerde macOS'ta da.
  - `xcodebuild test`: yalnız macOS'ta, birkaç XCUITest smoke testi.

## 9. Uygulamada plandan sapmalar

- **App/ bir Swift paketi**, Xcode projesi değil. Xcode'da `open App/Package.swift` ile açılıyor; `.app` paketini `scripts/package.sh` üretiyor.
- **Diff, `git diff` çıktısından okunuyor** (bkz. §2). Hunk stage işlemi `git apply` ile birebir uyumlu.
- **Worktree'ler toolbar menüsünde**, kenar çubuğunda değil. Kenar çubuğuna eklenen her bölüm SwiftUI'nin tablosunda re-entrant güncellemeye yol açıyordu ve AppKit bunun assert'e döneceğini bildiriyor.
- **Çok sekmeli repo desteği:** her repo veya worktree kendi penceresinde açılıyor (`WindowGroup(for: String.self)`). Sekmeleri macOS'un kendi pencere sekmeleri sağlıyor.
- **Undo kayıtları:** uygulanamayan bir kayıt (ör. merge bittikten sonra bir "Resolve" adımı) açıklamayla birlikte geçmişten düşürülüyor. Conflict çözümlerinin undo'su, işlemin hâlâ sürdüğünü bir guard komutuyla kontrol ediyor.
- **AI agent'ları:** komut satırı aracı Finder'dan açılan uygulamanın PATH'inde olmayabiliyor. Bu yüzden PATH bir kez login shell'den okunuyor. Testlerde gerçek agent yerine `AgentKind::Custom` ile bir betik kullanılıyor.
- **AI sağlayıcıları:** §4.5'teki iki CLI'dan fazlası var artık; CLI'sız sunucular da. Güncel liste ve her birinin izin verdikleri: `docs/AI_PROVIDERS.md`.
- **Codex desteği** belgelenen `codex exec` bayraklarına göre yazıldı ama henüz gerçek bir kurulumla denenmedi.
- **Bellek:** ölçülen değer 117 MB, 100 MB hedefinin üstünde. Hedefe inmek için Instruments ile profil gerekiyor.
