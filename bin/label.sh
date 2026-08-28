#!/usr/bin/env bash
# gh-issue-label のエントリポイント。
#
#   label.sh label                    アクション: いま貼り直す
#   label.sh clear                    アクション: 貼ったラベルを消す
#   label.sh event-worktree-created   worktree.created フック
#   label.sh event-pane-focused       pane.focused フック（follow_branch = true のときだけ動く）
#
# 方針:
#   - 依存（jq/git/gh）が無いときだけ exit 1 で落ちる。
#   - それ以外の失敗（gh 未認証・issue 無し・オフライン・herdr の応答不良）は
#     stderr 1 行だけ出して exit 0。イベントハンドラがユーザー操作を壊さないこと。
#   - 状態は $HERDR_PLUGIN_STATE_DIR に置く。無くても全機能が既定で動く。
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
. "$SCRIPT_DIR/lib.sh"

ensure_path
HERDR="${HERDR_BIN_PATH:-herdr}"

MODE="${1:-label}"

# --- 状態ディレクトリ ---------------------------------------------------

STATE="$(state_dir)"
mkdir -p "$STATE/title-cache" "$STATE/applied" "$STATE/orig" 2>/dev/null || :

# 任意の文字列をファイル名に使える形にする。
slug() {
  local s="$1"
  s="${s//[^A-Za-z0-9._-]/_}"
  printf '%s' "${s:0:120}"
}

now_sec() { printf '%s' "$(date +%s)"; }

# --- 対象スペースと作業ディレクトリの解決 -------------------------------

# WS / CWD を決める。イベントごとに情報源が違う。
resolve_target() {
  WS="${HERDR_WORKSPACE_ID:-}"
  CWD=""

  if [ -n "${HERDR_PLUGIN_CONTEXT_JSON:-}" ]; then
    CWD="$(printf '%s' "$HERDR_PLUGIN_CONTEXT_JSON" |
      jq -r '.focused_pane_cwd // .workspace_cwd // empty' 2>/dev/null)"
  fi

  # worktree.created はフォーカス中のペインを持たないので、payload の
  # 新しいスペースを対象にする。
  if [ "$MODE" = "event-worktree-created" ] && [ -n "${HERDR_PLUGIN_EVENT_JSON:-}" ]; then
    WS="$(printf '%s' "$HERDR_PLUGIN_EVENT_JSON" |
      jq -r '.data.workspace.workspace_id // .data.worktree.open_workspace_id // empty' 2>/dev/null)"
    CWD="$(printf '%s' "$HERDR_PLUGIN_EVENT_JSON" |
      jq -r '.data.workspace.worktree.checkout_path // .data.worktree.path // empty' 2>/dev/null)"
  fi

  [ -n "$WS" ] || return 1
  [ -n "$CWD" ] || CWD="$PWD"
  [ -d "$CWD" ] || return 1
  return 0
}

# --- git / gh -----------------------------------------------------------

current_branch() {
  git -C "$CWD" symbolic-ref --quiet --short HEAD 2>/dev/null
}

# リポジトリ識別子（タイトルキャッシュのキー）。API を叩かずに remote から作る。
repo_key() {
  local url
  url="$(git -C "$CWD" config --get remote.origin.url 2>/dev/null)" || url=""
  [ -n "$url" ] || url="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null)" || url="unknown"
  slug "$url"
}

# gh の stdout に混ざる告知行を落として、最後の非空行だけを返す。
# 実際に mise 経由の gh は "mise ~/.config/mise/config.toml tools: gh@2.98.0" を
# stdout に出す。issue タイトルにも --json の出力にも改行は含まれないので、
# 最後の 1 行を採るのが安全。
gh_last_line() {
  grep -v '^[[:space:]]*$' | tail -n 1
}

# ブランチから取れなければ、紐づく PR 経由で issue を探す。
# closingIssuesReferences（"Closes #123" 等で GitHub が張ったリンク）を優先し、
# それが空なら本文/タイトル中の最初の #123 を拾う。
issue_from_pr() {
  local json num
  json="$(cd "$CWD" && gh pr view --json closingIssuesReferences,body,title 2>/dev/null | gh_last_line)" || return 1
  [ -n "$json" ] || return 1
  num="$(printf '%s' "$json" | jq -r '.closingIssuesReferences[0].number // empty' 2>/dev/null)"
  if [ -z "$num" ]; then
    num="$(printf '%s' "$json" |
      jq -r '((.body // "") + "\n" + (.title // ""))' 2>/dev/null |
      grep -oE '#[0-9]+' | head -n 1 | tr -d '#')"
  fi
  [ -n "$num" ] || return 1
  printf '%s' "$num"
}

# issue タイトルを取る。キャッシュが新しければ gh を叩かない。
issue_title() {
  local number="$1"
  local cache="$STATE/title-cache/$(repo_key)-$number"
  if [ -f "$cache" ]; then
    local age
    age=$(($(now_sec) - $(stat -c %Y "$cache" 2>/dev/null || stat -f %m "$cache" 2>/dev/null || echo 0)))
    if [ "$age" -ge 0 ] && [ "$age" -lt "$CFG_CACHE_TTL_SEC" ]; then
      cat "$cache"
      return 0
    fi
  fi
  local title
  title="$(cd "$CWD" && gh issue view "$number" --json number,title -q '.title' 2>/dev/null | gh_last_line)" || return 1
  [ -n "$title" ] || return 1
  printf '%s' "$title" >"$cache" 2>/dev/null || :
  printf '%s' "$title"
}

# --- 表示への反映 -------------------------------------------------------

workspace_label() {
  "$HERDR" workspace list 2>/dev/null |
    jq -r --arg ws "$WS" '.result.workspaces[]? | select(.workspace_id == $ws) | .label // empty' 2>/dev/null
}

apply_label() {
  local label="$1"
  case "$CFG_MODE" in
  token)
    "$HERDR" workspace report-metadata "$WS" \
      --source "$METADATA_SOURCE" \
      --token "$CFG_TOKEN_NAME=$label" >/dev/null 2>&1
    ;;
  rename)
    local orig="$STATE/orig/$(slug "$WS")"
    if [ ! -f "$orig" ]; then
      local cur
      cur="$(workspace_label)"
      [ -n "$cur" ] && printf '%s' "$cur" >"$orig" 2>/dev/null || :
    fi
    "$HERDR" workspace rename "$WS" "$label" >/dev/null 2>&1
    ;;
  esac
}

clear_label() {
  case "$CFG_MODE" in
  token)
    "$HERDR" workspace report-metadata "$WS" \
      --source "$METADATA_SOURCE" \
      --clear-token "$CFG_TOKEN_NAME" >/dev/null 2>&1
    ;;
  rename)
    local orig="$STATE/orig/$(slug "$WS")"
    if [ -f "$orig" ]; then
      "$HERDR" workspace rename "$WS" "$(cat "$orig")" >/dev/null 2>&1
      rm -f "$orig" 2>/dev/null || :
    fi
    ;;
  esac
  rm -f "$STATE/applied/$(slug "$WS")" 2>/dev/null || :
}

# --- 本体 ---------------------------------------------------------------

run() {
  local branch number title label
  branch="$(current_branch)"
  if [ -z "$branch" ]; then
    # detached HEAD やリポジトリ外。貼ってあるラベルは消しておく。
    clear_label
    return 0
  fi

  # follow_branch でフォーカスのたびに走るので、前回と同じブランチなら何もしない。
  local applied="$STATE/applied/$(slug "$WS")"
  local prev=""
  [ -f "$applied" ] && prev="$(head -n 1 "$applied")"
  if [ "$MODE" = "event-pane-focused" ] && [ "$prev" = "$branch" ]; then
    return 0
  fi

  if ! number="$(extract_issue_number "$branch")"; then
    number="$(issue_from_pr)" || number=""
  fi
  if [ -z "$number" ]; then
    clear_label
    return 0
  fi

  if ! title="$(issue_title "$number")"; then
    note "issue #$number のタイトルを取得できなかった（gh の認証 / ネットワーク / issue の有無を確認）"
    return 0
  fi

  label="$(format_label "$CFG_LABEL_FORMAT" "$number" "$title" "$CFG_MAX_TITLE_LEN")" || {
    note "ラベルの整形に失敗した"
    return 0
  }

  apply_label "$label" || {
    note "herdr へのラベル反映に失敗した（workspace=$WS）"
    return 0
  }
  printf '%s' "$branch" >"$applied" 2>/dev/null || :
  printf '%s\n' "$label"
}

main() {
  require_cmd jq git
  load_config

  # follow_branch が off なら pane.focused では即座に何もしない。
  if [ "$MODE" = "event-pane-focused" ] && [ "$CFG_FOLLOW_BRANCH" != "true" ]; then
    exit 0
  fi

  if ! resolve_target; then
    case "$MODE" in
    event-*) exit 0 ;;
    *) die "スペースの文脈が取れない（herdr の中から実行すること）" ;;
    esac
  fi

  case "$MODE" in
  clear)
    clear_label
    printf 'cleared\n'
    ;;
  label | event-worktree-created | event-pane-focused)
    require_cmd gh
    run
    ;;
  *)
    die "不明なサブコマンド: $MODE"
    ;;
  esac
  exit 0
}

main "$@"
