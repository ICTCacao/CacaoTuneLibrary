# CacaoTuneLibrary

YouTube の URL を貼り付けると、音声だけを **m4a（または mp3）** にして、チャンネルごとの棚（フォルダ）に並べる Mac アプリ。
カバーやアレンジ曲を自分で聴くための道具。実作業は `yt-dlp` と `ffmpeg` に任せている（初回にアプリが自分で取ってくる）。
（1.0.7 までは CacaoYT2Music という名前だった。設定は引き継ぐ）

| できること | 中身 |
|---|---|
| URL → m4a | 元の AAC 音声をそのまま取り出す（劣化なし） |
| URL → mp3 | 最高品質（VBR）に変換 |
| 曲情報 | タイトル・チャンネル名を埋め込む |
| カバー画像 | YouTube のサムネイル（16:9）を、幅はそのまま上下をぼかしで埋めて正方形にして埋め込む。保存したファイルの **Finder アイコン** にも使う |
| まとめて | 複数 URL・再生リスト（設定で全曲）・ドラッグ＆ドロップ・クリップボード（⇧⌘V） |
| 検索 | URL でなく曲名・アーティスト名を入れて Return すると YouTube を検索し、結果（題名・チャンネル・長さ・再生数・サムネイル）から選んで追加 |
| お気に入り | チャンネルを登録しておくと、新着だけをまとめて保存できる |
| USB にコピー | 選んだ曲を、車のナビで化けない名前とタグにして USB メモリに入れる。USB の掃除もできる |

**Windows 版**（Windows 10 / 11）もある（`CacaoTuneLibraryWin/`）。「曲の情報を整える」（曲ごとに手で直す窓）のほかは、できることは同じで、yt-dlp・ffmpeg・deno は
アプリが初回に GitHub から取ってくる（Homebrew は要らない）。保存した曲のカバー画像は、エクスプローラがそのままサムネイルに使う。

## 入手

[Releases](https://github.com/ICTCacao/CacaoTuneLibrary/releases) から落とす。

- **Mac**: `CacaoTuneLibrary-<version>.dmg`。中のアプリを Applications へドラッグする。署名していないので、初回は Applications 内のアプリを
  右クリック →「開く」で起動する（macOS 14 以降）
- **Windows**: `CacaoTuneLibrary-<version>-Windows-x64-setup.exe`（インストーラ）か、`…-Windows-x64.zip`（展開してそのまま動く）。
  ARM 版 Windows（Mac の仮想マシンなど）は `…-Windows-arm64-…`。
  署名していないので、初回は SmartScreen の「詳細情報」→「実行」。起動したら窓の下の「GitHub から用意する」で yt-dlp・ffmpeg・deno を取ってくる

## 必要なもの

macOS 14 以降。Mac も Windows も、初回に窓の下の「道具を用意する」を押すと、アプリが yt-dlp・ffmpeg・deno を公式の配布元から取ってくる（Mac は `~/Library/Application Support/CacaoTuneLibrary/tools` に置く。Homebrew・パスワードは要らない）。すでに Homebrew で入れていれば、それを優先して使う。

YouTube 側の変更で保存できなくなったら、設定画面の「yt-dlp を更新」（アプリが入れたものはアプリが、Homebrew のものは `brew upgrade yt-dlp`）。

## 使い方

1. URL を貼って Return（または「追加」）。クリップボードに URL があれば ⇧⌘V でも追加できる。
   URL が手元になければ、同じ欄に曲名やアーティスト名を入れて Return。YouTube の検索結果が開くので、「追加」を押す（何曲でも）。
2. 保存先は既定で `~/Music/YouTube`。「変更…」で好きな場所に。その中にチャンネル名のフォルダができ、曲はそこに入る（設定で分けないこともできる）。
3. できたら行の 🔍 で Finder に表示、▶ で再生。ミュージックのライブラリに入れるなら m4a をドラッグするだけ。

URL を追加した直後に yt-dlp で題名・チャンネル名・サムネイルだけ軽く取ってきて（1〜2 秒）、
待機中の行にも題名を出す。本番の保存が終わると、埋め込んだカバー画像に置き換わる。

再生リストの中に見られない動画（非公開・削除など）があっても、その曲だけ飛ばして残りを保存し、
行に「N 曲は保存できず」と出す。途中で失敗して jpg が保存先に残ったときは、ファイルメニューの
「保存先に残ったカバー画像（jpg）を片づける」で Finder アイコンに設定して消せる。

**お気に入りチャンネル**（⇧⌘F、Windows は Ctrl+Shift+F、または窓の上の ☆）に登録すると、新着だけを保存できる。
保存先にあるチャンネル名のフォルダが自動で並ぶので、☆（または「すべて登録」）を押すだけでよい。チャンネルは中の曲の動画 ID から調べる。
まだ曲のないチャンネルは、URL・@ハンドル・動画の URL を入れるか、検索結果や曲の行の ☆ で登録する。
新着になるのは、保存済みの最新の曲より後に出た動画（曲がなければ、登録したあとに出た動画）。「新着 N 本を保存」でまとめて、または 1 本ずつ保存し、
要らないものは「見送る」。保存に失敗したものは新着のまま残る。ショートは対象にしない。
新着の確認は起動したときにも行う（保存はしない。設定で止められる）。登録は `~/Library/Application Support/CacaoTuneLibrary/favorites.json`（Windows は `%LOCALAPPDATA%\com.ictcacao.cacaotunelibrarywin\favorites.json`）に置く。

**ファイル名を整える**（⌘R、または窓の下のボタン）で、保存した曲をチャンネルごとに並べて名前を付け直せる。
検索・置換（正規表現も可、チャンネルを絞ることも可）で新しい名前をまとめて作り、行ごとに手で直し、
最後に「更新」で一括して書き換える。同じ名前の重複や既にあるファイルは赤く出て、直すまで更新できない。
ファイル名の末尾の動画 ID「 [xxxxxxxxxxx]」は一覧に出さず、更新のとき自動で付け直す。曲の中のタイトル（タグ）は変えない。

1.0.19 からは、さらに次のことができる（Mac / Windows）。

- **よく付いている語を探す**: 「EMO音」のように、チャンネルの多くの曲名に付いている語を見つけ、選んで消す。
- **整理の決まり**: 【】を中身ごと削除、【】「」『』のカッコだけ削除、などの正規表現の一覧。チェックしたものをまとめて、または ▶ で 1 つだけ実行する。
  追加・編集・並べ替えができ、チャンネルを限ることもできる。`~/Library/Application Support/CacaoTuneLibrary/rename-rules.json` に置く（ファイルの形は Mac / Windows で同じ）。
- **元に戻す**: 更新の前は「1 つ戻す」（⌥⌘Z / Ctrl+Alt+Z）。更新のあとは「前回の更新を元に戻す…」で、アプリを閉じたあとでも新しい回から順に戻せる（30 回ぶん）。
- **索引**: 曲の一覧・カバー画像・タグを Mac 本体に覚えておき、次からはすぐ表示して、裏でフォルダの中身と突き合わせる。
  1 曲ずつ読むのは新しい曲と変わった曲だけ。保存したときにも足す。`~/Library/Application Support/CacaoTuneLibrary/index/` に置く（消しても作り直される）。
  Windows 版が覚えるのは曲の一覧だけ（カバー画像は一覧に出さない）。

Windows 版では、決まり・記録・索引を `%LOCALAPPDATA%\com.ictcacao.cacaotunelibrarywin\` の
`rename-rules.json`・`rename-history.json`・`library-index.json` に置く。

**曲の情報を整える**（⇧⌘I、または窓の下のボタン。Mac 版のみ）では、ファイル名とは別に、曲の中の情報（タグ）を直せる。
タイトル・アーティスト・アルバム・アルバムアーティスト・ジャンル・日付・トラック番号・コメント・説明を、
1 曲ずつ、または「対象」のチャンネル全体へ検索・置換／まとめて入れる で直し、「書き換える」で一括して書き込む。
「タイトルをファイル名にそろえる」で、ファイル名とずれている曲だけ、ファイル名をタイトルに写せる。書き換えは ffmpeg で、音声とカバー画像はそのまま写す。

**化けそうな文字を直す**（「ファイル名を整える」のボタン。タグは Mac 版では「曲の情報を整える」、Windows 版では「ファイル名を整える」の中の「タグを整える…」）は、車のナビなどで化けそうな文字を探して直す。
目安は Shift_JIS（CP932）にある文字かどうか。`⧸` は `／` に、`𝑴` などの飾り文字は普通の英字に、`é` は `e` にし、絵文字は消す。
タグの「カ＋゛」に分かれた濁点は 1 文字にまとめる。代わりのない漢字（`璐` など）は残して知らせる。
Windows 版の「タグを整える…」では、タイトルをファイル名にそろえるのも一緒にできる（直す前に、変わるところを一覧で見せる）。

**USB にコピー**（⇧⌘U、Windows は Ctrl+Shift+U、または窓の下のボタン）は、選んだ曲を、文字を直したファイル名とタグにして USB メモリに入れる。保存先の曲は変えない。

- チェックした曲だけをコピーする。チャンネルごと・絞り込んだ表示中の曲ごとにまとめて選べる。外した曲は `~/Library/Application Support/CacaoTuneLibrary/usb-unpicked.json`（Windows は `%LOCALAPPDATA%\com.ictcacao.cacaotunelibrarywin\usb-unpicked.json`）に覚え、次も外れたまま。
- 方法は「全部消して入れ直す」（初期値）か「増えた曲だけ足す」。書いた曲は読み直して、同じ中身か確かめる。
- 「USB を掃除」で、選んだ曲だけ、または全部を USB から消せる。消すのは m4a / mp3 と、空になったフォルダだけ。
- 相手にするのは取り外せるディスク（USB メモリ・SD カード）だけ。外付けの HDD / SSD は一覧に出さない。
- Windows 版に「取り出す」ボタンはない。タスクバーの「ハードウェアを安全に取り外す」から取り外す。

保存した曲には、アルバム名として「CacaoTuneLibrary」を入れる。名前は設定の「曲の情報（タグ）」→「アルバム名」で変えられ、空にすると入れない。

保存先の直下に曲がたまったとき（手でフォルダを統合したあとなど）は、ファイルメニューの
「直下の曲をチャンネルのフォルダに振り分ける」で、曲に埋め込んだチャンネル名のフォルダへまとめて移せる。

設定（⌘,）で、Finder アイコンにカバーを使うか、正方形のしかた（上下を埋める／切り抜く／そのまま）、jpg も残すか、再生リストを全曲にするか、
ファイル名に動画 ID を付けるか、yt-dlp / ffmpeg の場所を変えられる。

## 構成

```
CacaoTuneLibrary/
├── project.yml                    # XcodeGen の定義（ここから .xcodeproj を生成）
├── CacaoTuneLibrary.xcodeproj        # 生成物（xcodegen generate で再生成できる）
├── bump-version.sh                # 配布用ビルドの前に 0.0.1 上げる
├── make-dmg.sh                    # 配布用 dmg を作る（背景は dmg/make-background.swift で生成）
├── icon/make-icon.swift           # アプリアイコンを描くスクリプト
├── dist/                          # ビルド済み: *.app / *.dmg
└── CacaoTuneLibrary/                 # Mac アプリ（SwiftUI）
    ├── CacaoTuneLibraryApp.swift     # エントリ・メニュー
    ├── AppModel.swift             # キュー（1 件ずつ実行）・設定・Finder
    ├── Downloader.swift           # yt-dlp を起動し、出力を読んで進み具合に変える
    ├── Favorites.swift            # お気に入りチャンネルと新着の判定
    ├── ChannelFolders.swift       # 保存先のチャンネル名のフォルダを読む
    ├── RenameModel.swift          # ファイル名を整える（一覧・置換・更新・元に戻す）
    ├── CleanRules.swift           # 整理の決まりと、よく付いている語の検出
    ├── RenameHistory.swift        # 書き換えの記録
    ├── LibraryIndex.swift         # 曲の一覧・カバー画像・タグの索引
    ├── CarText.swift              # 車のナビで化けそうな文字の予測と修正
    ├── UsbModel.swift             # USB へのコピーと掃除
    ├── CoverArt.swift             # 同名の jpg を Finder アイコンにする
    ├── Tools.swift                # yt-dlp / ffmpeg / brew の場所探し
    ├── ToolInstaller.swift        # 道具を公式の配布元から取ってくる
    ├── Prefs.swift                # 設定キーと既定値
    └── Views/                     # 画面・設定
```

### yt-dlp に渡しているもの

```
-x --audio-format m4a|mp3 [--audio-quality 0]
--embed-metadata --embed-thumbnail --write-thumbnail --convert-thumbnails jpg
--ppa "ThumbnailsConvertor+ffmpeg_o:-c:v mjpeg -vf ..."        # 正方形にする（上下をぼかしで埋める／切り抜く／なし）
--print before_dl:TITLE / UPLOADER、after_move:FILE          # 画面に出す題名とできたファイルの場所
--no-playlist | --yes-playlist
-o <保存先>/%(uploader,channel)s/%(title)s.%(ext)s   # チャンネル名のフォルダに分ける
```

`--write-thumbnail` で残った jpg を Finder アイコンに使い、使い終わったら消す（設定で残せる）。

## Windows 版

```
CacaoTuneLibraryWin/
├── src/main.ts          # 画面と、yt-dlp の出力の読み取り（Mac 版の AppModel / Downloader と同じ考え方）
├── src/rename.ts        # ファイル名を整える（一覧・置換・更新・元に戻す。Mac 版の RenameModel / RenameHistory と同じ考え方）
├── src/cleaner.ts       # 整理の決まりと、よく付いている語の検出（Mac 版の CleanRules と同じ結果になるようにそろえる）
├── src/cartext.ts       # 車のナビで化けそうな文字の予測と修正（Mac 版の CarText と同じ結果になるようにそろえる）
├── src/tags.ts          # タグの読み書きの形と、直す決まり
├── src/usb.ts           # USB へのコピーと掃除（Mac 版の UsbModel と同じ考え方）
├── src/usbview.ts       # 「USB にコピー」と「タグを整える」の画面
├── src/favorites.ts     # お気に入りチャンネルと新着の判定（Mac 版の Favorites と同じ考え方）
├── src/styles.css
├── src-tauri/src/lib.rs # yt-dlp / ffmpeg / curl / tar の起動、保存先の読み取り、ファイルの移動
├── src-tauri/src/usb.rs # USB メモリ探し・書き込みと確認・削除、タグの書き換え
├── src-tauri/tauri.conf.json
└── make-dist.sh         # ../dist に setup.exe と zip を置く
```

土台は Tauri 2（画面は Windows 付属の WebView2）。ScenarioWriterWin・CacaoSoundCuesWin と同じ作り。
道具は `%LOCALAPPDATA%\com.ictcacao.cacaotunelibrarywin\tools` に置く（yt-dlp.exe、ffmpeg.exe、ffprobe.exe、deno.exe。
取得元は yt-dlp・yt-dlp/FFmpeg-Builds・denoland/deno の GitHub リリース。落とすのは Windows 付属の curl と tar）。
設定はブラウザの localStorage。Finder アイコンの処理はなく、エクスプローラが埋め込んだカバーをサムネイルに使う。

```bash
cd CacaoTuneLibraryWin
npm install
npm run tauri dev                                     # 開発モードで起動（Mac でも動く。道具は Homebrew のものを使う）
# Windows 用のインストーラを Mac で作る（brew install nsis llvm、rustup target add x86_64-pc-windows-msvc、cargo install cargo-xwin）
./make-dist.sh x64                                    # クロスビルドして ../dist/CacaoTuneLibrary-<version>-Windows-x64-setup.exe と .zip を置く
PATH="/opt/homebrew/opt/llvm/bin:$PATH" npm run tauri build -- --runner cargo-xwin --target aarch64-pc-windows-msvc --bundles nsis
./make-dist.sh arm64                                  # ARM 版 Windows 用（rustup target add aarch64-pc-windows-msvc が必要）
```

版は `./bump-version.sh` が Mac 版と一緒に上げる（package.json・tauri.conf.json・Cargo.toml）。

## ビルド

必要: Xcode、XcodeGen（`brew install xcodegen`）。

```bash
cd ~/CacaoApps/CacaoTuneLibrary
./bump-version.sh                         # 配布用ビルドのたびにバージョンを 0.0.1 上げる
xcodegen generate                         # project.yml を変えたときだけ
xcodebuild -project CacaoTuneLibrary.xcodeproj -scheme CacaoTuneLibrary -configuration Release \
  -derivedDataPath build/DerivedData build
rm -rf dist/CacaoTuneLibrary.app && cp -R build/DerivedData/Build/Products/Release/CacaoTuneLibrary.app dist/
./make-dmg.sh                             # dist/CacaoTuneLibrary-<version>.dmg
```

## 使ううえでの注意

- YouTube の利用規約は、公式の手段（YouTube Premium など）以外でのダウンロードを認めていない。自分で聴く範囲にとどめること。
- 違法にアップロードされたものだと知りながら保存するのは、日本の著作権法でも違法。公式チャンネルや演奏者本人の動画に限る。
- 保存した音源を配布する・公開する・人前で流す・公開するアプリに組み込むのは私的使用を超える。

## ライセンス

MIT License（[LICENSE](LICENSE)）。yt-dlp は Unlicense、ffmpeg は LGPL/GPL。どちらもアプリには同梱せず、初回に配布元から取ってくる。
