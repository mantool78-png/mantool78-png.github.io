#!/usr/bin/env bash
# Локальные сценарии dispatch_next.sh с поддельным gh. Сеть не нужна.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
script="$root/.github/scripts/dispatch_next.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state=${GH_FAKE_STATE:?}
cmd="$1"
if [ "$cmd" = "workflow" ]; then
  result=$(head -n 1 "$state/dispatch_results")
  if [ -s "$state/dispatch_results" ]; then
    tail -n +2 "$state/dispatch_results" >"$state/dispatch_results.next"
    mv "$state/dispatch_results.next" "$state/dispatch_results"
  fi
  printf '%s\n' "$result" >>"$state/dispatch_log"
  case "$result" in
    ok)
      n=$(wc -l <"$state/runs.jsonl")
      created=$(date -u -d "+${n} seconds" +%Y-%m-%dT%H:%M:%SZ)
      status=$(head -n 1 "$state/next_status")
      if [ -s "$state/next_status" ]; then
        tail -n +2 "$state/next_status" >"$state/next_status.next"
        mv "$state/next_status.next" "$state/next_status"
      fi
      conclusion=""
      if [ "$status" = "startup_failure" ]; then
        conclusion="startup_failure"
        status="completed"
      fi
      id=$((1000 + n))
      printf '%s\n' "{\"databaseId\":$id,\"createdAt\":\"$created\",\"status\":\"$status\",\"conclusion\":\"$conclusion\",\"event\":\"workflow_dispatch\"}" >>"$state/runs.jsonl"
      ;;
    fail500)
      echo "could not create workflow dispatch event: HTTP 500" >&2
      exit 1
      ;;
    fail422)
      echo "could not create workflow dispatch event: HTTP 422" >&2
      exit 1
      ;;
    *)
      echo "unknown dispatch result: ${result:-empty}" >&2
      exit 1
      ;;
  esac
  exit 0
fi

if [ "$cmd" = "run" ]; then
  jqprog=""
  prev=""
  for arg in "$@"; do
    if [ "$prev" = "--jq" ]; then
      jqprog=$arg
    fi
    prev=$arg
  done
  if [ -s "$state/runs.jsonl" ]; then
    json=$(jq -s '.' "$state/runs.jsonl")
  else
    json='[]'
  fi
  if [ -f "$state/promote_after" ]; then
    seen=$(cat "$state/list_count")
    seen=$((seen + 1))
    echo "$seen" >"$state/list_count"
    threshold=$(cat "$state/promote_after")
    if [ "$seen" -ge "$threshold" ]; then
      json=$(printf '%s' "$json" | jq 'map(if .status=="queued" then .status="in_progress" else . end)')
    fi
  fi
  if [ -n "$jqprog" ]; then
    printf '%s' "$json" | jq -r "$jqprog"
  else
    printf '%s\n' "$json"
  fi
  exit 0
fi

echo "unexpected gh: $*" >&2
exit 1
EOF
chmod +x "$tmp/gh"

prepare() {
  local name="$1"
  local dir="$tmp/$name"
  mkdir -p "$dir"
  : >"$dir/dispatch_log"
  : >"$dir/runs.jsonl"
  echo 0 >"$dir/list_count"
  rm -f "$dir/promote_after"
  echo '#!/bin/sh' >"$dir/collect"
  echo "echo collect >>'$dir/side'" >>"$dir/collect"
  echo '#!/bin/sh' >"$dir/publish"
  echo "echo publish >>'$dir/side'" >>"$dir/publish"
  chmod +x "$dir/collect" "$dir/publish"
  : >"$dir/side"
}

run_prepared() {
  local name="$1"
  local dir="$tmp/$name"
  export GH_FAKE_STATE="$dir"
  export PATH="$tmp:$PATH"
  export REFRESH_INTERVAL_SECONDS=0
  export DISPATCH_RETRY_BASE=0
  export DISPATCH_RETRY_CAP=0
  export LAND_CHECK_SECONDS=0
  export DISPATCH_CONFIRM_POLL_SECONDS=0
  export MAX_RECOVERY_CYCLES="${MAX_RECOVERY_CYCLES:-1}"
  export DISPATCH_MAX_ATTEMPTS="${DISPATCH_MAX_ATTEMPTS:-2}"
  export RECOVERY_DISPATCH_ATTEMPTS="${RECOVERY_DISPATCH_ATTEMPTS:-1}"
  export DISPATCH_CONFIRM_SECONDS="${DISPATCH_CONFIRM_SECONDS:-0}"
  export COLLECT_CMD="$dir/collect"
  export PUBLISH_CMD="$dir/publish"
  export CONFIRM_QUEUED_IS_SUCCESS="${CONFIRM_QUEUED_IS_SUCCESS:-1}"
  export DISPATCH_MODE="${DISPATCH_MODE:-chain}"
  export CHAIN_ALIVE_WINDOW_SECONDS="${CHAIN_ALIVE_WINDOW_SECONDS:-21600}"
  unset GITHUB_REPOSITORY || true
  unset GITHUB_RUN_ID || true
  set +e
  bash "$script" >"$dir/out" 2>"$dir/err"
  echo $? >"$dir/exit"
  set -e
}

assert_eq() {
  local got="$1" want="$2" msg="$3"
  if [ "$got" != "$want" ]; then
    echo "FAIL $msg: got [$got] want [$want]" >&2
    if [ -f "$tmp/last/err" ]; then
      echo "--- stderr ---" >&2
      cat "$tmp/last/err" >&2 || true
    fi
    exit 1
  fi
}

# HTTP 500, затем успешная постановка. Повтор из #2 сохраняется, съёма нет.
prepare retry500
ln -sfn "$tmp/retry500" "$tmp/last"
printf '%s\n' fail500 ok >"$tmp/retry500/dispatch_results"
printf '%s\n' queued >"$tmp/retry500/next_status"
DISPATCH_MODE=chain CONFIRM_QUEUED_IS_SUCCESS=1 DISPATCH_MAX_ATTEMPTS=2 \
  DISPATCH_CONFIRM_SECONDS=0 MAX_RECOVERY_CYCLES=1 \
  run_prepared retry500
assert_eq "$(cat "$tmp/retry500/exit")" 0 "retry500 exit"
assert_eq "$(tr '\n' ' ' <"$tmp/retry500/dispatch_log")" "fail500 ok " "retry500 order"
assert_eq "$(wc -l <"$tmp/retry500/side" | tr -d ' ')" 0 "retry500 no collect"

# HTTP 422 не повторяется и не снимает цифры.
prepare client422
ln -sfn "$tmp/client422" "$tmp/last"
printf '%s\n' fail422 ok >"$tmp/client422/dispatch_results"
printf '%s\n' queued >"$tmp/client422/next_status"
DISPATCH_MODE=chain DISPATCH_MAX_ATTEMPTS=3 DISPATCH_CONFIRM_SECONDS=0 \
  run_prepared client422
assert_eq "$(cat "$tmp/client422/exit")" 1 "422 exit"
assert_eq "$(tr '\n' ' ' <"$tmp/client422/dispatch_log")" "fail422 " "422 single attempt"
assert_eq "$(wc -l <"$tmp/client422/side" | tr -d ' ')" 0 "422 no collect"

# startup_failure принятого запуска не считается передачей цепочки.
prepare startup
ln -sfn "$tmp/startup" "$tmp/last"
printf '%s\n' ok ok >"$tmp/startup/dispatch_results"
printf '%s\n' startup_failure queued >"$tmp/startup/next_status"
DISPATCH_MODE=chain CONFIRM_QUEUED_IS_SUCCESS=1 DISPATCH_MAX_ATTEMPTS=3 \
  DISPATCH_CONFIRM_SECONDS=0 \
  run_prepared startup
assert_eq "$(cat "$tmp/startup/exit")" 0 "startup exit"
assert_eq "$(tr '\n' ' ' <"$tmp/startup/dispatch_log")" "ok ok " "startup two dispatches"
assert_eq "$(wc -l <"$tmp/startup/side" | tr -d ' ')" 0 "startup no collect"
grep -q "startup_failure" "$tmp/startup/err"

# Если повтор тоже не стартовал, цифры снимает этот же job.
prepare recover
ln -sfn "$tmp/recover" "$tmp/last"
printf '%s\n' ok >"$tmp/recover/dispatch_results"
printf '%s\n' startup_failure >"$tmp/recover/next_status"
DISPATCH_MODE=chain CONFIRM_QUEUED_IS_SUCCESS=1 DISPATCH_MAX_ATTEMPTS=1 \
  RECOVERY_DISPATCH_ATTEMPTS=1 MAX_RECOVERY_CYCLES=1 DISPATCH_CONFIRM_SECONDS=0 \
  run_prepared recover
assert_eq "$(cat "$tmp/recover/exit")" 1 "recover exit"
assert_eq "$(tr '\n' ' ' <"$tmp/recover/side")" "collect publish " "recover collected"

# Watchdog не трогает живую цепочку.
prepare alive
ln -sfn "$tmp/alive" "$tmp/last"
printf '%s\n' ok >"$tmp/alive/dispatch_results"
printf '%s\n' queued >"$tmp/alive/next_status"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s\n' "{\"databaseId\":7,\"createdAt\":\"$now\",\"status\":\"in_progress\",\"conclusion\":\"\",\"event\":\"workflow_dispatch\"}" >>"$tmp/alive/runs.jsonl"
DISPATCH_MODE=watchdog DISPATCH_CONFIRM_SECONDS=0 \
  run_prepared alive
assert_eq "$(cat "$tmp/alive/exit")" 0 "alive exit"
assert_eq "$(wc -l <"$tmp/alive/dispatch_log" | tr -d ' ')" 0 "alive no dispatch"

# Зависший queued старше окна не считается живой цепочкой.
prepare ghost
ln -sfn "$tmp/ghost" "$tmp/last"
printf '%s\n' ok >"$tmp/ghost/dispatch_results"
printf '%s\n' queued >"$tmp/ghost/next_status"
printf '%s\n' '{"databaseId":8,"createdAt":"2020-01-01T00:00:00Z","status":"queued","conclusion":"","event":"workflow_dispatch"}' >>"$tmp/ghost/runs.jsonl"
DISPATCH_MODE=watchdog CONFIRM_QUEUED_IS_SUCCESS=1 DISPATCH_CONFIRM_SECONDS=0 \
  run_prepared ghost
assert_eq "$(cat "$tmp/ghost/exit")" 0 "ghost exit"
assert_eq "$(tr '\n' ' ' <"$tmp/ghost/dispatch_log")" "ok " "ghost dispatched"

# Watchdog не принимает голый queued: ждёт, пока запуск станет in_progress.
prepare promote
ln -sfn "$tmp/promote" "$tmp/last"
printf '%s\n' ok >"$tmp/promote/dispatch_results"
printf '%s\n' queued >"$tmp/promote/next_status"
echo 2 >"$tmp/promote/promote_after"
DISPATCH_MODE=watchdog CONFIRM_QUEUED_IS_SUCCESS=0 DISPATCH_CONFIRM_SECONDS=30 \
  run_prepared promote
assert_eq "$(cat "$tmp/promote/exit")" 0 "promote exit"
grep -q "стартовал" "$tmp/promote/out"
assert_eq "$(wc -l <"$tmp/promote/side" | tr -d ' ')" 0 "promote no collect"

echo "ok"
