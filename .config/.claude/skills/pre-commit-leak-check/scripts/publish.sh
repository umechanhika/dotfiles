#!/usr/bin/env bash
# publish.sh — git add/commit/push し、必要なら PR を作成し、CI が通ったらマージする。
# pre-commit-leak-check スキルの各段（commit・push・PR 作成・マージ）を、段ごとに 1 呼び出しで実行する。
#
# 使い方（commit モード — リークチェックが通った差分を、push せずにコミットする）:
#   publish.sh --mode commit --file <f1> [--file <f2> …] --message <msg>
#
# 使い方（merge モード — 現在のブランチの PR を、CI が全て通ったらマージする）:
#   publish.sh --mode merge [--merge-method merge|squash|rebase] [--allow-no-checks] [--dry-run]
#              [--settle-seconds <秒>] [--checks-timeout <秒>] [--poll-interval <秒>]
#              ※ 失敗した検査が 1 つでもあればマージしない。時間内に終わらなくてもマージしない。
#              ※ 検査が 1 つも無いときは、--allow-no-checks が無ければマージしない。
#              ※ --dry-run はマージの直前で止まる（検査の待ちと判定までは行う）。
#
# GitHub とのやり取りは、pr / commit-pr / merge のどれも REST API だけを使う（gh api）。
# GraphQL を使えない環境（クラウドのセッション）でも動く。
#
# 使い方（commit-* モード — コミットと push（と PR 作成）を続けて行う）:
#   publish.sh --mode commit-push --file <f1> [--file <f2> …] --message <msg> [--remote <r>]
#   publish.sh --mode commit-pr   --file <f1> [--file <f2> …] --message <msg> \
#              --title <t> [--body-file <path>] [--base <b>] [--remote <r>]
#              ※ --body-file 省略時は stdin から PR 本文を読む（ヒアドキュメント: <<'PRBODY' … PRBODY）。
#              ※ --message は $'subject\n\nCo-Authored-By: ...' 形式で複数行を渡す。
#
# 使い方（後方互換モード — commit 済みで push だけしたい場合）:
#   publish.sh --mode push [--remote <r>]
#   publish.sh --mode pr   --title <t> --body-file <path> [--base <b>] [--remote <r>]
#              ※ --body-file の中身には PR 規約フッター（🤖 Generated with ...）を含めておくこと。
#
# 重要: このスクリプトは必ず bash <path-to-script> の単一コマンドとして呼ぶこと。
#        cd / mktemp 等と && / ; / 改行で連結すると複合コマンド扱いで承認プロンプトが再発する。
#
# commit モード:   指定ファイルを git add → git commit して終わる。push しない。
# merge モード:    push も commit もしない。PR の先頭がローカルの HEAD と同じであることを確かめてから検査を待つ。
# commit-* モード: 指定ファイルを git add → git commit → push（→ PR）まで実行。
#                  git add -A / git add . は使わない。--file で指定されたファイルのみ。
# push/pr モード:  commit 済みの変更を push（→ PR）する。後方互換維持。
#
# 設計方針（CLAUDE.md「フォールバック禁止」に従う）:
# - 想定外は黙って継続せず、原因を出して非ゼロ終了する。push の --force 系は実装しない。
# - git add -A / git add . は使わない。--file で指定されたファイルのみをステージする。
# - gh auth switch はマシン全体のグローバル有効アカウントを変える。本スクリプトは単一シェル
#   実行なので「切替→確認→作成→復帰」は構造的にアトミック。さらに復帰は EXIT trap で無条件保証する。
#
# 終了コード: 2=引数不正 / 4=push 前提不備(remote/branch) / 5=PR 前提不備(GitHub/base/同一branch)
#             6=write 権限なし(PR 断念) / 7=push 失敗 / 8=PR 作成失敗
#             9=git add 失敗（ファイル不正・ステージ空） / 10=git commit 失敗
#             11=マージの前提不備（PR の先頭が HEAD と違う・ドラフト・未コミットの変更）
#             12=失敗した検査がある / 13=検査が時間内に終わらない / 14=検査が 1 つも無い
#             15=マージ失敗 / 16=検査の状態を読めない
set -euo pipefail

MODE="" ; TITLE="" ; BODY_FILE="" ; BASE="" ; REMOTE="" ; MESSAGE=""
MERGE_METHOD="merge" ; ALLOW_NO_CHECKS=0 ; DRY_RUN=0
SETTLE_SECONDS=90 ; CHECKS_TIMEOUT=1800 ; POLL_INTERVAL=20
FILES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)      MODE="${2:-}"; shift 2 ;;
    --file)      FILES+=("${2:-}"); shift 2 ;;
    --message)   MESSAGE="${2:-}"; shift 2 ;;
    --title)     TITLE="${2:-}"; shift 2 ;;
    --body-file) BODY_FILE="${2:-}"; shift 2 ;;
    --base)      BASE="${2:-}"; shift 2 ;;
    --remote)    REMOTE="${2:-}"; shift 2 ;;
    --merge-method)    MERGE_METHOD="${2:-}"; shift 2 ;;
    --settle-seconds)  SETTLE_SECONDS="${2:-}"; shift 2 ;;
    --checks-timeout)  CHECKS_TIMEOUT="${2:-}"; shift 2 ;;
    --poll-interval)   POLL_INTERVAL="${2:-}"; shift 2 ;;
    --allow-no-checks) ALLOW_NO_CHECKS=1; shift ;;
    --dry-run)         DRY_RUN=1; shift ;;
    *) echo "ERROR: 不明な引数: $1" >&2; exit 2 ;;
  esac
done

case "$MODE" in
  push|pr|commit|commit-push|commit-pr|merge) ;;
  *) echo "ERROR: --mode は commit / push / pr / commit-push / commit-pr / merge を指定してください。" >&2; exit 2 ;;
esac

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "ERROR: git リポジトリではありません。" >&2; exit 4
fi

# ===== commit フェーズ (commit-* モードのみ) =====
case "$MODE" in
  commit|commit-push|commit-pr)
    [ -n "$MESSAGE" ] || { echo "ERROR: --mode $MODE には --message が必要です。" >&2; exit 2; }
    [ "${#FILES[@]}" -gt 0 ] || {
      echo "ERROR: --mode $MODE には --file が 1 件以上必要です（git add -A / git add . は使わない）。" >&2; exit 2
    }

    # detached HEAD チェック（commit 前）
    _head="$(git rev-parse --abbrev-ref HEAD)"
    if [ "$_head" = "HEAD" ]; then
      echo "ERROR: detached HEAD です。commit できません。" >&2; exit 4
    fi

    # git add（指定ファイルのみ。git add -A / git add . は使わない）
    if ! git add -- "${FILES[@]}"; then
      echo "ERROR: git add に失敗しました。ファイルパスを確認してください。" >&2; exit 9
    fi

    # ステージ確認（変更なしでの commit は無意味なため中断）
    if git diff --staged --quiet; then
      echo "ERROR: git add 後もステージに変更がありません。対象ファイルが既にコミット済みか変更されていないか確認してください。" >&2; exit 9
    fi

    # git commit（メッセージは stdin 経由。$'...\n...' 形式の複数行対応）
    # --no-verify でフックをスキップしない。失敗時は原因修正後に再実行。
    if ! printf '%s\n' "$MESSAGE" | git commit -F -; then
      echo "ERROR: git commit に失敗しました（pre-commit フックが失敗した場合は原因を修正してから再実行してください。--no-verify は使いません）。" >&2; exit 10
    fi
    echo "COMMITTED: $(git rev-parse --short HEAD) $(git log -1 --format=%s)"
    ;;
esac

if [ "$MODE" = "commit" ]; then
  exit 0
fi

# ===== merge モード（push も commit もしない。検査が全て通ったときだけマージする）=====
if [ "$MODE" = "merge" ]; then
  case "$MERGE_METHOD" in
    merge|squash|rebase) ;;
    *) echo "ERROR: --merge-method は merge / squash / rebase を指定してください。" >&2; exit 2 ;;
  esac
  for _v in "$SETTLE_SECONDS" "$CHECKS_TIMEOUT" "$POLL_INTERVAL"; do
    case "$_v" in
      ''|*[!0-9]*) echo "ERROR: --settle-seconds / --checks-timeout / --poll-interval は 0 以上の整数で指定してください。" >&2; exit 2 ;;
    esac
  done

  branch="$(git rev-parse --abbrev-ref HEAD)"
  if [ "$branch" = "HEAD" ]; then
    echo "ERROR: detached HEAD です。どの PR をマージするか決まりません。" >&2; exit 4
  fi
  # 未コミットの変更が残っていると、PR に入っていない作業を置いたままマージすることになる
  if ! git diff --quiet || ! git diff --staged --quiet; then
    echo "ERROR: 未コミットの変更があります。PR に入れるか取り消すかを決めてから再実行してください。" >&2; exit 11
  fi
  sha="$(git rev-parse HEAD)"

  if ! slug="$(gh api 'repos/{owner}/{repo}' -q .full_name 2>&1)"; then
    echo "ERROR: この remote を GitHub のリポジトリとして解決できないか、gh が未認証です:" >&2
    printf '%s\n' "$slug" >&2; exit 5
  fi
  owner="${slug%%/*}"

  if ! prs="$(gh api -X GET "repos/$slug/pulls" -f state=open -f head="$owner:$branch" -f per_page=100 \
        -q '.[] | [(.number|tostring), .head.sha, (.draft|tostring), .html_url] | @tsv' 2>&1)"; then
    echo "ERROR: PR の一覧を読めません:" >&2
    printf '%s\n' "$prs" >&2; exit 5
  fi
  n_pr="$(printf '%s\n' "$prs" | grep -c '^.' || true)"
  if [ "$n_pr" -eq 0 ]; then
    echo "ERROR: ブランチ '$branch' の open な PR がありません。先に PR を作成してください。" >&2; exit 5
  elif [ "$n_pr" -gt 1 ]; then
    echo "ERROR: ブランチ '$branch' の open な PR が $n_pr 件あります。どれをマージするか決まりません:" >&2
    printf '%s\n' "$prs" >&2; exit 5
  fi
  IFS=$'\t' read -r pr_number pr_sha pr_draft pr_url <<<"$prs"

  if [ "$pr_sha" != "$sha" ]; then
    echo "ERROR: PR の先頭($pr_sha)がローカルの HEAD($sha)と違います。push していないコミットがあるか、remote が先に進んでいます。" >&2
    exit 11
  fi
  if [ "$pr_draft" != "false" ]; then
    echo "ERROR: PR がドラフトです。マージしません: $pr_url" >&2; exit 11
  fi
  echo "PR: $pr_url (head=$sha)"

  # 検査を 1 行ずつ「名前<TAB>状態」に揃える。状態は pass / fail:<理由> / pending:<理由>
  read_checks() {
    local runs statuses
    if ! runs="$(gh api -X GET "repos/$slug/commits/$sha/check-runs" -f per_page=100 \
          -q '(.total_count|tostring), (.check_runs[] | [.name, .status, (.conclusion // "none")] | @tsv)' 2>&1)"; then
      echo "ERROR: check-runs を読めません:" >&2; printf '%s\n' "$runs" >&2; return 1
    fi
    if ! statuses="$(gh api -X GET "repos/$slug/commits/$sha/status" -f per_page=100 \
          -q '(.total_count|tostring), (.statuses[] | [.context, .state] | @tsv)' 2>&1)"; then
      echo "ERROR: コミットの状態を読めません:" >&2; printf '%s\n' "$statuses" >&2; return 1
    fi
    local n_runs n_statuses
    n_runs="$(printf '%s\n' "$runs" | head -1)"
    n_statuses="$(printf '%s\n' "$statuses" | head -1)"
    case "$n_runs$n_statuses" in
      ''|*[!0-9]*) echo "ERROR: 検査の件数を読めません: runs='$n_runs' statuses='$n_statuses'" >&2; return 1 ;;
    esac
    # 1 ページ（100 件）に収まらないときは、見えていない検査があるので判定しない
    if [ "$n_runs" -gt 100 ] || [ "$n_statuses" -gt 100 ]; then
      echo "ERROR: 検査が 100 件を超えています（runs=$n_runs statuses=$n_statuses）。全件を読めないので判定しません。" >&2; return 1
    fi
    local name st concl
    while IFS=$'\t' read -r name st concl; do
      [ -n "$name" ] || continue
      if [ "$st" != "completed" ]; then
        printf '%s\tpending:%s\n' "$name" "$st"
      else
        case "$concl" in
          success|neutral|skipped) printf '%s\tpass\n' "$name" ;;
          *) printf '%s\tfail:%s\n' "$name" "$concl" ;;
        esac
      fi
    done < <(printf '%s\n' "$runs" | tail -n +2)
    while IFS=$'\t' read -r name st; do
      [ -n "$name" ] || continue
      case "$st" in
        success) printf '%s\tpass\n' "$name" ;;
        pending) printf '%s\tpending:%s\n' "$name" "$st" ;;
        *) printf '%s\tfail:%s\n' "$name" "$st" ;;
      esac
    done < <(printf '%s\n' "$statuses" | tail -n +2)
  }

  start="$(date +%s)"
  last_summary=""
  while :; do
    if ! checks="$(read_checks)"; then
      exit 16
    fi
    total="$(printf '%s\n' "$checks" | grep -c '^.' || true)"
    failed="$(printf '%s\n' "$checks" | awk -F'\t' '$2 ~ /^fail:/' || true)"
    pending="$(printf '%s\n' "$checks" | awk -F'\t' '$2 ~ /^pending:/' || true)"
    n_pending="$(printf '%s\n' "$pending" | grep -c '^.' || true)"
    elapsed=$(( $(date +%s) - start ))

    if [ -n "$failed" ]; then
      echo "ERROR: 失敗した検査があります。マージしません:" >&2
      printf '%s\n' "$failed" >&2; exit 12
    fi

    summary="CHECKS: total=$total pending=$n_pending"
    if [ "$summary" != "$last_summary" ]; then
      echo "$summary"; last_summary="$summary"
    fi

    # 検査は PR 作成の少し後から登録されるので、落ち着くまでは「全て通った」「1 つも無い」と決めない
    if [ "$n_pending" -eq 0 ] && [ "$elapsed" -ge "$SETTLE_SECONDS" ]; then
      if [ "$total" -gt 0 ]; then
        break
      fi
      if [ "$ALLOW_NO_CHECKS" = "1" ]; then
        echo "NO_CHECKS: 検査が 1 つも登録されていません（--allow-no-checks 指定のため続行）。"
        break
      fi
      echo "ERROR: 検査が 1 つも登録されていません。CI が通ったことを確かめられないのでマージしません。" >&2
      echo "この変更で CI が走らないことを確かめたうえでなら、--allow-no-checks を付けて再実行できます。" >&2
      exit 14
    fi

    if [ "$elapsed" -ge "$CHECKS_TIMEOUT" ]; then
      echo "ERROR: 検査が ${CHECKS_TIMEOUT} 秒以内に終わりませんでした。マージしません:" >&2
      printf '%s\n' "$pending" >&2; exit 13
    fi
    sleep "$POLL_INTERVAL"
  done

  if [ "$total" -gt 0 ]; then
    echo "CHECKS_PASSED: $total 件"
  fi
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY_RUN: マージの直前で止めました（method=$MERGE_METHOD）: $pr_url"
    exit 0
  fi

  # sha を渡すので、待っている間に PR の先頭が変わっていたら GitHub 側が拒否する
  if ! merged="$(gh api -X PUT "repos/$slug/pulls/$pr_number/merge" -f sha="$sha" -f merge_method="$MERGE_METHOD" \
        -q '[(.merged|tostring), .sha] | @tsv' 2>&1)"; then
    echo "ERROR: マージに失敗しました（リトライ・回避はしません）:" >&2
    printf '%s\n' "$merged" >&2; exit 15
  fi
  IFS=$'\t' read -r merged_flag merge_sha <<<"$merged"
  if [ "$merged_flag" != "true" ]; then
    echo "ERROR: マージされたことを確かめられません: $merged" >&2; exit 15
  fi
  echo "MERGED: $pr_url (merge_commit=$merge_sha method=$MERGE_METHOD)"
  exit 0
fi

# ---- remote 決定 ----
if [ -z "$REMOTE" ]; then
  remotes="$(git remote)"
  n="$(printf '%s\n' "$remotes" | grep -c '^.' || true)"
  if [ "$n" -eq 0 ]; then
    echo "ERROR: push 先 remote が設定されていません。git remote add origin <URL> で追加してください。" >&2
    exit 4
  elif [ "$n" -eq 1 ]; then
    REMOTE="$remotes"
  elif printf '%s\n' "$remotes" | grep -qx 'origin'; then
    REMOTE="origin"
  else
    echo "ERROR: 複数 remote があり origin がありません。--remote <name> を指定してください。" >&2
    echo "候補: $(printf '%s ' $remotes)" >&2
    exit 4
  fi
fi
git remote get-url "$REMOTE" >/dev/null 2>&1 || { echo "ERROR: remote '$REMOTE' は存在しません。" >&2; exit 4; }

branch="$(git rev-parse --abbrev-ref HEAD)"
if [ "$branch" = "HEAD" ]; then
  echo "ERROR: detached HEAD です。push できません。" >&2; exit 4
fi

# ---- upstream 判定して push ----
if git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1; then
  if ! push_out="$(git push 2>&1)"; then
    echo "ERROR: push に失敗しました（--force は行いません。git pull --rebase 等の方針を判断してください）:" >&2
    printf '%s\n' "$push_out" >&2; exit 7
  fi
else
  if ! push_out="$(git push -u "$REMOTE" "$branch" 2>&1)"; then
    echo "ERROR: push に失敗しました（--force は行いません）:" >&2
    printf '%s\n' "$push_out" >&2; exit 7
  fi
fi
printf '%s\n' "$push_out"
echo "PUSHED: $REMOTE/$branch"

if [ "$MODE" = "push" ] || [ "$MODE" = "commit-push" ]; then
  exit 0
fi

# ===== ここから PR (mode=pr / commit-pr) =====
[ -n "$TITLE" ] || { echo "ERROR: --mode $MODE には --title が必要です。" >&2; exit 2; }

# EXIT trap（PR 本文一時ファイル削除 + gh アカウント復帰）
BODY_TMP=""
SWITCHED=0
ORIG=""
_cleanup() {
  [ -n "${BODY_TMP:-}" ] && rm -f "$BODY_TMP" || true
  [ "${SWITCHED:-0}" = "1" ] && [ -n "${ORIG:-}" ] && gh auth switch --user "$ORIG" >/dev/null 2>&1 || true
}
trap _cleanup EXIT

# PR 本文: --body-file 指定 or stdin から読む
if [ -n "$BODY_FILE" ]; then
  [ -f "$BODY_FILE" ] || { echo "ERROR: body-file が見つかりません: $BODY_FILE" >&2; exit 2; }
else
  # stdin から読む（ヒアドキュメント対応。tty 直実行は不可）
  if [ -t 0 ]; then
    echo "ERROR: --mode $MODE で --body-file 省略時は stdin に PR 本文をパイプ / ヒアドキュメントで渡してください（tty では読めません）。" >&2; exit 2
  fi
  BODY_TMP="$(mktemp)"
  cat > "$BODY_TMP"
  BODY_FILE="$BODY_TMP"
fi

# GitHub として解決でき、かつ gh 認証済みか（URL 文字列一致では判定しない）。
# REST API だけを使う。GraphQL を使えない環境（クラウドのセッション）でも同じに動かすため。
read_repo() {  # 標準出力に「owner/repo<TAB>デフォルトブランチ<TAB>push できるか(true/false)」
  gh api 'repos/{owner}/{repo}' -q '[.full_name, .default_branch, (.permissions.push|tostring)] | @tsv'
}
if ! repo_info="$(read_repo 2>&1)"; then
  echo "ERROR: この remote は GitHub として解決できないか gh が未認証です。PR は作成しません:" >&2
  printf '%s\n' "$repo_info" >&2
  echo "push までは完了しています（上記 push 出力の Create PR URL から Web で作成してください）。" >&2
  exit 5
fi
IFS=$'\t' read -r slug default_branch can_push <<<"$repo_info"
owner="${slug%%/*}"
if [ -z "$slug" ] || [ -z "$default_branch" ]; then
  echo "ERROR: リポジトリの情報を読めません: $repo_info" >&2; exit 5
fi

# base 決定（指定が無ければデフォルトブランチ）
if [ -z "$BASE" ]; then
  BASE="$default_branch"
fi

if [ "$branch" = "$BASE" ]; then
  echo "ERROR: 現在のブランチ($branch)が base と同一です。PR を作成できません。" >&2; exit 5
fi

# 既存 open PR があれば新規作成しない
if ! existing="$(gh api -X GET "repos/$slug/pulls" -f state=open -f head="$owner:$branch" -f per_page=100 \
      -q '.[0].html_url // empty' 2>&1)"; then
  echo "ERROR: 既存の PR を調べられません。PR は作成しません:" >&2
  printf '%s\n' "$existing" >&2; exit 5
fi
if [ -n "$existing" ]; then
  echo "EXISTING_PR: $existing"
  open "$existing" 2>/dev/null || true
  exit 0
fi

# ---- 権限確認（不足なら write 権限のあるアカウントへ一時切替。EXIT trap で無条件復帰）----
ORIG="$(gh auth status --active 2>/dev/null | grep -i 'logged in' | grep -oE 'account [^ ]+' | awk '{print $2}' | head -1 || true)"

create_pr() {  # 標準出力に PR URL を返す
  gh api "repos/$slug/pulls" -f title="$TITLE" -f head="$branch" -f base="$BASE" -F body=@"$BODY_FILE" -q .html_url
}

if [ "$can_push" = "true" ]; then
  if ! PR_URL="$(create_pr)"; then
    echo "ERROR: PR 作成に失敗しました（リトライ・回避はしません）。" >&2; exit 8
  fi
  echo "PR_CREATED: $PR_URL"
  open "$PR_URL" 2>/dev/null || true
  exit 0
fi

# 権限不足 → owner を優先しつつ、ログイン済みの他アカウントを試す
all_accts="$(gh auth status 2>/dev/null | grep -i 'logged in' | grep -oE 'account [^ ]+' | awk '{print $2}' || true)"
# owner を先頭に並べ、ORIG を除外して候補リスト化
candidates=""
[ -n "$owner" ] && [ "$owner" != "$ORIG" ] && candidates="$owner"
for a in $all_accts; do
  [ "$a" = "$ORIG" ] && continue
  [ "$a" = "$owner" ] && continue
  candidates="$candidates $a"
done

for acct in $candidates; do
  [ -z "$acct" ] && continue
  gh auth switch --user "$acct" >/dev/null 2>&1 || continue
  SWITCHED=1
  # そのアカウントからリポジトリが見えないときは、権限なしとして次の候補へ進む
  p="$(read_repo 2>/dev/null | cut -f3 || true)"
  if [ "$p" = "true" ]; then
    if ! PR_URL="$(create_pr)"; then
      echo "ERROR: PR 作成に失敗しました（account=$acct）。" >&2; exit 8
    fi
    SWITCHED=0   # 成功時点で SWITCHED をリセット（trap の二重復帰を防ぐ）
    gh auth switch --user "$ORIG" >/dev/null 2>&1 || true  # 即復帰
    echo "PR_CREATED: $PR_URL"
    echo "PR_ACCOUNT: created=$acct restored=$ORIG"
    open "$PR_URL" 2>/dev/null || true
    exit 0
  fi
done

# どのアカウントにも write 権限なし → 復帰は trap が行う。push までで停止。
echo "ERROR: ログイン済みのどのアカウントにも '$slug' への write 権限がありません。" >&2
echo "PR は作成できません。上記 push 出力の Create PR URL から Web で作成してください。" >&2
exit 6
