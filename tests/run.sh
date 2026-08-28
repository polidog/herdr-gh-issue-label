#!/usr/bin/env bash
# 素の bash で回るテスト。bats は不要。
#
#   bash tests/run.sh
#
# 対象は lib.sh の純粋関数（issue 番号の抽出・表示幅・切り詰め・ラベル整形・
# TOML の読み取り）と、gh / herdr をスタブに差し替えた label.sh のエンドツーエンド。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/lib.sh
. "$ROOT/bin/lib.sh"

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf '  ok   %s\n' "$1"
}
ng() {
  FAIL=$((FAIL + 1))
  printf '  FAIL %s\n    expected: %s\n    actual:   %s\n' "$1" "$2" "$3"
}

eq() { # eq <名前> <期待値> <実際の値>
  if [ "$2" = "$3" ]; then ok "$1"; else ng "$1" "$2" "$3"; fi
}

section() { printf '\n%s\n' "$1"; }

# --- extract_issue_number ----------------------------------------------

section "extract_issue_number"

extract_case() { # extract_case <ブランチ> <期待値（空 = 抽出されない）>
  local got
  got="$(extract_issue_number "$1")" || got=""
  eq "$1 -> ${2:-(なし)}" "$2" "$got"
}

extract_case "feat/360-foo" "360"
extract_case "360-foo" "360"
extract_case "issue-360" "360"
extract_case "issue/360" "360"
extract_case "feature/issue-1234-add-x" "1234"
extract_case "fix/#360" "360"
extract_case "polidog/42" "42"
extract_case "7" "7"
extract_case "main" ""
extract_case "" ""
extract_case "v2-refactor" ""
extract_case "release/1.2.3" ""
extract_case "20260828-note" ""
extract_case "chore/bump-eslint9" ""

# --- display_width ------------------------------------------------------

section "display_width"

eq "ascii" "5" "$(display_width "hello")"
eq "空文字" "0" "$(display_width "")"
eq "ひらがな 3 文字" "6" "$(display_width "あいう")"
eq "混在" "6" "$(display_width "ab漢字")"
eq "全角記号" "2" "$(display_width "！")"
eq "絵文字" "2" "$(display_width "🎉")"

# --- truncate_display ---------------------------------------------------

section "truncate_display"

eq "切らない" "hello" "$(truncate_display "hello" 10)"
eq "ちょうど" "hello" "$(truncate_display "hello" 5)"
eq "ascii を切る" "hell…" "$(truncate_display "hello world" 5)"
eq "日本語を切る" "あい…" "$(truncate_display "あいうえお" 6)"
eq "予算ちょうどまで詰める" "あい…" "$(truncate_display "あいうえお" 5)"
eq "limit=1" "…" "$(truncate_display "あいうえお" 1)"
eq "切った結果が limit 以下" "5" "$(display_width "$(truncate_display "hello world" 5)")"

# --- format_label -------------------------------------------------------

section "format_label"

eq "既定フォーマット" "#360 ログイン画面を直す" \
  "$(format_label '#{number} {title}' 360 "ログイン画面を直す" 40)"
eq "タイトルを切り詰める" "#360 ログイ…" \
  "$(format_label '#{number} {title}' 360 "ログイン画面を直す" 8)"
eq "番号は切らない" "#123456 …" \
  "$(format_label '#{number} {title}' 123456 "abcdef" 1)"
eq "カスタムフォーマット" "[360] fix" \
  "$(format_label '[{number}] {title}' 360 "fix" 40)"
eq "改行を潰す" "#1 a b" \
  "$(format_label '#{number} {title}' 1 "$(printf 'a\nb')" 40)"

# --- toml_get / load_config --------------------------------------------

section "config"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat >"$TMP/config.toml" <<'TOML'
# コメント行
mode = "rename"          # 行末コメント
token_name = "gh_issue"
max_title_len = 24
label_format = "#{number} {title}"
follow_branch = true

[ignored]
mode = "token"
TOML

eq "文字列" "rename" "$(toml_get "$TMP/config.toml" mode)"
eq "行末コメント除去" "gh_issue" "$(toml_get "$TMP/config.toml" token_name)"
eq "整数" "24" "$(toml_get "$TMP/config.toml" max_title_len)"
eq "値の中の # を保つ" '#{number} {title}' "$(toml_get "$TMP/config.toml" label_format)"
eq "真偽値" "true" "$(toml_get "$TMP/config.toml" follow_branch)"
toml_get "$TMP/config.toml" nonexistent >/dev/null 2>&1 && ng "未定義キーは失敗する" "非ゼロ" "0" || ok "未定義キーは失敗する"

HERDR_PLUGIN_CONFIG_DIR="$TMP" load_config
eq "load_config: mode" "rename" "$CFG_MODE"
eq "load_config: token_name" "gh_issue" "$CFG_TOKEN_NAME"
eq "load_config: max_title_len" "24" "$CFG_MAX_TITLE_LEN"
eq "load_config: follow_branch" "true" "$CFG_FOLLOW_BRANCH"

mkdir -p "$TMP/bad.d"
cat >"$TMP/bad.d/config.toml" <<'TOML'
mode = "nonsense"
max_title_len = "abc"
follow_branch = "maybe"
TOML
HERDR_PLUGIN_CONFIG_DIR="$TMP/bad.d" load_config 2>/dev/null
eq "不正値は既定に落ちる: mode" "token" "$CFG_MODE"
eq "不正値は既定に落ちる: max_title_len" "40" "$CFG_MAX_TITLE_LEN"
eq "不正値は既定に落ちる: follow_branch" "false" "$CFG_FOLLOW_BRANCH"

HERDR_PLUGIN_CONFIG_DIR="$TMP/does-not-exist" load_config
eq "設定ファイル無しで既定" "token" "$CFG_MODE"
eq "設定ファイル無しで既定: label_format" '#{number} {title}' "$CFG_LABEL_FORMAT"

# --- label.sh をスタブで通す -------------------------------------------

section "label.sh (gh / herdr をスタブ)"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$TMP" "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/stub" "$SANDBOX/state" "$SANDBOX/config" "$SANDBOX/repo"

cat >"$SANDBOX/stub/gh" <<'STUB'
#!/usr/bin/env bash
# issue view のみを返すスタブ。呼び出しは calls.log に記録する。
printf '%s\n' "gh $*" >>"$STUB_CALLS"
case "$1" in
issue)
  [ "${GH_STUB_MODE:-ok}" = fail ] && exit 1
  # mise などのラッパーが stdout に出す告知行を模す（無視できること）
  printf 'mise ~/.config/mise/config.toml tools: gh@2.98.0\n'
  printf 'ログイン画面のリダイレクトが壊れている\n'
  ;;
pr)
  case "${GH_STUB_MODE:-ok}" in
  pr)
    printf 'mise ~/.config/mise/config.toml tools: gh@2.98.0\n'
    printf '{"closingIssuesReferences":[{"number":77}],"body":"","title":""}\n'
    ;;
  *) exit 1 ;;
  esac
  ;;
esac
STUB

cat >"$SANDBOX/stub/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "herdr $*" >>"$STUB_CALLS"
case "$1 $2" in
"workspace list") printf '{"result":{"workspaces":[{"workspace_id":"w1","label":"元の名前"}]}}\n' ;;
esac
STUB
chmod +x "$SANDBOX/stub/gh" "$SANDBOX/stub/herdr"

git -C "$SANDBOX/repo" init -q -b "feat/360-login" 2>/dev/null
git -C "$SANDBOX/repo" config user.email t@example.com
git -C "$SANDBOX/repo" config user.name t
git -C "$SANDBOX/repo" config remote.origin.url "https://github.com/polidog/example.git"
git -C "$SANDBOX/repo" commit -q --allow-empty -m init

# スタブを PATH の先頭に置いて label.sh を走らせる。
#   run_label <サブコマンド> [KEY=VALUE ...]
run_label() {
  local sub="$1"
  shift
  env PATH="$SANDBOX/stub:$PATH" \
    HERDR_BIN_PATH="$SANDBOX/stub/herdr" \
    HERDR_PLUGIN_STATE_DIR="$SANDBOX/state" \
    HERDR_PLUGIN_CONFIG_DIR="$SANDBOX/config" \
    HERDR_WORKSPACE_ID="w1" \
    HERDR_PLUGIN_CONTEXT_JSON="{\"focused_pane_cwd\":\"$SANDBOX/repo\"}" \
    STUB_CALLS="$SANDBOX/calls.log" \
    "$@" bash "$ROOT/bin/label.sh" "$sub"
}

reset_stub() { : >"$SANDBOX/calls.log"; rm -rf "${SANDBOX:?}/state"; mkdir -p "$SANDBOX/state"; }

reset_stub
out="$(run_label label GH_STUB_MODE=ok 2>/dev/null)"
eq "label: 出力ラベル" "#360 ログイン画面のリダイレクトが壊れている" "$out"
if grep -q -- "--token issue=#360 " "$SANDBOX/calls.log"; then
  ok "label: report-metadata の token で貼る"
else
  ng "label: report-metadata の token で貼る" "--token issue=..." "$(cat "$SANDBOX/calls.log")"
fi

reset_stub
run_label clear >/dev/null 2>&1
if grep -q -- "--clear-token issue" "$SANDBOX/calls.log"; then
  ok "clear: token を消す"
else
  ng "clear: token を消す" "--clear-token issue" "$(cat "$SANDBOX/calls.log")"
fi

# gh が落ちても exit 0（イベントハンドラがユーザー操作を壊さないこと）
reset_stub
run_label label GH_STUB_MODE=fail >/dev/null 2>&1
eq "gh 失敗でも exit 0" "0" "$?"

# follow_branch が off なら pane.focused では何も呼ばない
reset_stub
run_label event-pane-focused >/dev/null 2>&1
eq "follow_branch=false: 何も呼ばない" "" "$(cat "$SANDBOX/calls.log")"

# worktree.created の payload からスペースと checkout_path を読む
reset_stub
env PATH="$SANDBOX/stub:$PATH" \
  HERDR_BIN_PATH="$SANDBOX/stub/herdr" \
  HERDR_PLUGIN_STATE_DIR="$SANDBOX/state" \
  HERDR_PLUGIN_CONFIG_DIR="$SANDBOX/config" \
  STUB_CALLS="$SANDBOX/calls.log" \
  HERDR_PLUGIN_EVENT_JSON="{\"data\":{\"workspace\":{\"workspace_id\":\"w9\",\"worktree\":{\"checkout_path\":\"$SANDBOX/repo\"}}}}" \
  bash "$ROOT/bin/label.sh" event-worktree-created >/dev/null 2>&1
if grep -q "^herdr workspace report-metadata w9 " "$SANDBOX/calls.log"; then
  ok "worktree.created: payload のスペースを対象にする"
else
  ng "worktree.created: payload のスペースを対象にする" "report-metadata w9 ..." "$(cat "$SANDBOX/calls.log")"
fi

# 文脈が取れないイベントは黙って exit 0
reset_stub
env PATH="$SANDBOX/stub:$PATH" HERDR_BIN_PATH="$SANDBOX/stub/herdr" \
  HERDR_PLUGIN_STATE_DIR="$SANDBOX/state" HERDR_PLUGIN_CONFIG_DIR="$SANDBOX/config" \
  STUB_CALLS="$SANDBOX/calls.log" \
  bash "$ROOT/bin/label.sh" event-worktree-created >/dev/null 2>&1
eq "文脈なしのイベントは exit 0" "0" "$?"

# ブランチから番号が取れなければ PR にフォールバックする
git -C "$SANDBOX/repo" checkout -q -b "chore/cleanup"
reset_stub
out="$(run_label label GH_STUB_MODE=pr 2>/dev/null)"
eq "PR フォールバック" "#77 " "${out:0:4}"

# rename モードではスペース名を書き換え、clear で元の名前に戻す
reset_stub
git -C "$SANDBOX/repo" checkout -q "feat/360-login"
printf 'mode = "rename"\n' >"$SANDBOX/config/config.toml"
run_label label GH_STUB_MODE=ok >/dev/null 2>&1
if grep -q "^herdr workspace rename w1 #360 " "$SANDBOX/calls.log"; then
  ok "rename: スペース名を書き換える"
else
  ng "rename: スペース名を書き換える" "workspace rename w1 #360 ..." "$(cat "$SANDBOX/calls.log")"
fi
: >"$SANDBOX/calls.log"
run_label clear >/dev/null 2>&1
if grep -q "^herdr workspace rename w1 元の名前$" "$SANDBOX/calls.log"; then
  ok "clear: rename モードは元の名前に戻す"
else
  ng "clear: rename モードは元の名前に戻す" "workspace rename w1 元の名前" "$(cat "$SANDBOX/calls.log")"
fi
rm -f "$SANDBOX/config/config.toml"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
