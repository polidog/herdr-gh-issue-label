# herdr-gh-issue-label

> [!IMPORTANT]
> このプラグインは [ptyhard/skills の herdr-plugins/gh-issue-label](https://github.com/ptyhard/skills/tree/main/herdr-plugins/gh-issue-label) に移った（plugin id も `ptyhard.gh-issue-label` に変わった）。このリポジトリはアーカイブ済みで、今後は更新しない。

作業中のブランチに対応する GitHub issue の**番号とタイトル**を、[Herdr](https://herdr.dev) のスペース（workspace）に表示するプラグイン。

`1 issue = 1 worktree = 1 space` という運用のとき、サイドバーを見ただけで「このスペースは何の issue を触っているのか」が分かる。

```
 1 ● herdr-gh-issue-label
   feat/360-login  +2 ~1
   #360 ログイン画面のリダイレクトが壊れて…
```

- plugin id: `polidog.gh-issue-label`
- 依存: `git` / `jq` / [`gh`](https://cli.github.com/)（実装は bash のみ）
- 対応: macOS / Linux、Herdr 0.7.4 以降

## 何をするか

1. **issue 番号を解決する**
   1. ブランチ名から数字を抽出する（`feat/360-foo`、`360-foo`、`issue-360`、`feature/issue-1234-x`、`fix/#360` など）
   2. 取れなければ `gh pr view` で、そのブランチの PR に紐づく issue（`closingIssuesReferences`、なければ本文中の最初の `#123`）を見る
   3. それでも取れなければ、貼ってあるラベルを消して正常終了する
2. **タイトルを取る** — `gh issue view <n> --json number,title`。結果は一定時間キャッシュする
3. **表示に反映する** — 既定では `herdr workspace report-metadata` のトークンとして出す（後述）

`gh` が未認証・issue が無い・オフラインといった失敗は、**stderr に 1 行出して exit 0** で静かに終わる。イベントハンドラがユーザーの操作を壊さないための方針。何が起きたかは `herdr plugin log list` で追える。

### いつ走るか

| きっかけ | 内容 |
| --- | --- |
| `worktree.created` イベント | 新しい worktree（= 新しいスペース）が作られたときに自動でラベルを貼る |
| アクション `Issue ラベルを貼り直す` (`label`) | 手動で貼り直す |
| アクション `Issue ラベルを消す` (`clear`) | 貼ったラベルを取り消す |
| `pane.focused` イベント | ブランチ切り替えへの追従。**既定 off**、`follow_branch = true` で有効化 |

## インストール

### ローカル開発（このリポジトリをそのまま使う）

```bash
git clone https://github.com/polidog/herdr-gh-issue-label.git
herdr plugin link /path/to/herdr-gh-issue-label
herdr plugin list                     # polidog.gh-issue-label が出れば OK
```

`link` はディレクトリを参照するだけなので、編集はそのまま反映される。外すときは:

```bash
herdr plugin unlink polidog.gh-issue-label
```

### GitHub から入れる

```bash
herdr plugin install polidog/herdr-gh-issue-label
```

Herdr の[マーケットプレイス](https://herdr.dev/docs/plugins/)（GitHub topic `herdr-plugin` の自動 index）からも見つかる。

## サイドバーに出す（token モードの場合・**必須の手順**）

既定の `mode = "token"` は、スペースのメタデータに `issue` というトークンを載せるだけで、**それ自体は画面に出ない**。Herdr 側の `~/.config/herdr/config.toml` に、そのトークンを描画する行を足す必要がある。

```toml
[ui.sidebar.spaces]
rows = [
  ["state_icon", "workspace"],
  ["branch", "git_status"],
  ["$issue"],               # ← この行を足す
]
```

- `$issue` の `issue` は設定の `token_name`（既定 `issue`）と一致させる。
- 既にある行を消さずに 1 行足すだけなので、ブランチ名や git status の表示は残る。
- 設定を書き換えたら Herdr の設定リロード（既定 `prefix + r`）か再起動で反映される。

スペース名そのものを書き換えたい場合は `mode = "rename"` にすれば、config.toml の追記は要らない（代わりにスペース名は上書きされる。`clear` で元の名前に戻る）。

## 設定

`$HERDR_PLUGIN_CONFIG_DIR/config.toml` に置く。パスは次で分かる:

```bash
herdr plugin config-dir polidog.gh-issue-label
```

`examples/config.toml` に全項目の例がある。

| キー | 既定値 | 意味 |
| --- | --- | --- |
| `mode` | `"token"` | `token` = `report-metadata` のトークンとして出す / `rename` = スペース名を書き換える |
| `token_name` | `"issue"` | token モードでのトークン名。サイドバーには `$<この名前>` と書く |
| `max_title_len` | `40` | タイトルを切り詰める表示幅（半角換算。日本語は 1 文字 2 幅） |
| `label_format` | `"#{number} {title}"` | ラベルの書式。`{number}` / `{title}` が置き換わる |
| `follow_branch` | `false` | `pane.focused` でブランチ切り替えに追従するか |
| `cache_ttl_sec` | `900` | issue タイトルのキャッシュ有効期間（秒） |

書式が壊れている値は警告を 1 行出して既定値に落ちる。設定ミスで機能が完全に死ぬより、既定で動き続けるほうがイベントハンドラとして安全なため。

### `follow_branch` を有効にするときの注意

`pane.focused` はフォーカスのたびに発火する。API を叩きすぎないよう:

- 前回ラベルを貼ったブランチと同じなら、何もせずに終わる（`gh` も `herdr` も呼ばない）
- issue タイトルは `cache_ttl_sec` のあいだキャッシュから読む

それでも気になる場合は `follow_branch = false`（既定）のまま、必要なときにアクション `label` を手で叩くのが確実。

## トラブルシュート

まずプラグインの実行ログを見る:

```bash
herdr plugin log list --plugin polidog.gh-issue-label --limit 20
```

`stderr` に出ているメッセージで大半は切り分けられる。

| 症状 | 見るところ |
| --- | --- |
| サイドバーに何も出ない | `[ui.sidebar.spaces] rows` に `$issue` を足したか。`token_name` と一致しているか |
| `jq が見つからない` / `gh が見つからない` | Herdr はプラグインを最小の `PATH` で起動する。`jq` / `gh` を `/usr/bin`・`/usr/local/bin`・`/opt/homebrew/bin`・`~/.local/bin` のいずれかから引けるようにする |
| `issue #N のタイトルを取得できなかった` | `gh auth status` で認証を確認。private repo なら `repo` スコープが要る。issue 番号が実在するかも確認 |
| ラベルが古いまま | `cache_ttl_sec` のキャッシュが効いている。アクション `clear` → `label` で貼り直すか、TTL を短くする |
| 番号を拾ってほしくないブランチで拾われる | 数字は「区切り（先頭 / `/` / `_` / `-` / `#`）の直後に始まり、区切りか末尾で終わる 1〜6 桁」だけを見る。`v2-refactor` や `release/1.2.3`、`20260828-note` は拾わない |
| アクションが `スペースの文脈が取れない` で落ちる | Herdr の中（`herdr plugin action invoke` を含む）から実行すること |

手で動かして確認する:

```bash
herdr plugin action invoke label --plugin polidog.gh-issue-label
herdr plugin action invoke clear --plugin polidog.gh-issue-label
```

## 開発

```bash
bash tests/run.sh        # gh / herdr はスタブに差し替えて実行する
shellcheck bin/*.sh tests/run.sh
```

構成:

| パス | 役割 |
| --- | --- |
| `herdr-plugin.toml` | マニフェスト（イベント・アクション） |
| `bin/lib.sh` | 純粋関数（issue 番号抽出・表示幅・切り詰め・ラベル整形）と設定読み込み |
| `bin/label.sh` | エントリポイント。git / gh / herdr を実際に呼ぶのはここだけ |
| `tests/run.sh` | 素の bash のテスト |
| `examples/config.toml` | 設定例 |

## ライセンス

MIT
