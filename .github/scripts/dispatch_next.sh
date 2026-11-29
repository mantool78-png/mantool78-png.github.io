#!/usr/bin/env bash
# Ждёт 15 минут и ставит следующий запуск «Обновить цифры».
# Короткий HTTP 500 не должен обрывать цепочку. Если GitHub так и не принял
# dispatch, этот же job продолжает снимать цифры и пробовать снова: слот
# concurrency занят, поэтому вторая параллельная цепочка не стартует.
#
# Принятый dispatch ещё не значит, что запуск стартовал: run 46219036035
# вернулся из API и тут же получил startup_failure, не создав ни одного job.
# Такой запуск не доходит до этого скрипта и сам следующий съём не ставит.
# DISPATCH_MODE=watchdog (отдельный workflow) в этом случае поднимает цепочку,
# не деля группу concurrency с основным job: пока основной job идёт, запасной
# только проверяет очередь и выходит.
set -euo pipefail

cd "$(dirname "$0")/../.."

WORKFLOW="${WORKFLOW_FILE:-refresh.yml}"
REF="${DISPATCH_REF:-main}"
INTERVAL="${REFRESH_INTERVAL_SECONDS:-900}"
MAX_ATTEMPTS="${DISPATCH_MAX_ATTEMPTS:-6}"
RECOVERY_ATTEMPTS="${RECOVERY_DISPATCH_ATTEMPTS:-3}"
RETRY_BASE="${DISPATCH_RETRY_BASE:-15}"
RETRY_CAP="${DISPATCH_RETRY_CAP:-120}"
LAND_CHECK_SECONDS="${LAND_CHECK_SECONDS:-5}"
CONFIRM_SECONDS="${DISPATCH_CONFIRM_SECONDS:-20}"
CONFIRM_POLL_SECONDS="${DISPATCH_CONFIRM_POLL_SECONDS:-5}"
# 1: очередь уже достаточна (мы сами держим concurrency, запуск стартует после нас).
# 0: ждать in_progress, чтобы увидеть startup_failure уже после постановки.
CONFIRM_QUEUED_IS_SUCCESS="${CONFIRM_QUEUED_IS_SUCCESS:-1}"
# Дольше обычного job (лимит 6 часов), но короче зависшего queued с 25 ноября.
ALIVE_WINDOW_SECONDS="${CHAIN_ALIVE_WINDOW_SECONDS:-21600}"
# 10 циклов по 15 минут держат табло живым около трёх часов, если API
# лежит долго. Дольше нельзя: у job лимит 6 часов, и его надо оставить с запасом.
MAX_RECOVERY="${MAX_RECOVERY_CYCLES:-10}"
RUN_ID="${GITHUB_RUN_ID:-}"
MODE="${DISPATCH_MODE:-chain}"
COLLECT_CMD="${COLLECT_CMD:-}"
PUBLISH_CMD="${PUBLISH_CMD:-}"

repo_args=()
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
  repo_args=(--repo "$GITHUB_REPOSITORY")
fi

run_collect() {
  if [ -n "$COLLECT_CMD" ]; then
    "$COLLECT_CMD"
  else
    bash .github/scripts/collect_stats.sh
  fi
}

run_publish() {
  if [ -n "$PUBLISH_CMD" ]; then
    "$PUBLISH_CMD"
  else
    python .github/scripts/publish_stats.py
  fi
}

dispatch_once() {
  local errfile code=0
  errfile=$(mktemp)
  gh workflow run "$WORKFLOW" --ref "$REF" "${repo_args[@]}" 2>"$errfile" || code=$?
  if [ -s "$errfile" ]; then
    cat "$errfile" >&2
  fi
  if [ "$code" -eq 0 ]; then
    rm -f "$errfile"
    return 0
  fi
  # 4xx (кроме 408/409) повторами не лечится: неверное имя workflow, права, ref.
  if grep -Eq 'HTTP 40[0134]|HTTP 422' "$errfile"; then
    rm -f "$errfile"
    echo "workflow_dispatch отклонён без повтора (ошибка клиента)" >&2
    return 2
  fi
  rm -f "$errfile"
  return 1
}

# Печатает id, status, conclusion самого нового dispatch после $1, кроме этого run.
newest_dispatch_since() {
  local since="$1"
  gh run list \
    --workflow "$WORKFLOW" \
    --event workflow_dispatch \
    --limit 20 \
    --json databaseId,createdAt,status,conclusion \
    "${repo_args[@]}" \
    --jq "[.[] | select(.createdAt > \"$since\" and (.databaseId | tostring) != \"$RUN_ID\")] | sort_by(.createdAt) | last | if . == null then \"\" else [.databaseId, .status, (.conclusion // \"\")] | @tsv end"
}

# 500 иногда приходит уже после того, как запуск создан.
landed_since() {
  local since="$1"
  local row="" code=0
  row=$(newest_dispatch_since "$since") || code=$?
  if [ "$code" -ne 0 ]; then
    echo "не удалось проверить очередь запусков" >&2
    return 1
  fi
  [ -n "$row" ]
}

# 0 — запуск реально в очереди или уже идёт. 1 — startup_failure или его нет.
confirm_handoff() {
  local since="$1"
  local waited=0
  local row="" code id status conclusion last_status=""

  while true; do
    code=0
    row=$(newest_dispatch_since "$since") || code=$?
    if [ "$code" -ne 0 ]; then
      echo "не удалось проверить статус поставленного запуска" >&2
      return 1
    fi
    if [ -n "$row" ]; then
      id=""
      status=""
      conclusion=""
      IFS="$(printf '\t')" read -r id status conclusion <<<"$row"
      if [ "$conclusion" = "startup_failure" ]; then
        echo "Запуск ${id} завершился startup_failure и не стартовал" >&2
        return 1
      fi
      case "$status" in
        in_progress|action_required)
          echo "Запуск ${id} стартовал (${status})"
          return 0
          ;;
        queued|pending|waiting|requested)
          last_status="$status"
          if [ "$CONFIRM_QUEUED_IS_SUCCESS" = "1" ]; then
            echo "Запуск ${id} в очереди (${status})"
            return 0
          fi
          ;;
        completed)
          case "$conclusion" in
            success|failure|neutral)
              # failure тоже доходит до шага следующего съёма (if: success || failure).
              echo "Запуск ${id} уже завершился: ${conclusion}"
              return 0
              ;;
            *)
              echo "Запуск ${id} завершился ${conclusion} и цепочку не продолжит" >&2
              return 1
              ;;
          esac
          ;;
      esac
    fi
    if [ "$waited" -ge "$CONFIRM_SECONDS" ]; then
      break
    fi
    if [ "$CONFIRM_POLL_SECONDS" -gt 0 ]; then
      sleep "$CONFIRM_POLL_SECONDS"
      waited=$((waited + CONFIRM_POLL_SECONDS))
    else
      # Нулевой интервал в тестах: не крутить цикл вечно.
      waited=$((waited + 1))
    fi
  done

  if [ -n "$last_status" ]; then
    echo "Запуск остаётся в очереди (${last_status}), передача состоялась"
    return 0
  fi
  echo "Поставленный запуск не появился в очереди" >&2
  return 1
}

# Есть ли свежий незавершённый запуск основного workflow.
# Зависший queued с прошлого инцидента старше окна и цепочкой не считается.
chain_is_alive() {
  local cutoff ids code=0
  cutoff=$(date -u -d "${ALIVE_WINDOW_SECONDS} seconds ago" +%Y-%m-%dT%H:%M:%SZ)
  ids=$(gh run list \
    --workflow "$WORKFLOW" \
    --limit 30 \
    --json databaseId,createdAt,status \
    "${repo_args[@]}" \
    --jq "[.[] | select(.createdAt > \"$cutoff\" and (.status == \"queued\" or .status == \"in_progress\" or .status == \"pending\" or .status == \"waiting\" or .status == \"requested\" or .status == \"action_required\") and (.databaseId | tostring) != \"$RUN_ID\") | .databaseId] | length") || code=$?
  if [ "$code" -ne 0 ]; then
    echo "не удалось проверить живую цепочку" >&2
    return 1
  fi
  [ "${ids:-0}" -ge 1 ]
}

try_dispatch() {
  local max_attempts="$1"
  local attempt=1
  local delay="$RETRY_BASE"
  local since code
  since=$(date -u -d '30 seconds ago' +%Y-%m-%dT%H:%M:%SZ)

  while true; do
    code=0
    dispatch_once || code=$?
    if [ "$code" -eq 0 ]; then
      if confirm_handoff "$since"; then
        echo "Следующий запуск поставлен в очередь"
        return 0
      fi
      echo "workflow_dispatch не поднял запуск (попытка ${attempt}/${max_attempts})"
    elif [ "$code" -eq 2 ]; then
      return 2
    else
      echo "workflow_dispatch не удался (попытка ${attempt}/${max_attempts})"
      sleep "$LAND_CHECK_SECONDS"
      if landed_since "$since" && confirm_handoff "$since"; then
        echo "Запуск уже есть в очереди, повторно не ставим"
        return 0
      fi
    fi
    if [ "$attempt" -ge "$max_attempts" ]; then
      echo "Не удалось поставить следующий запуск после ${max_attempts} попыток"
      return 1
    fi
    echo "Повтор через ${delay} с"
    sleep "$delay"
    attempt=$((attempt + 1))
    if [ "$delay" -lt "$RETRY_CAP" ]; then
      delay=$((delay * 2))
      if [ "$delay" -gt "$RETRY_CAP" ]; then
        delay="$RETRY_CAP"
      fi
    fi
  done
}

if [ "$MODE" = "watchdog" ]; then
  if chain_is_alive; then
    echo "Цепочка жива, запасной съём не нужен"
    exit 0
  fi
  echo "Цепочка не идёт. Ставлю съём сейчас"
else
  echo "Жду ${INTERVAL} с до следующего съёма"
  sleep "$INTERVAL"
fi

code=0
try_dispatch "$MAX_ATTEMPTS" || code=$?
if [ "$code" -eq 0 ]; then
  exit 0
fi
if [ "$code" -eq 2 ]; then
  exit 1
fi

cycle=1
while [ "$cycle" -le "$MAX_RECOVERY" ]; do
  echo "API не принял запуск. Снимаю цифры в этом же запуске (${cycle}/${MAX_RECOVERY}), чтобы цепочка не оборвалась"
  if run_collect; then
    run_publish || echo "Сохранить цифры не удалось, пробую dispatch ещё раз"
  else
    echo "Съём не удался, пробую dispatch ещё раз"
  fi
  echo "Жду ${INTERVAL} с и снова передаю цепочку"
  sleep "$INTERVAL"
  code=0
  try_dispatch "$RECOVERY_ATTEMPTS" || code=$?
  if [ "$code" -eq 0 ]; then
    exit 0
  fi
  if [ "$code" -eq 2 ]; then
    exit 1
  fi
  cycle=$((cycle + 1))
done

echo "Цепочка оборвалась: workflow_dispatch так и не создался"
exit 1
