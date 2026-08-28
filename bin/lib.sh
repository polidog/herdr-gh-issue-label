#!/usr/bin/env bash
# gh-issue-label の共通ライブラリ。
#
# ここには「外部に副作用を持たない純粋な関数」と「設定/依存の解決」だけを置く。
# herdr / gh を実際に叩くのは bin/label.sh 側。tests/run.sh はこのファイルを
# source して純粋関数だけを直接テストする。
#
# 注意: 表示幅の計算は locale に依存させたくないので、UTF-8 のバイト列を
# 自前でデコードする。herdr がプラグインを起動する環境は LANG が未設定の
# ことがあり、bash の多バイト処理を当てにできないため。

# shellcheck shell=bash

PLUGIN_ID="polidog.gh-issue-label"
METADATA_SOURCE="$PLUGIN_ID"

# 既定値。config.toml で上書きできる。
DEFAULT_MODE="token"
DEFAULT_TOKEN_NAME="issue"
DEFAULT_MAX_TITLE_LEN=40
DEFAULT_LABEL_FORMAT='#{number} {title}'
DEFAULT_FOLLOW_BRANCH="false"
DEFAULT_CACHE_TTL_SEC=900

# --- 出力 ---------------------------------------------------------------

# 失敗はイベントハンドラの中でユーザー操作を壊さないよう、stderr 1 行 + exit 0 が原則。
# （herdr plugin log list に残るので調査はできる）
note() { printf 'gh-issue-label: %s\n' "$1" >&2; }

# 依存が無い場合だけは exit 1 で落とす（設定ミスを黙らせない）。
die() {
  printf 'gh-issue-label: %s\n' "$1" >&2
  exit 1
}

# --- 依存 ---------------------------------------------------------------

# herdr はプラグインコマンドを最小の PATH で起動する。よくある導入先を「後ろに」足す。
# 後置なのは、呼び出し側が意図して用意した PATH（テストのスタブなど）を勝たせるため。
ensure_path() {
  export PATH="${PATH:-}:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd が見つからない（PATH: $PATH）"
  done
}

# --- 設定 ---------------------------------------------------------------

config_dir() {
  printf '%s' "${HERDR_PLUGIN_CONFIG_DIR:-${HERDR_PLUGIN_ROOT:-.}/.config}"
}

state_dir() {
  printf '%s' "${HERDR_PLUGIN_STATE_DIR:-${TMPDIR:-/tmp}/$PLUGIN_ID-state}"
}

# フラットな TOML から 1 キーを読む（[section] 以下は読まない）。
# 値はダブルクォート文字列 / bare な真偽値・整数のみを想定する。
# label_format の既定値に `#` が含まれるので、コメント除去はクォートを見て行う。
#   toml_get <file> <key>  -> 見つかれば値を stdout に、無ければ exit 1
toml_get() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 1
  local line rest value found=""
  while IFS= read -r line || [ -n "$line" ]; do
    # [section] に入ったらトップレベルの読み取りを打ち切る
    case "$line" in
    \[*) break ;;
    esac
    [[ "$line" =~ ^[[:space:]]*"$key"[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
    rest="${BASH_REMATCH[1]}"
    if [[ "$rest" =~ ^\"(([^\"\\]|\\.)*)\" ]]; then
      value="${BASH_REMATCH[1]}"
      # 最低限のエスケープ解除
      value="${value//\\\"/\"}"
      value="${value//\\\\/\\}"
    else
      value="${rest%%#*}"
      # 前後の空白を落とす
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
    fi
    found=1
  done <"$file"
  [ -n "$found" ] || return 1
  printf '%s' "$value"
}

# 設定を読み込んで CFG_* に入れる。壊れた値は既定値に落とす（設定ミスで機能が
# 死ぬより、既定で動き続けるほうがイベントハンドラとして安全）。
load_config() {
  local file="$(config_dir)/config.toml"
  CFG_MODE="$(toml_get "$file" mode || printf '%s' "$DEFAULT_MODE")"
  CFG_TOKEN_NAME="$(toml_get "$file" token_name || printf '%s' "$DEFAULT_TOKEN_NAME")"
  CFG_MAX_TITLE_LEN="$(toml_get "$file" max_title_len || printf '%s' "$DEFAULT_MAX_TITLE_LEN")"
  CFG_LABEL_FORMAT="$(toml_get "$file" label_format || printf '%s' "$DEFAULT_LABEL_FORMAT")"
  CFG_FOLLOW_BRANCH="$(toml_get "$file" follow_branch || printf '%s' "$DEFAULT_FOLLOW_BRANCH")"
  CFG_CACHE_TTL_SEC="$(toml_get "$file" cache_ttl_sec || printf '%s' "$DEFAULT_CACHE_TTL_SEC")"

  case "$CFG_MODE" in
  token | rename) ;;
  *)
    note "mode=\"$CFG_MODE\" は不正（token|rename）。$DEFAULT_MODE を使う"
    CFG_MODE="$DEFAULT_MODE"
    ;;
  esac
  [[ "$CFG_TOKEN_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
    note "token_name=\"$CFG_TOKEN_NAME\" は不正。$DEFAULT_TOKEN_NAME を使う"
    CFG_TOKEN_NAME="$DEFAULT_TOKEN_NAME"
  }
  [[ "$CFG_MAX_TITLE_LEN" =~ ^[0-9]+$ ]] && [ "$CFG_MAX_TITLE_LEN" -gt 0 ] || {
    note "max_title_len=\"$CFG_MAX_TITLE_LEN\" は不正。$DEFAULT_MAX_TITLE_LEN を使う"
    CFG_MAX_TITLE_LEN="$DEFAULT_MAX_TITLE_LEN"
  }
  case "$CFG_FOLLOW_BRANCH" in
  true | false) ;;
  *)
    note "follow_branch=\"$CFG_FOLLOW_BRANCH\" は不正。$DEFAULT_FOLLOW_BRANCH を使う"
    CFG_FOLLOW_BRANCH="$DEFAULT_FOLLOW_BRANCH"
    ;;
  esac
  [[ "$CFG_CACHE_TTL_SEC" =~ ^[0-9]+$ ]] || CFG_CACHE_TTL_SEC="$DEFAULT_CACHE_TTL_SEC"
}

# --- issue 番号の抽出 ----------------------------------------------------

# ブランチ名から issue 番号らしき数字を 1 つ取り出す。
#   feat/360-foo / 360-foo / issue-360 / feature/issue-1234-x / fix/#360
# 数字は区切り（先頭・`/` `_` `-` `#`）の直後で始まり、区切りか末尾で終わること。
# これで `v2-refactor` の 2 や `release/1.2.3` を拾わない。桁数は 1..6 に限り、
# `20260828-note` のような日付プレフィックスも除外する。
extract_issue_number() {
  local branch="$1"
  [ -n "$branch" ] || return 1
  if [[ "$branch" =~ (^|[/_#-])([0-9]{1,6})([/_-]|$) ]]; then
    printf '%s' "${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

# --- 表示幅 -------------------------------------------------------------

# UTF-8 バイト列を読んで、East Asian Wide/Fullwidth を幅 2 として数える。
# locale に依存しないよう LC_ALL=C 下でバイト単位に処理する。
display_width() {
  local s="$1" w=0 cp len i=0 b n
  local LC_ALL=C
  local slen=${#s}
  while [ "$i" -lt "$slen" ]; do
    printf -v b '%d' "'${s:i:1}"
    if [ "$b" -lt 128 ]; then
      cp=$b len=1
    elif [ "$b" -ge 240 ]; then
      cp=$((b - 240)) len=4
    elif [ "$b" -ge 224 ]; then
      cp=$((b - 224)) len=3
    elif [ "$b" -ge 192 ]; then
      cp=$((b - 192)) len=2
    else
      # 不正な継続バイト。1 バイト 1 幅として読み飛ばす。
      cp=0 len=1
    fi
    for ((n = 1; n < len; n++)); do
      printf -v b '%d' "'${s:i+n:1}"
      cp=$((cp * 64 + (b - 128)))
    done
    w=$((w + $(codepoint_width "$cp")))
    i=$((i + len))
  done
  printf '%s' "$w"
}

# Unicode コードポイントの表示幅（1 or 2）。East Asian Wide / Fullwidth と
# 絵文字の主要ブロックを 2 とする。曖昧幅（Ambiguous）は 1 に倒す。
codepoint_width() {
  local cp="$1"
  if { [ "$cp" -ge 4352 ] && [ "$cp" -le 4447 ]; } ||          # U+1100..115F ハングル字母
    { [ "$cp" -ge 8986 ] && [ "$cp" -le 8987 ]; } ||           # U+231A..231B 時計
    { [ "$cp" -ge 11904 ] && [ "$cp" -le 42191 ]; } ||         # U+2E80..A4CF CJK 全般
    { [ "$cp" -ge 44032 ] && [ "$cp" -le 55203 ]; } ||         # U+AC00..D7A3 ハングル音節
    { [ "$cp" -ge 63744 ] && [ "$cp" -le 64255 ]; } ||         # U+F900..FAFF CJK 互換漢字
    { [ "$cp" -ge 65040 ] && [ "$cp" -le 65049 ]; } ||         # U+FE10..FE19 縦書き形
    { [ "$cp" -ge 65072 ] && [ "$cp" -le 65135 ]; } ||         # U+FE30..FE4F CJK 互換形
    { [ "$cp" -ge 65281 ] && [ "$cp" -le 65376 ]; } ||         # U+FF01..FF60 全角形
    { [ "$cp" -ge 65504 ] && [ "$cp" -le 65510 ]; } ||         # U+FFE0..FFE6 全角記号
    { [ "$cp" -ge 127744 ] && [ "$cp" -le 129791 ]; }; then    # U+1F300..1FAFF 絵文字
    printf '2'
  else
    printf '1'
  fi
}

# 表示幅で切り詰める。切り詰めた場合だけ末尾に … を付ける（… の幅も 1 として
# 予算に含めるので、結果は必ず limit 以下になる）。
truncate_display() {
  local s="$1" limit="$2"
  [[ "$limit" =~ ^[0-9]+$ ]] || return 1
  local total
  total="$(display_width "$s")"
  [ "$total" -le "$limit" ] && {
    printf '%s' "$s"
    return 0
  }
  [ "$limit" -le 1 ] && {
    printf '…'
    return 0
  }
  local budget=$((limit - 1)) w=0 cw cp len i=0 b n out=""
  local LC_ALL=C
  local slen=${#s}
  while [ "$i" -lt "$slen" ]; do
    printf -v b '%d' "'${s:i:1}"
    if [ "$b" -lt 128 ]; then
      len=1 cp=$b
    elif [ "$b" -ge 240 ]; then
      len=4 cp=$((b - 240))
    elif [ "$b" -ge 224 ]; then
      len=3 cp=$((b - 224))
    elif [ "$b" -ge 192 ]; then
      len=2 cp=$((b - 192))
    else
      len=1 cp=0
    fi
    for ((n = 1; n < len; n++)); do
      printf -v b '%d' "'${s:i+n:1}"
      cp=$((cp * 64 + (b - 128)))
    done
    cw="$(codepoint_width "$cp")"
    [ $((w + cw)) -gt "$budget" ] && break
    out+="${s:i:len}"
    w=$((w + cw))
    i=$((i + len))
  done
  printf '%s…' "$out"
}

# --- ラベル整形 ---------------------------------------------------------

# label_format の {number} / {title} を差し替える。title は max_title_len で
# 表示幅を切り詰めてから埋める（番号やプレフィックスは切らない）。
format_label() {
  local fmt="$1" number="$2" title="$3" max="$4"
  local short
  short="$(truncate_display "$title" "$max")" || return 1
  local out="$fmt"
  out="${out//\{number\}/$number}"
  out="${out//\{title\}/$short}"
  # 改行はサイドバーの行を壊すので潰す
  out="${out//$'\n'/ }"
  printf '%s' "$out"
}
