# teleportty-wl

端末ワークスペース。ペインは zmx セッションにつないだ foot の窓で、このプロセスは
それを 1 つの窓の中にタブと分割で並べる小さな入れ子の Wayland コンポジッター。

- 前身: `../teleportty`(Tauri + xterm.js。WebView が重かった)、`../wm-term`(入れ子 river + Gliver)
- 方針: Linux (Wayland) 専用。wlroots 0.20 + Zig 0.17。描画は pixman(GL コンテキストなし)。
  端末は `foot --server` 1 つ + ペインごとの `footclient`。サイトのペインは当面なし。

## インストール

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://github.com/unacowa/teleportty-wl/releases/latest/download/install.sh | sh
```

root は使わない。置くものは 3 つ: 実行ファイル `~/.local/bin/teleportty-wl`、メニューの項目
`~/.local/share/applications/teleportty-wl.desktop`、アイコン
`~/.local/share/icons/hicolor/scalable/apps/teleportty-wl.svg`(`PREFIX` と `XDG_DATA_HOME` で場所を変えられる)。
足りないもの(wlroots 0.20、foot、zmx)があれば、入れ方と一緒に表示する。`sh install.sh --uninstall` で 3 つを消す
(設定と状態、セッションは残る)。

配布している実行ファイルは Arch Linux の上でビルドしたもので、システムの wlroots 0.20 を使う。同じくらい新しい
ディストリビューションで動く。それ以外ではソースからビルドする(下)。

この最初のダウンロードを守るのは HTTPS だけ。以後の更新は署名を確かめる(「更新」)。

## 更新

起動の数秒後と、その後は 1 日に 1 回、GitHub の最新リリースの `latest.json` を見に行く。新しい版があれば
タブバーの右に `Update vX.Y.Z` と出て、パレットに `Update to vX.Y.Z` が加わる。それを実行するまで何も
ダウンロードしない。タブバーの表示はクリックでき、`Update ...` なら実行、`Restart to apply ...` なら
再起動になる。

実行すると新しい実行ファイルを取ってきて、インストール済みのファイルと置き換える。`latest.json` は版と
ファイルの SHA-256 を持ち、リリースの鍵(Ed25519)で署名されている。プログラムに組み込んだ公開鍵で署名を
確かめ、ファイルがその SHA-256 と一致したときだけ置き換える。動いているプログラムは古いままで、タブバーは
`Restart to apply vX.Y.Z` になる。パレットの `Restart to apply ...` か、終了して起動し直すと新しい版になる
(セッションは動き続け、パレットからの再起動は開いていた窓をそのまま戻す)。自分からは再起動しない。

```sh
teleportty-wl msg update          # いまの版と、分かっている更新
teleportty-wl msg update check    # いま見に行く
teleportty-wl msg update apply    # 取ってきて置き換える
teleportty-wl msg restart         # 起動し直す
```

`[update] check = false` で見に行かない。実行ファイルのあるディレクトリに書き込めないとき(パッケージで
入れたとき)と、`-Drelease=true` なしでビルドしたもの(版が `X.Y.Z-dev`)も見に行かない。通信は子プロセス
(`teleportty-wl update check|apply`)が curl で行う。

## ビルドと実行

```sh
zig build -Doptimize=ReleaseSafe       # リリースと同じ版の名前にするなら -Drelease=true
./zig-out/bin/teleportty-wl            # デスクトップ上の 1 つの窓として開く
```

メニューへの登録とアイコン: `tools/install-desktop.sh`(`~/.local/share` にメニューの項目とアイコンを置く。
`--bin` で実行ファイルも `~/.local/bin` に入れる。`--remove` で取り除く)。窓のアイコンは、デスクトップが
窓の app id `teleportty-wl` と同じ名前のメニュー項目から引くので、この登録をして初めて付く。
アイコンの元は `assets/teleportty-wl.svg`。

## 起動とワークスペース

```sh
teleportty-wl                 # 最後に使ったワークスペース。その窓の一覧が出る
teleportty-wl --window NAME   # その窓を、一覧を通さずに開く
teleportty-wl --new           # 新しいワークスペースを始める
teleportty-wl --share         # ワークスペースを共有にする。UUID を表示する
teleportty-wl --open UUID     # 共有されたワークスペースを UUID で開く
teleportty-wl --open NAME     # このマシンにあるワークスペースを開く(--list に出る名前)
teleportty-wl --list          # このマシンにあるワークスペースと、その窓
```

- **窓の一覧**: 起動すると、まずワークスペースの窓の一覧が出る。先頭が `New window...`(名前を聞く。
  空なら `window N`)、続いて窓が 1 行ずつ。文字を打つと絞り込み、↑↓ で選び、Enter で開く。選んだ窓は
  一覧が出ていたその窓に開く。Esc で一覧を閉じると、その窓も閉じる(ほかに窓が無ければ終了する)。
  保存された窓が 1 つも無いときは一覧を出さず、新しい窓を開く。
- 動いているときにもう一度 `teleportty-wl` を実行すると、新しいプロセスは作らず、動いている側に
  一覧の窓が 1 つ出る。すでに開いている窓を選ぶと、その窓が前に出る(デスクトップが許す範囲で)。
- `--window NAME` は `--new` `--share` `--open` の後ろにも書ける。その名前の窓が無ければ一覧が出る
  (ワークスペースが空なら、その名前の窓を作る)。動いているときは、その窓を開くか前に出す。
- `[start] windows = "restore"` と設定に書くと、一覧の代わりに、前回開いていた窓がそのまま戻る
  (このとき、もう一度の実行は新しい窓を 1 つ足す)。
- **ワークスペース**: 1 つのワークスペースが 1 つのプロセスで、状態は
  `~/.local/state/teleportty-wl/` に 1 つずつある(`main.json`、`--new` や `--open UUID` のものは
  `ws-<UUID の先頭 8 桁>.json`)。引数なしの起動と `teleportty-wl msg` は、最後に起動したもの
  (同じ場所の `current`)を相手にする。`--open NAME` の NAME は、`--list` の左端の名前、UUID の先頭、
  ワークスペースに付けた名前のどれでもよい。別々のワークスペースは同時に動かせる。

ビルドには cargo も要る(共有の暗号部分 `nostr/` が Rust)。実行ファイルは 1 つ。

必要なもの: `wlroots0.20` `foot`(fcft を含む) `zmx`、ビルドに `wayland-protocols`。

## キー(Ghostty の Linux 既定)

| キー | 動作 |
|---|---|
| Ctrl+Shift+T / W | 新しいタブ / タブを閉じる(そのタブのセッションを終了) |
| Ctrl+PgDn・Ctrl+Tab / Ctrl+PgUp・Ctrl+Shift+Tab | 次 / 前のタブ |
| Alt+1〜8 / Alt+9 | N 番目 / 最後のタブ |
| Ctrl+Shift+O / E | 右 / 下に分割(同じホストに新しいセッション) |
| Ctrl+Alt+矢印 | 分割間の移動 |
| Ctrl+Shift+Enter | 分割のズーム |
| Ctrl+Shift+N | 新しい窓(名前を聞く。空のまま Enter で `window N`) |
| Ctrl+Alt+W、Alt+F4、窓の閉じるボタン | その窓を閉じる(セッションは残り、窓は一覧から開き直せる) |
| Ctrl+Shift+L | 閉じた窓の一覧(↑↓ で選び Enter で開く) |
| Ctrl+Shift+P | パレット(下記) |
| Ctrl+Shift+Q | 終了(窓もセッションも残り、次の起動の一覧から開ける) |

## 外からの操作

制御ソケットは `$XDG_RUNTIME_DIR/teleportty-wl-main.sock`。窓の中で動くものには `TELEPORTTY_SOCK` も渡る。
ソケット名の `main` のところはワークスペースごとに違う(上の「起動とワークスペース」)。

```sh
teleportty-wl msg dump                 # 構成を JSON で
teleportty-wl msg new-tab | close-tab | next-tab | prev-tab | goto-tab N | last-tab
teleportty-wl msg split right|down
teleportty-wl msg focus left|right|up|down
teleportty-wl msg zoom | quit
teleportty-wl msg new-window [NAME] | close-window | window N   # 窓を足す(名前つきでも) / 閉じる / N 番目の窓を操作対象に
teleportty-wl msg show-window NAME|ID                    # その窓を開く。開いていれば前に出す
teleportty-wl msg list-window                            # 窓の一覧を、新しい窓に出す(起動のときと同じ)
teleportty-wl msg windows                                # 窓の一覧(open / closed、id、名前、セッション)
teleportty-wl msg open-window NAME|ID                    # 閉じた窓を開く
teleportty-wl msg rename-window NAME                     # いまの窓の名前(タブバー右端に出る)
teleportty-wl msg rename-tab [NAME]                      # いまのタブの名前(NAME なしで自動に戻す)
teleportty-wl msg forget-window NAME|ID                  # 閉じた窓の記録を消す(セッションはそのまま)
teleportty-wl msg delete-closed NAME|ID                  # 閉じた窓を、そのセッションごと消す
teleportty-wl msg delete-window                          # いまの窓を、そのセッションごと消す
teleportty-wl msg move-tab new|N                         # いまのタブを新しい窓 / N 番目の窓へ移す
teleportty-wl msg move-window up|down                    # いまの窓の、一覧での位置(順番は共有される)
teleportty-wl msg order                                  # すべての窓を、その順番で
teleportty-wl msg reconnect                              # 待っている接続をいますぐ試す
teleportty-wl --list-themes                              # `[theme] name` に書ける名前
teleportty-wl --version
teleportty-wl msg rename-workspace NAME                  # ワークスペースの名前(デスクトップの窓の題に出る)
teleportty-wl msg window-list                            # 一覧を画面に出す
teleportty-wl msg open HOST SESSION    # HOST が local 以外なら ssh 経由
teleportty-wl msg connect HOST         # HOST に新しいセッション。HOST をワークスペースのマシン一覧に足す
teleportty-wl msg machines             # ワークスペースのマシン一覧
teleportty-wl msg forget-machine HOST  # 一覧から外す
```

## パレット

Ctrl+Shift+P か、タブバー右端の三本線のボタンで、窓の中央に開く。打った文字で絞り込み(とびとびでも可。空白で区切ると全部を含むもの)、
↑↓ か Tab / Ctrl+N / Ctrl+P で選び、Enter で実行、Esc か外側のクリックで閉じる。マウスでも選べる。

表示は英語(打って絞り込むので、変換の要らない文字にしてある)。

- **Actions**: 新しいタブ、分割、広げる、タブや窓を閉じる、窓の名前を変える(名前を聞かれる)、
  タブを新しい窓や別の窓へ移す、窓の削除(セッションも終わる。聞き返される)、
  共有の開始(UUID をクリップボードに入れて表示する)と停止、ワークスペースの名前を変える、終了。右端は割り当て済みのキー。
- **Sessions**: どの窓のどのタブにあっても、選ぶとそこへ移る。ベルが鳴って待っているものは先頭に出る。
- **Sessions not shown**: このマシンの zmx セッションのうち、どこにも表示していないもの。選ぶと新しいタブで開く。
- **Windows**: 開いている別の窓へ移る、閉じた窓を開く、閉じた窓をセッションごと消す(聞き返される)。
- **Machines**: このマシン、ペインのあるマシン、ワークスペースのマシン一覧にあるマシン、`~/.ssh/config` に名前の
  あるマシン。選ぶとそこに新しいセッション。`Connect to machine...` は名前(ssh の設定名か `user@host`)を打って
  開き、その名前をワークスペースのマシン一覧に足す。一覧は名前だけで、ワークスペースと一緒に共有される。
  その名前でどう入るかは端末ごとの ssh の設定(`~/.ssh/config` の `Host 名前`)が決める。`Forget machine ...` で
  一覧から外す(ペインは残る)。
  `マシン名 セッション名` と打つと、その名前のセッション。

中身は `teleportty-wl palette` という、同じ実行ファイルを専用の端末(foot)の中で動かしたもの。
だから日本語入力やフォントは端末と同じに働く。開くたびに起動し、選ぶと終わる(常駐しない)。
知っていることは `teleportty-wl msg palette-data` と同じ、することは `teleportty-wl msg ...` と同じ。

## 共有(他のマシンで同じワークスペースを開く)

窓・タブ・分割の構成(どのマシンのどのセッションがどこにあるか)だけを、暗号化して Nostr のリレーに置く。
端末そのものは ssh で届く。形式は前身の teleportty と同じ(`teleportty/v2/index` と `teleportty/v2/window/<id>`)。

```sh
teleportty-wl msg share          # いまのワークスペースを共有にする。UUID が出る
teleportty-wl --open UUID        # 別のマシンで、その UUID のワークスペースを開く
teleportty-wl msg sharing        # 状態(共有中か、補助プログラム、最後の公開が何台のリレーに通ったか)
teleportty-wl msg unshare        # このマシンでの共有をやめる(リレーの上のものは残る)
```

- **UUID を知っていれば誰でも読めて書き換えられる。** 秘密として扱うこと。
- `--open UUID` は、その UUID 専用の別プロセスとして動く(保存先と制御ソケットが別になり、手元のワークスペースと
  混ざらない)。そちらを操作するときは `TELEPORTTY_INSTANCE=ws-<UUIDの先頭8桁> teleportty-wl msg ...`。
  初めて開いたときは、リレーにあった窓の 1 つがそのまま最初の窓になり、残りは一覧(Ctrl+Shift+L)に入る。
- 窓ごとに 1 つの文書で、それぞれ「改訂番号が大きいほうが勝つ」。別々の窓を別々のマシンで変えても両方残る。
  同じ窓を同時に変えたときは、後から届いたほうになる。
- 窓を閉じるのはそのマシンだけの話(他のマシンでは開いたまま)。窓の最後のセッションが終わるか
  `forget-window` / `delete-window` / `delete-closed` すると、その窓はワークスペースから消える
  (どのマシンでも。取り消せない)。消した印は半年覚えておく(古い写しがリレーに残っていても窓が戻らないように)。
- ワークスペースの名前と、窓の並び順(一覧に出る順)も共有される。
- 共有されないもの: どの窓が開いているか、いまのタブ、フォーカス、窓の大きさ。
- リレーとの通信は別プロセス(同じ実行ファイルを `teleportty-wl sync UUID` として起動したもの。`ps` では
  `teleportty-sync`)。teleportty-wl が終われば、どう終わっても一緒に終わる。落ちたときは間隔を空けて起動し直す。
  共有していなければ起動しない。libcurl(8.11 以降、WebSocket 対応)を、この子プロセスだけが実行時に読み込む。
  つながらないリレーは間隔を空けて試し直し、つながったときに最新の内容を送り直す。
- リレーは設定ファイルの `[share] relays = ["wss://...", "wss://..."]` で決められる。書くと組み込みの一覧の
  **代わり**になる(足されない)。書かなければ組み込みの一覧。同じワークスペースを開くマシン同士で 1 台も
  重なっていないと同期しないので、どのマシンにも同じ一覧を書く。変えたら起動し直す。
  いま使っている一覧の出どころは `msg sharing` の `relays` の行。環境変数 `TELEPORTTY_RELAYS`(カンマ区切り)があれば
  それが先(試験用)。
- 前身の teleportty にある Web ページのペインはここでは表示できない。それを含む窓は、開いている間は更新を受け取らない。

## タブバー

タブをクリックで切り替え。タブ右端の × か、タブの上での中クリックで閉じる(セッションも終わる)。
最後のタブの右の + で新しいタブ。右端の三本線はパレット。

## 他のマシンのペイン

`ssh` で `zmx attach` している。接続が切れると 1、2、4、8、15 秒、その後は 30 秒おきにつなぎ直す。
待っているペインで Enter、`teleportty-wl msg reconnect`(操作 `reconnect`)、このマシンが眠りから
覚めたときは、すぐに試す。切れたことに 10 秒ほどで気づくよう、ssh には
`-o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectTimeout=10` を付ける。

## プログラムの状態(どのペインが待っているか)

プログラムが端末に書く状態の通知を読んで、ペインごとに見せる。このマシンのペインも他のマシンのペインも同じ。

- **OSC 7501**(Program Status Protocol): `state` は `idle` `working` `blocked`(`kind` は `permission`
  `question` `auth`)`done` `error` `clear`。`progress` は 0〜100、`msg` は base64 の 1 行。
  (`id` で複数の記録を分ける使い方は見ていない。ペインにつき最後の 1 つ。)
- **OSC 9;4**(ConEmu の進捗): 1・3 は working、2 は error、4 は paused、0 で消す。
  そのペインが一度 OSC 7501 を送ったら、以後 OSC 9;4 は読まない。

```sh
printf '\033]7501;state=working:progress=40\033\\'
printf '\033]7501;state=blocked:kind=permission:msg=%s\033\\' "$(printf 'Overwrite config.toml?' | base64 -w0)"
printf '\033]7501;state=done\033\\'
printf '\033]7501;state=clear\033\\'
```

- ペインが複数あるタブでは、各ペインの上に 1 行(ホストとセッション、状態の語、プログラムの文)。
  ペインが 1 つのタブには出ない(名前はタブにある)。
- タブの印: 黄 = blocked、赤 = error、アクセント色 = まだ見ていない done、中抜き = working / 再接続中。
- 見ていないペインが blocked / error / done になったら `notify-send` で 1 回知らせる(ペインにつき 2 秒に 1 回まで)。
- Ctrl+Shift+A(`next_attention`、`teleportty-wl msg next-attention`)で、次に呼んでいるペインへ。
  blocked、error、まだ見ていない done、ベルの順。どの窓のどのタブでも。パレットでも先頭に出る。
- 消えるとき: プログラムが `clear` や別の状態を送ったとき、端末のリセット、接続が切れたとき。
  新しいプロンプト(OSC 133;A)で working と blocked が、そのペインに何か打つと done と error が消える。
- 通知の中身は信用しない: 長すぎるもの、制御文字のある文は捨てる。文は 200 バイトまで、文字として表示するだけ。
- 保存も共有もしない。ペインをつなぐ前に出された状態は分からない(zmx は繰り返さない)。
- `[attention] program_status = false` で読まない(このとき端末の出力はコンポジッターを通らない)。

仕組みは「境界の規則」の 3。

## 設定

`~/.config/teleportty/config.toml`(`TELEPORTTY_CONFIG` で別の場所)。前身の teleportty と同じファイルで、
ここで意味のある項目だけを読む。使えない行は標準エラーに理由を出して飛ばす。

| 項目 | 内容 |
|---|---|
| `[font] family / size` | 端末の文字(foot に渡す)。size は CSS px(16 = 12pt) |
| `[ui.font] family / size` | タブバーの文字 |
| `[theme] name` | Ghostty 形式のテーマ。絶対パスならそのファイル(`~/.config/teleportty/themes`、`~/.config/ghostty/themes`、`$XDG_DATA_DIRS/ghostty/themes`) |
| `[theme] background / foreground / accent` | テーマより優先。タブバーの色はここから作る |
| `[theme] inactive_opacity` | フォーカスのないペインの濃さ(0.5〜1.0) |
| `[theme] opacity = 0.85` | 端末の地の濃さ(0〜1、既定は 1 = 透けない)。1 未満で後ろのデスクトップが透ける。デスクトップが `ext-background-effect-v1` を持っていれば(KDE Plasma 6 など)、後ろをぼかすよう頼む。ぼかすのはデスクトップで、ここは GPU を使わない。タブバーとパレットは透けない |
| `[terminal] command` | 新しいセッションが最初に動かすコマンド(他のマシンのセッションにも渡る) |
| `[keys] "キー" = "操作"` | 既定に重ねる。`"none"` で外す。操作: `new_tab` `close_tab` `next_tab` `previous_tab` `last_tab` `goto_tab N` `new_split right|down` `palette` `goto_split left|right|up|down` `toggle_split_zoom` `new_window` `close_window` `window_list` `rename_window` `delete_window` `move_tab` `move_tab new` `reconnect` `next_attention` `quit` |
| `[attention] program_status = false` | プログラムの状態を読まない |
| `[share] relays = ["wss://…"]` | 共有に使うリレー(組み込みの一覧の代わり) |
| `[session] attach = "zmx attach {name}"` | セッションにつなぐコマンド(下の「セッションの道具」) |
| `[session] kill = "zmx kill {name}"` | セッションを終わらせるコマンド。`""` で何もしない |
| `[session] list = "zmx ls --short"` | このマシンのセッションの名前を 1 行に 1 つ出すコマンド。`""` で無し |
| `[update] check = false` | 新しい版を見に行かない |
| `[start] windows = "restore"` | 起動時に一覧を出さず、前回開いていた窓を戻す |
| `[ssh] reconnect = false` | 他のマシンのペインが切れたとき、自分ではつなぎ直さず Enter を待つ |
| `[ssh] keepalive = false` | ssh に `ServerAliveInterval=5` などを付けない(ssh の設定に任せる) |
| `[keyboard] layout / variant / options / model` | キー配列(xkb)。無ければシステム既定 |
| `[ui] scale` | 表示倍率を固定(無ければ外側のデスクトップに合わせる) |
| `[input] fcitx5 = false` | fcitx5 に接続しない |

## 環境変数

| 変数 | 既定 | 内容 |
|---|---|---|
| `TELEPORTTY_INSTANCE` | main | 別々に動かす複製の名前(ソケットと状態ファイルが分かれる) |
| `TELEPORTTY_CONFIG` | `~/.config/teleportty/config.toml` | 設定ファイル |
| `TELEPORTTY_STATE` | `~/.local/state/teleportty-wl/<instance>.json` | 構成の保存先 |
| `TELEPORTTY_PREFIX` | teleportty | 新しいセッション名 `PREFIX-N` |
| `TELEPORTTY_SCALE` | (外側に合わせる) | 表示倍率を固定 |
| `TELEPORTTY_FONT` | (設定に従う) | タブバーの文字(fontconfig の書式) |
| `TELEPORTTY_FCITX5` | (接続する) | `off` で fcitx5 に接続しない |

## 画面なしで試す

```sh
export TELEPORTTY_INSTANCE=test TELEPORTTY_PREFIX=tp2test TELEPORTTY_STATE=/tmp/tp2.json TELEPORTTY_CONFIG=/dev/null
WLR_BACKENDS=headless ./zig-out/bin/teleportty-wl &
teleportty-wl msg split right
WAYLAND_DISPLAY=wayland-N wtype 'echo hi' -k Return   # キー入力(N は起動時の表示)
WAYLAND_DISPLAY=wayland-N grim shot.png
```

## 日本語入力・クリップボード・復元

- **日本語入力**: 起動時に、動いている fcitx5 へ D-Bus(`OpenWaylandConnection`)でこの窓への接続を頼む。
  変換中の文字は端末内に、候補はカーソルの下に出る。`TELEPORTTY_FCITX5=off` で無効。
  候補のパネルはデスクトップのポップアップ(xdg_popup)として出し、位置はデスクトップが決める
  (窓の外にはみ出してよく、画面の端では上に回る・横にずれる)。パネル本体の下には端末の背景色の
  板を敷くので、半透明のテーマでも端末の文字は透けない。このパネルはクリックを受けない
  (候補はキーで選ぶ)。ポップアップの親にする窓の `xdg_surface` を wlroots は渡してくれないので、
  wlroots 0.20 の内部の並びから読み、照合が合わなければ窓の中に描く(下に余地がなければ上)。
- **クリップボード**: 外側のデスクトップと双方向に共有する(ext-data-control-v1)。中身は貼り付け時に
  初めて流れる。プライマリ選択(マウスで選択 → 中クリックで貼り付け)も同じ仕組みで双方向に共有する。
  外側に ext-data-control-v1 が無い場合も、ペイン同士の中クリック貼り付けは使える。
- **復元**: タブ・分割・フォーカス・窓の大きさをワークスペースごとの状態ファイル
  (`~/.local/state/teleportty-wl/main.json` など)に保存し、窓を開いたときに同じセッションにつなぎ直す。
  窓ごとに id と名前を持ち、閉じた窓も記録に残る。起動時は一覧から選ぶ(`[start] windows = "restore"` なら
  終了時に開いていた窓が戻る)。動いている間は、閉じた窓を一覧(Ctrl+Shift+L)かパレットから開く。
  Ctrl+Shift+Q・SIGTERM では状態が残る。セッションが全部終わった窓は記録からも消える。
  窓 1 つ分の形式は前身の teleportty のウィンドウ記録(`tabs[].layout` の `pane` / `split`)と同じ。
- **他のマシンのペイン**: ssh の接続が切れてもペインは残り、待ち時間を延ばしながら(1, 4, 9 … 最大 30 秒)
  自動でつなぎ直す。Enter ですぐ再接続、Ctrl+C で閉じる。セッション自体が終わったときはペインが閉じる。
  生きている接続の確認に `ServerAliveInterval=15` を付けている。
- **ベル**: 見ていない端末がベルを鳴らすと、そのタブに印が付く(フォーカスすると消える)。窓ごと見ていない
  ときは外側のデスクトップにも注意を求める(タスクバーの強調など)。foot の `bell.urgent` を使っている。
  OSC 777 / 99 の通知は foot が自分でデスクトップ通知にする。
- **窓のタイトル**: いまの端末のタイトル(無ければセッション名)が外側の窓のタイトルになる。
- **境界のドラッグ**: ペインの境界をマウスでつかんで比率を変えられる。
- **キー配列**: 外側のデスクトップの配列をそのまま使う(`[keyboard] layout` を書けばそちら)。
- **キーリピート**: 速さと待ち時間も外側のデスクトップの設定に従う(変えればその場で追従)。
  デスクトップが知らせてこない環境では毎秒 25 回 / 600 ms。
- **表示倍率**: 外側のデスクトップが窓に望む倍率(fractional-scale-v1)に合わせて描き、viewporter で
  窓の見かけの大きさを保つ。途中で変わっても追従する。

## ソース

| ファイル | 内容 |
|---|---|
| `src/main.zig` | コンポジッター本体、タブと分割、キー、制御ソケット、保存と復元 |
| `src/text.zig` | タブバーの描画(fcft + pixman) |
| `src/ime.zig` | 入力メソッドの中継(input-method-v2 ↔ text-input-v3) |
| `src/clip.zig` | 外側とのクリップボード・プライマリ選択の共有 |
| `src/hostscale.zig` | 外側の表示倍率と、どの窓にキーボードがあるかの取得 |
| `src/config.zig` | 設定ファイルと Ghostty 形式テーマの読み込み |
| `src/palette.zig` | パレット `teleportty-wl palette` の中身(端末の中で動く。エスケープシーケンスを直接書く) |
| `src/tty.zig` | 端末の出力を途中で読むスレッドと、そのための `teleportty-wl pane`(プログラムの状態の通知を取り出す) |
| `src/sync.zig` | 共有の子プロセスの起動と、そことのパイプ(コンポジッター側) |
| `src/relay.zig` | 共有の子プロセス `teleportty-wl sync UUID` の中身。リレーとの WebSocket(libcurl) |
| `nostr/` | 共有の暗号だけ(Rust、nostr クレート)。静的ライブラリとしてリンクする 4 つの関数 |

### 境界の規則

主軸は Zig。他の言語やプロセス、スレッドを足すときは、次の 3 つの規則で決める。

**1. コンポジッターのプロセスにリンクしてよい他言語のコードは、純粋な計算だけ。**
入出力をしない、スレッドや非同期ランタイムを持たない、状態を持たない、失敗は戻り値で返す(外から来た
データで落ちない)、確保したメモリはそのライブラリの解放関数で返す。いま該当するのは `nostr/` の
`tn_keys` `tn_pubkey` `tn_seal` `tn_open`(と解放の `tn_free` `tn_keys_free`)だけ。

**2. 外の世界を待つもの(ネットワーク、DNS、TLS)、自前のスレッドを持つもの、信用できない入力を大きな
ライブラリで処理するものは、子プロセスに出す。** 子プロセスとの約束:

- つなぐのは stdin/stdout のパイプだけ。JSON を 1 行ずつ(形式は `src/relay.zig` の冒頭)。
- パイプが閉じたら子は終わる。デーモン化しない。ソケットも PID ファイルも作らない。
- 子は状態もファイルも持たない。保存するのはコンポジッターだけ。
- コンポジッターは子を待たない。落ちたら間隔を空けて起動し直す。
- 子は同じ実行ファイルの別の起動の仕方にする(版がずれない、置き場所を探さない)。
- やりとりの単位は「文書」。どれを採用するかの判断はコンポジッター、通信の知識は子。

**3. コンポジッターの中のスレッドは、バイトを運ぶことと、その中から決まった形を切り出すことだけ。**
いま該当するのは `src/tty.zig` の 1 本(ペインの端末とそのプログラムの間)。約束:

- Zig だけで書く。ライブラリを呼ばない。切り出したものの解釈はメインスレッドがする。
- 伸びるものを持たない。バッファ・組の数・メインへの列は固定長で、入らない通知は捨て、
  端末のデータはカーネルの中で待たせる。
- メインと共有するのはそのファイルの中のものだけ(ロック 1 つ)。知らせは eventfd 1 つ。
- プロセスは増やさない。`teleportty-wl pane` は foot に起動された直後に端末を差し替えて
  `zmx attach`(や ssh)そのものになる。差し替えられなければ、そのまま動く(通知が読めないだけ)。

## セッションの道具

セッションを保つのは zmx だが、呼び方は設定にある。3 つともシェルのコマンド行で、`{name}` がセッションの名前に
置き換わる(名前は英数字と `-` `_` `.` だけ)。

```toml
[session]
attach = "zmx attach {name}"     # 新しいセッションでは、この後ろに [terminal] command の語が付く
kill   = "zmx kill {name}"       # タブを閉じたとき、窓を消したとき
list   = "zmx ls --short"        # 新しい名前を決めるときと、パレットの「表示していないセッション」
```

tmux なら `attach = "tmux new-session -A -s {name}"`、`kill = "tmux kill-session -t {name}"`、
`list = "tmux ls -F '#S'"`。別の道具に替えるときに、その道具に求めること:

- 同じ名前でもう一度つなぐと、同じセッションに戻る(復元、共有、ssh のつなぎ直しがこれに頼る)。
- attach のコマンドが終わるのは、セッションが終わったとき。終わるとペインが閉じる
  (切り離しただけで終わる道具だと、そこでペインが閉じる)。
- 他のマシンのペインでは、同じコマンド行を ssh の先で実行する。どのマシンでも同じ道具が要る。
- 共有されるのはマシンの名前とセッションの名前だけ。共有する相手も同じ道具を設定しておく
  (前身の teleportty は zmx に固定)。

## まだ無いもの

前身の teleportty のアプリ本体と同じワークスペースを開いての動作確認(文書の読み書きは互換)、別のマシン同士での確認。

公開リレーを通した共有は `tools/public-relay-test.sh` で確かめられる(試験用のインスタンス 2 つ。使い捨ての UUID)。
