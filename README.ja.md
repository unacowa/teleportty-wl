# teleportty-wl

[English](README.md)

複数のマシンで仕事をする人のための、高速でメモリフットプリントが少ないターミナル。

![teleportty-wl: タブ 3 つ、分割 1 つ、入力を待っているタブ](docs/screenshot.png)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/sync-ja-dark.svg">
  <img src="docs/sync-ja-light.svg" alt="ワークスペースは共有を通じて複数のマシンで同期される: PC 1 と PC 2 がそれぞれワークスペースのセットを持ち、その間に共有(エンドツーエンド暗号化、アカウント不要)がある。">
</picture>

## 概要

teleportty-wl は、端末をウィンドウより長生きする「セッション」として扱います。各ペインは
[zmx](https://github.com/neurosnap/zmx) のセッションに接続した
[foot](https://codeberg.org/dnkl/foot) 端末です。ウィンドウを閉じても、終了しても、更新後に再起動しても、何も終わりません。セッションは動き続け、ウィンドウは一覧から開き直せます。

他のマシンのセッションも、ローカルのものと同じタブや分割に並びます。ワークスペースのセットは複数のマシンの間で同期されるので、1 台の PC でしていた作業を別の PC でそのまま引き継げます。

## 特長

- **セッションはウィンドウより長生き**: ウィンドウを閉じても終了しても、あとで開き直せばすべてのペインが元の場所にあります。
- **ワンタイムウィンドウ**(`teleportty-wl --once`): ウィンドウより長生きしなくてよい作業向け。セッションを作らない素の端末で、閉じれば終わります([使い方](docs/usage.md#one-time-windows))。
- **ウィンドウ、タブ、分割**: [Ghostty の Linux 版のキー](docs/keys.md)で操作でき、すべて変更できます。
- **他のマシンのペイン**: ssh 経由で、切れても自動でつなぎ直します。
- **どのペインが待っているか**: タブのマーク、プログラムのメッセージを出す吹き出し、次の待ちペインへ移るキー([プログラムの状態](docs/program-status.md)、OSC 7501 と OSC 9;4)。
- **パレット**(Ctrl+Shift+P): すべての操作、ウィンドウ、マシンをここから選べます。
- **共有**: 同じワークスペースを別のコンピュータで。エンドツーエンドで暗号化され、アカウントは要りません([共有](docs/sharing.md))。
- **高速で小さい**: 1 つの `foot --server` がすべてのペインを描きます。その周りのワークスペース自体は数メガバイトです。
- **foot は foot のまま**: 端末のフォント、色、スクロールバック、検索、キー割り当ては foot 自身のもので、`foot.ini` に書きます。
- **署名付きの更新**: プログラムの中から更新できます。頼むまで何も取得しません。
- **スクリプトから操作**: `teleportty-wl msg …` で、動いているインスタンスを操作できます([外からの操作](docs/control.md))。

## 必要なもの

- Wayland デスクトップの Linux
- wlroots 0.20、foot(fcft 付き)、zmx

配布している実行ファイルは Arch Linux でビルドしたもので、同程度に新しいディストリビューションで動きます。それ以外では[ソースからビルド](#ソースからビルド)してください。

## インストール

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://github.com/unacowa/teleportty-wl/releases/latest/download/install.sh | sh
```

root は要りません。実行ファイルは `~/.local/bin` に、メニュー項目とアイコンは `~/.local/share` に入ります。足りないものがあれば、何が足りないかと入れ方を表示します。`sh install.sh --uninstall` でこの 3 つのファイルを消します。

新しい版は、タブバーとパレットに案内が出ます。置き換える前に、リリース鍵で検証します。詳しくは [docs/install.md](docs/install.md)。

## 使い始める

```sh
teleportty-wl                 # ウィンドウの一覧、または最初のウィンドウ
teleportty-wl --once          # ワンタイムウィンドウ: セッションなし、閉じれば終わる
```

| キー | 動作 |
|---|---|
| Ctrl+Shift+T / W | 新しいタブ / タブを閉じる |
| Ctrl+Shift+O / E | 右に分割 / 下に分割 |
| Ctrl+Alt+矢印 | 分割の間を移動 |
| Ctrl+Shift+N | 新しいウィンドウ |
| Ctrl+Shift+L | ウィンドウの一覧 |
| Ctrl+Shift+P | パレット |
| Ctrl+Shift+A | 次の待ちペインへ |
| Ctrl+Shift+Q | 終了(ウィンドウとセッションは残る) |

他のマシンのペインを開くには、パレットでそのマシンを選ぶか、`Connect to machine...` のあとに名前を打ちます。

すべてのキーは [docs/keys.md](docs/keys.md)。起動、ウィンドウ、ワークスペースは [docs/usage.md](docs/usage.md)。

## 設定

`~/.config/teleportty/config.toml`:

```toml
[ui.font]
family = "Noto Sans"
size = 13

[theme]
name = "nord"            # Ghostty 形式のテーマ

[keys]
"ctrl+shift+g" = "palette"

[start]
windows = "restore"      # 前回開いていたウィンドウを戻す
```

すべての項目と環境変数は [docs/configuration.md](docs/configuration.md)。端末自体のフォントと色は `~/.config/foot/foot.ini` に書きます(`man foot.ini`)。

## ドキュメント

以下のページは英語です。

| ページ | 内容 |
|---|---|
| [インストールと更新](docs/install.md) | インストーラ、更新とその署名、アンインストール |
| [使い方](docs/usage.md) | 起動、ワークスペース、ウィンドウ、タブバー、パレット、復元 |
| [キー](docs/keys.md) | 既定の割り当てと変え方 |
| [設定](docs/configuration.md) | `config.toml`、環境変数、`foot.ini` に書くもの |
| [他のマシン](docs/remote.md) | ssh 越しのペイン、再接続、セッションツール(zmx など) |
| [プログラムの状態](docs/program-status.md) | マーク、吹き出し、OSC 7501 / OSC 9;4、通知 |
| [共有](docs/sharing.md) | 1 つのワークスペースを複数のコンピュータで。何が誰に送られるか |
| [外からの操作](docs/control.md) | `teleportty-wl msg` |
| [日本語入力とクリップボード](docs/input.md) | fcitx5、選択とクリップボード |
| [設計](docs/design.md) | 作りと、ソースが守っている規則 |

## ソースからビルド

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/teleportty-wl
```

Zig 0.17、cargo、wlroots 0.20、`wayland-protocols` が必要です。詳細と、画面なしで試す方法は [docs/design.md](docs/design.md)。

## 現状

動いていて毎日使われていますが、まだ若いです。

- Linux の Wayland 上だけです。X11、macOS、Windows の予定はありません。

## ライセンス

[MIT](LICENSE)
