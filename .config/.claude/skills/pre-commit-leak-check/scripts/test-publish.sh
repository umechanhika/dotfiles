#!/usr/bin/env bash
# test-publish.sh — publish.sh の commit・pr・merge の各モードを確かめる。
#
# 使い方: bash test-publish.sh
#
# GitHub には触らない。gh を差し替え用のスクリプトに置き換え、用意した JSON を返させる。
# 差し替えの gh は、publish.sh が -q に渡した jq の式をそのまま適用するので、式の誤りもここで落ちる。
# 必要なもの: git, jq
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PUBLISH="$HERE/publish.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v jq >/dev/null || { echo "jq が必要です" >&2; exit 1; }

# ---- 差し替え用の gh ----
# $STUB_DIR に置いた JSON を返す。check-runs と status は呼ばれるたびに .1 .2 … と進み、最後の 1 つを繰り返す。
# ログイン中のアカウントは $STUB_DIR/accounts（1 行 1 件）、有効なアカウントは $STUB_DIR/current に持つ。
# $STUB_DIR/repo.<アカウント> があれば、そのアカウントから見たリポジトリとして返す。
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
current=""
[ -f "$STUB_DIR/current" ] && current="$(cat "$STUB_DIR/current")"
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
  [ -f "$STUB_DIR/accounts" ] || exit 1
  while IFS= read -r acct; do
    if [ "${3:-}" = "--active" ] && [ "$acct" != "$current" ]; then continue; fi
    echo "  ✓ Logged in to github.com account $acct (keyring)"
  done < "$STUB_DIR/accounts"
  exit 0
fi
if [ "$1" = "auth" ] && [ "$2" = "switch" ] && [ "$3" = "--user" ]; then
  grep -qx "$4" "$STUB_DIR/accounts" || exit 1
  echo "$4" > "$STUB_DIR/current"
  echo "SWITCH $4" >> "$STUB_DIR/calls"
  exit 0
fi
[ "$1" = "api" ] || { echo "stub gh: 想定外の呼び出し: $*" >&2; exit 97; }
shift
method=""; path=""; query=""; fields=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -q) query="$2"; shift 2 ;;
    -f) fields="$fields $2"; shift 2 ;;
    -F) case "$2" in
          body=@*) cp "${2#body=@}" "$STUB_DIR/body"; fields="$fields body=@" ;;
          *) fields="$fields $2" ;;
        esac; shift 2 ;;
    *)  path="$1"; shift ;;
  esac
done
# 本物の gh と同じく、メソッドの指定が無ければ、項目があるとき POST、無いとき GET
if [ -z "$method" ]; then
  if [ -n "$fields" ]; then method="POST"; else method="GET"; fi
fi
echo "$method $path$fields" >> "$STUB_DIR/calls"

next_in_sequence() {  # $1=名前。$STUB_DIR/<名前>.<n> を順に返す
  local n=1
  [ -f "$STUB_DIR/$1.count" ] && n=$(( $(cat "$STUB_DIR/$1.count") + 1 ))
  [ -f "$STUB_DIR/$1.$n" ] || n=$(( n - 1 ))
  echo "$n" > "$STUB_DIR/$1.count"
  echo "$STUB_DIR/$1.$n"
}

case "$method $path" in
  "GET repos/{owner}/{repo}")
    file="$STUB_DIR/repo"
    [ -n "$current" ] && [ -f "$STUB_DIR/repo.$current" ] && file="$STUB_DIR/repo.$current" ;;
  "POST repos/o/r/pulls")
    if [ -f "$STUB_DIR/create-fails" ]; then echo "HTTP 422: Validation Failed" >&2; exit 1; fi
    file="$STUB_DIR/created" ;;
  "GET repos/o/r/pulls")                file="$STUB_DIR/pulls" ;;
  "GET repos/o/r/commits/"*"/check-runs") file="$(next_in_sequence check-runs)" ;;
  "GET repos/o/r/commits/"*"/status")   file="$(next_in_sequence status)" ;;
  "PUT repos/o/r/pulls/7/merge")
    if [ -f "$STUB_DIR/merge-fails" ]; then echo "HTTP 405: Pull Request is not mergeable" >&2; exit 1; fi
    file="$STUB_DIR/merge" ;;
  *) echo "stub gh: 想定外のパス: $method $path" >&2; exit 98 ;;
esac
[ -f "$file" ] || { echo "stub gh: 応答が用意されていません: $file" >&2; exit 99; }
if [ -n "$query" ]; then jq -r "$query" "$file"; else cat "$file"; fi
STUB
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

# ---- 道具 ----
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
ng()   { FAIL=$((FAIL+1)); echo "FAIL - $1"; [ -z "${2:-}" ] || printf '       %s\n' "$2"; }

new_repo() {  # 1 コミットだけある作業用リポジトリを作り、その場所へ移る
  REPO="$WORK/repo-$RANDOM$RANDOM"
  git init -q -b work "$REPO"
  cd "$REPO"
  git config user.email test@example.com
  git config user.name test
  git config commit.gpgsign false
  git config push.negotiate false
  echo base > base.txt
  git add base.txt
  git commit -q -m base
  SHA="$(git rev-parse HEAD)"
}

new_stub() {  # 既定の応答: open な PR が 1 件、先頭は HEAD、ドラフトではない
  STUB_DIR="$WORK/stub-$RANDOM$RANDOM"; export STUB_DIR
  mkdir -p "$STUB_DIR"
  : > "$STUB_DIR/calls"
  repo_json true > "$STUB_DIR/repo"
  echo '{"html_url":"https://example.test/o/r/pull/8"}' > "$STUB_DIR/created"
  pulls "$SHA" false
  runs '[]'
  statuses '[]'
  echo '{"merged":true,"sha":"mergedsha"}' > "$STUB_DIR/merge"
}
repo_json() { echo "{\"full_name\":\"o/r\",\"default_branch\":\"main\",\"permissions\":{\"push\":$1}}"; }
with_remote() {  # push 先になる空の remote を付け、main を置いてから作業ブランチに移る
  git init -q --bare "$REPO.remote"
  git remote add origin "$REPO.remote"
  git push -q origin work:main
  git checkout -q -b feature
  echo change > change.txt
  git add change.txt
  git commit -q -m change
}
pr() {  # publish.sh --mode pr を回し、出力を OUT、終了コードを RC に入れる
  set +e
  OUT="$(printf 'PR の本文\n' | bash "$PUBLISH" --mode pr --title "題名" "$@" 2>&1)"
  RC=$?
  set -e
}
created()  { grep -q '^POST repos/o/r/pulls' "$STUB_DIR/calls"; }
expect_pr() {  # $1=名前 $2=期待する終了コード $3=yes なら PR を作ったこと、no なら作っていないことを確かめる
  local did=no
  if created; then did=yes; fi
  if [ "$RC" = "$2" ] && [ "$did" = "$3" ]; then ok "$1"; else ng "$1" "rc=$RC（期待 $2） 作成=$did（期待 $3） 出力: $OUT"; fi
}
pulls()    { echo "[{\"number\":7,\"head\":{\"sha\":\"$1\"},\"draft\":$2,\"html_url\":\"https://example.test/o/r/pull/7\"}]" > "$STUB_DIR/pulls"; }
runs()     { local i=1; for r in "$@"; do echo "{\"total_count\":$(echo "$r" | jq length),\"check_runs\":$r}" > "$STUB_DIR/check-runs.$i"; i=$((i+1)); done; }
statuses() { local i=1; for r in "$@"; do echo "{\"total_count\":$(echo "$r" | jq length),\"statuses\":$r}" > "$STUB_DIR/status.$i"; i=$((i+1)); done; }
run_ok='[{"name":"unit","status":"completed","conclusion":"success"},{"name":"skipped job","status":"completed","conclusion":"skipped"}]'
run_ng='[{"name":"unit","status":"completed","conclusion":"success"},{"name":"lint","status":"completed","conclusion":"failure"}]'
run_wait='[{"name":"unit","status":"in_progress","conclusion":null}]'

merge() {  # publish.sh --mode merge を待ち時間なしで回し、出力を OUT、終了コードを RC に入れる
  set +e
  OUT="$(bash "$PUBLISH" --mode merge --settle-seconds 0 --poll-interval 0 "$@" 2>&1)"
  RC=$?
  set -e
}
merged()     { grep -q '^PUT repos/o/r/pulls/7/merge' "$STUB_DIR/calls"; }
expect() {  # $1=名前 $2=期待する終了コード $3=yes ならマージされたこと、no ならされていないことを確かめる
  local did=no
  if merged; then did=yes; fi
  if [ "$RC" = "$2" ] && [ "$did" = "$3" ]; then ok "$1"; else ng "$1" "rc=$RC（期待 $2） マージ=$did（期待 $3） 出力: $OUT"; fi
}

# ---- commit モード ----
new_repo
echo a > a.txt; echo b > b.txt
set +e
OUT="$(bash "$PUBLISH" --mode commit --file a.txt --message $'add a\n\ntrailer: x' 2>&1)"; RC=$?
set -e
if [ "$RC" = 0 ] && [ "$(git log -1 --format=%s)" = "add a" ] && [ "$(git log -1 --format=%b)" = "trailer: x" ] \
   && [ "$(git show --name-only --format= HEAD)" = "a.txt" ] && [ "$(git status --porcelain)" = "?? b.txt" ]; then
  ok "commit: 指定したファイルだけをコミットし、ほかは触らない"
else
  ng "commit: 指定したファイルだけをコミットし、ほかは触らない" "rc=$RC 出力: $OUT"
fi
# remote が無いリポジトリで成功した = push していない
if echo "$OUT" | grep -q '^COMMITTED: ' && ! echo "$OUT" | grep -q 'PUSHED'; then
  ok "commit: push しない"
else
  ng "commit: push しない" "$OUT"
fi
set +e
OUT="$(bash "$PUBLISH" --mode commit --message x 2>&1)"; RC=$?
set -e
if [ "$RC" = 2 ]; then ok "commit: --file が無ければ止まる"; else ng "commit: --file が無ければ止まる" "rc=$RC"; fi
set +e
OUT="$(bash "$PUBLISH" --mode commit --file a.txt --message x 2>&1)"; RC=$?
set -e
if [ "$RC" = 9 ]; then ok "commit: 変更が無ければ止まる"; else ng "commit: 変更が無ければ止まる" "rc=$RC"; fi

# ---- pr モード ----
new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"
pr
expect_pr "pr: push して PR を作る" 0 yes
if grep -q '^POST repos/o/r/pulls title=題名 head=feature base=main body=@$' "$STUB_DIR/calls" \
   && [ "$(cat "$STUB_DIR/body")" = "PR の本文" ] && echo "$OUT" | grep -q '^PR_CREATED: https://example.test/o/r/pull/8$'; then
  ok "pr: 題名・ブランチ・デフォルトブランチ・本文を渡し、作った PR の URL を返す"
else
  ng "pr: 題名・ブランチ・デフォルトブランチ・本文を渡し、作った PR の URL を返す" "$(cat "$STUB_DIR/calls") / $OUT"
fi
if [ "$(git -C "$REPO.remote" rev-parse feature)" = "$(git rev-parse HEAD)" ]; then
  ok "pr: 先に push している"
else
  ng "pr: 先に push している"
fi
if grep -qi 'graphql\|repo view' "$STUB_DIR/calls"; then ng "pr: REST API だけを使う" "$(cat "$STUB_DIR/calls")"; else ok "pr: REST API だけを使う"; fi

new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"
pr --base develop
if grep -q 'base=develop' "$STUB_DIR/calls"; then ok "pr: base を指定できる"; else ng "pr: base を指定できる" "$(cat "$STUB_DIR/calls")"; fi

new_repo; new_stub; with_remote
pr
expect_pr "pr: 既に open な PR があれば作らない" 0 no
if echo "$OUT" | grep -q '^EXISTING_PR: https://example.test/o/r/pull/7$'; then ok "pr: 既にある PR の URL を返す"; else ng "pr: 既にある PR の URL を返す" "$OUT"; fi

new_repo; new_stub; with_remote; rm "$STUB_DIR/repo"
pr
expect_pr "pr: GitHub のリポジトリとして解決できなければ作らない" 5 no

new_repo; new_stub; with_remote; rm "$STUB_DIR/pulls"
pr
expect_pr "pr: 既存の PR を調べられなければ作らない" 5 no

new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"; git checkout -q -b main
pr
expect_pr "pr: ブランチが base と同じなら作らない" 5 no

new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"; touch "$STUB_DIR/create-fails"
pr
if [ "$RC" = 8 ]; then ok "pr: 作成を拒否されたら失敗として終わる"; else ng "pr: 作成を拒否されたら失敗として終わる" "rc=$RC $OUT"; fi

# 有効なアカウントに権限が無く、別のログイン済みアカウントにあるとき
new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"
printf 'reader\nwriter\n' > "$STUB_DIR/accounts"; echo reader > "$STUB_DIR/current"
repo_json false > "$STUB_DIR/repo"; repo_json true > "$STUB_DIR/repo.writer"
pr
expect_pr "pr: 権限のある別アカウントに切り替えて作る" 0 yes
if [ "$(cat "$STUB_DIR/current")" = "reader" ] && echo "$OUT" | grep -q '^PR_ACCOUNT: created=writer restored=reader$'; then
  ok "pr: 作った後に元のアカウントへ戻す"
else
  ng "pr: 作った後に元のアカウントへ戻す" "current=$(cat "$STUB_DIR/current") $OUT"
fi

# どのアカウントにも権限が無いとき
new_repo; new_stub; with_remote; echo '[]' > "$STUB_DIR/pulls"
printf 'reader\nother\n' > "$STUB_DIR/accounts"; echo reader > "$STUB_DIR/current"
repo_json false > "$STUB_DIR/repo"
pr
expect_pr "pr: どのアカウントにも権限が無ければ作らない" 6 no
if [ "$(cat "$STUB_DIR/current")" = "reader" ]; then ok "pr: 作れなかったときも元のアカウントへ戻す"; else ng "pr: 作れなかったときも元のアカウントへ戻す" "current=$(cat "$STUB_DIR/current")"; fi

# ---- merge モード ----
new_repo; new_stub; runs "$run_ok"; statuses '[{"context":"mac","state":"success"}]'
merge
expect "merge: 検査が全て通ればマージする" 0 yes
if grep -q "^PUT repos/o/r/pulls/7/merge sha=$SHA merge_method=merge\$" "$STUB_DIR/calls"; then
  ok "merge: 確かめたコミットと既定の方式（merge）を指定してマージする"
else
  ng "merge: 確かめたコミットと既定の方式（merge）を指定してマージする" "$(cat "$STUB_DIR/calls")"
fi

new_repo; new_stub; runs "$run_ok"
merge --merge-method squash
if grep -q "merge_method=squash\$" "$STUB_DIR/calls"; then ok "merge: 方式を指定できる"; else ng "merge: 方式を指定できる" "$(cat "$STUB_DIR/calls")"; fi

new_repo; new_stub; runs "$run_ok"
merge --merge-method fast
expect "merge: 知らない方式は止まる" 2 no

new_repo; new_stub; runs "$run_ng"
merge
expect "merge: 失敗した検査があればマージしない" 12 no

new_repo; new_stub; runs "$run_ok"; statuses '[{"context":"mac","state":"failure"}]'
merge
expect "merge: コミットの状態が失敗ならマージしない" 12 no

new_repo; new_stub; runs "$run_ok"; statuses '[{"context":"mac","state":"error"}]'
merge
expect "merge: コミットの状態がエラーならマージしない" 12 no

new_repo; new_stub; runs '[{"name":"unit","status":"completed","conclusion":"cancelled"}]'
merge
expect "merge: 取り消された検査は通ったと見なさない" 12 no

new_repo; new_stub; runs "$run_wait" "$run_wait" "$run_ok"
merge
expect "merge: 終わっていない検査を待ってからマージする" 0 yes

new_repo; new_stub; runs "$run_wait" "$run_ng"
merge
expect "merge: 待った末に失敗したらマージしない" 12 no

new_repo; new_stub; runs "$run_ok"; statuses '[{"context":"mac","state":"pending"}]' '[{"context":"mac","state":"success"}]'
merge
expect "merge: 終わっていないコミットの状態を待ってからマージする" 0 yes

new_repo; new_stub; runs "$run_wait"
merge --checks-timeout 0
expect "merge: 時間内に終わらなければマージしない" 13 no

new_repo; new_stub
merge
expect "merge: 検査が 1 つも無ければマージしない" 14 no

new_repo; new_stub
merge --allow-no-checks
expect "merge: 検査が無くても --allow-no-checks ならマージする" 0 yes

new_repo; new_stub; runs "$run_ng"
merge --allow-no-checks
expect "merge: --allow-no-checks でも失敗した検査があればマージしない" 12 no

# 検査がまだ登録されていない間（落ち着くまで）は、通ったとも無いとも決めない
new_repo; new_stub; runs '[]' "$run_ng"
set +e
OUT="$(bash "$PUBLISH" --mode merge --settle-seconds 2 --poll-interval 1 --allow-no-checks 2>&1)"; RC=$?
set -e
expect "merge: 落ち着くまでは「検査が無い」と決めない" 12 no

new_repo; new_stub; runs "$run_ok"
merge --dry-run
expect "merge: --dry-run はマージの直前で止まる" 0 no

new_repo; new_stub; runs "$run_ok"; pulls 0000000000000000000000000000000000000000 false
merge
expect "merge: PR の先頭が HEAD と違えばマージしない" 11 no

new_repo; new_stub; runs "$run_ok"; pulls "$SHA" true
merge
expect "merge: ドラフトの PR はマージしない" 11 no

new_repo; new_stub; runs "$run_ok"; echo '[]' > "$STUB_DIR/pulls"
merge
expect "merge: PR が無ければ止まる" 5 no

new_repo; new_stub; runs "$run_ok"; echo changed > base.txt
merge
expect "merge: 未コミットの変更があればマージしない" 11 no

new_repo; new_stub; runs "$run_ok"; touch "$STUB_DIR/merge-fails"
merge
if [ "$RC" = 15 ]; then ok "merge: マージを拒否されたら失敗として終わる"; else ng "merge: マージを拒否されたら失敗として終わる" "rc=$RC $OUT"; fi

new_repo; new_stub; runs "$run_ok"; echo '{"merged":false,"sha":null}' > "$STUB_DIR/merge"
merge
if [ "$RC" = 15 ]; then ok "merge: マージされたと返らなければ失敗として終わる"; else ng "merge: マージされたと返らなければ失敗として終わる" "rc=$RC $OUT"; fi

new_repo; new_stub; echo '{"total_count":101,"check_runs":[]}' > "$STUB_DIR/check-runs.1"
merge
expect "merge: 検査が 100 件を超えたら判定しない" 16 no

new_repo; new_stub; rm "$STUB_DIR/status.1"
merge
expect "merge: 検査の状態を読めなければマージしない" 16 no

echo
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
