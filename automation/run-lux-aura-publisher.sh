#!/bin/zsh

set -uo pipefail
umask 077

SCRIPT_DIR="${0:A:h}"
REPO_DIR="${SCRIPT_DIR:h}"
ENGINE_DIR="$REPO_DIR/content-engine"
NODE_BIN="/Users/dawidbubernak/.nvm/versions/node/v22.22.3/bin/node"
CODEX_BIN="/Users/dawidbubernak/.nvm/versions/node/v20.19.2/bin/codex"
LOCK_DIR="/Users/dawidbubernak/Library/Caches/com.luxauracare.article-publisher.lock"
FAILURE_MARKER_PREFIX="/Users/dawidbubernak/Library/Caches/com.luxauracare.article-publisher.failure"
ATTEMPT_MARKER_PREFIX="/Users/dawidbubernak/Library/Caches/com.luxauracare.article-publisher.attempt"
ACTIVATION_DATE_FILE="$REPO_DIR/state/activation-date"
PRIORITY_DATE_FILE="$REPO_DIR/state/priority-date"
# Łańcuch tekstu: Codex → Claude Code → DeepSeek (płatny, ostatni zapas w trybie oszczędnym,
# limit 0,05 USD na artykuł i 1 USD miesięcznie łącznie dla wszystkich publisherów).
export DISABLE_CODEX=false
export DISABLE_CLAUDE_CODE=false
export ALLOW_PAID_LLM_FALLBACK=true
export PATH="/Users/dawidbubernak/.local/bin:/Users/dawidbubernak/.nvm/versions/node/v20.19.2/bin:/Users/dawidbubernak/.nvm/versions/node/v22.22.3/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
if [[ -f "$ACTIVATION_DATE_FILE" ]]; then
    export SLOT_NOT_BEFORE="$(<"$ACTIVATION_DATE_FILE")"
else
    export SLOT_NOT_BEFORE="$(TZ=Europe/Warsaw date +%F)"
fi
BASE_SLOT_NOT_BEFORE="$SLOT_NOT_BEFORE"
PRIORITY_ACTIVE=false
TODAY_PRIORITY=false
if [[ -f "$PRIORITY_DATE_FILE" ]]; then
    PRIORITY_DATE="$(<"$PRIORITY_DATE_FILE")"
    PRIORITY_WEEKDAY="$(TZ=UTC date -j -f '%Y-%m-%d' "$PRIORITY_DATE" '+%u' 2>/dev/null || true)"
    PRIORITY_TODAY="$(TZ=Europe/Warsaw date +%F)"
    if [[ "$PRIORITY_DATE" =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' && "$PRIORITY_DATE" > "$SLOT_NOT_BEFORE" ]] && \
        [[ "$PRIORITY_DATE" < "$PRIORITY_TODAY" || "$PRIORITY_DATE" == "$PRIORITY_TODAY" ]] && \
        [[ "$PRIORITY_WEEKDAY" == 1 || "$PRIORITY_WEEKDAY" == 3 || "$PRIORITY_WEEKDAY" == 5 ]]; then
        export SLOT_NOT_BEFORE="$PRIORITY_DATE"
        PRIORITY_ACTIVE=true
    fi
fi
if [[ "$PRIORITY_ACTIVE" != true ]]; then
    TODAY_DATE="$(TZ=Europe/Warsaw date +%F)"
    TODAY_WEEKDAY="$(TZ=Europe/Warsaw date +%u)"
    if [[ "$TODAY_DATE" > "$BASE_SLOT_NOT_BEFORE" || "$TODAY_DATE" == "$BASE_SLOT_NOT_BEFORE" ]] && \
        [[ "$TODAY_WEEKDAY" == 1 || "$TODAY_WEEKDAY" == 3 || "$TODAY_WEEKDAY" == 5 ]]; then
        export SLOT_NOT_BEFORE="$TODAY_DATE"
        TODAY_PRIORITY=true
    fi
fi

notify_final_failure() {
    local failure_message="$1"
    local target_date="${PENDING_DATE:-unknown}"
    local current_hour
    current_hour="$(date +%H)"
    (( 10#$current_hour < 17 )) && return 0

    local marker="${FAILURE_MARKER_PREFIX}.${target_date}"
    [[ -f "$marker" ]] && return 0
    print -r -- "$failure_message" > "$marker"
    cd "$ENGINE_DIR" || return 0
    WATCHDOG_ERROR="$failure_message" "$NODE_BIN" --env-file=../.env --import tsx src/notify-watchdog-failure.ts || true
}

mkdir -p "/Users/dawidbubernak/Library/Caches"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_PID=""
    [[ -f "$LOCK_DIR/pid" ]] && LOCK_PID="$(<"$LOCK_DIR/pid")"
    if [[ "$LOCK_PID" == <-> ]] && kill -0 "$LOCK_PID" 2>/dev/null; then
        print -r -- "[luxauracare-watchdog] przebieg PID $LOCK_PID nadal działa — pomijam"
        exit 0
    fi
    # Po awarii zasilania katalog blokady może zostać. Usuwamy wyłącznie znany
    # plik PID i pusty katalog o stałej, jawnej ścieżce.
    rm -f "$LOCK_DIR/pid"
    if ! rmdir "$LOCK_DIR" 2>/dev/null || ! mkdir "$LOCK_DIR" 2>/dev/null; then
        print -u2 -r -- "[luxauracare-watchdog] nie można odzyskać blokady po przerwanym przebiegu"
        exit 1
    fi
fi
print -r -- "$$" > "$LOCK_DIR/pid"
trap 'rm -f "$LOCK_DIR/pid"; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT INT TERM

cd "$ENGINE_DIR" || exit 1
PENDING_DATE="$($NODE_BIN --env-file=../.env --import tsx src/find-pending-slot.ts)"
PREFLIGHT_STATUS=$?
if [[ $PREFLIGHT_STATUS -eq 10 && ( "$PRIORITY_ACTIVE" == true || "$TODAY_PRIORITY" == true ) ]]; then
    if [[ "$PRIORITY_ACTIVE" == true ]]; then
        rm -f "$PRIORITY_DATE_FILE"
        PRIORITY_ACTIVE=false
    fi
    export SLOT_NOT_BEFORE="$BASE_SLOT_NOT_BEFORE"
    PENDING_DATE="$($NODE_BIN --env-file=../.env --import tsx src/find-pending-slot.ts)"
    PREFLIGHT_STATUS=$?
fi

if [[ $PREFLIGHT_STATUS -eq 10 ]]; then
    print -r -- "[luxauracare-watchdog] wszystkie należne sloty są opublikowane"
    exit 0
fi
if [[ $PREFLIGHT_STATUS -ne 0 || ! "$PENDING_DATE" =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' ]]; then
    print -u2 -r -- "[luxauracare-watchdog] preflight nie zwrócił poprawnego slotu"
    notify_final_failure "Preflight nie zwrócił poprawnego slotu (kod $PREFLIGHT_STATUS)."
    exit 1
fi
if [[ "$TODAY_PRIORITY" == true && "$PENDING_DATE" == "$TODAY_DATE" ]]; then
    print -r -- "$TODAY_DATE" > "$PRIORITY_DATE_FILE"
    PRIORITY_ACTIVE=true
fi

# Maksymalnie jedna pełna próba danego slotu na dzień kalendarzowy. Dzięki temu
# cztery checkpointy watchdog-a nie powtarzają kosztownego przebiegu po tej samej awarii.
ATTEMPT_DAY="$(TZ=Europe/Warsaw date +%F)"
ATTEMPT_MARKER="${ATTEMPT_MARKER_PREFIX}.${PENDING_DATE}.${ATTEMPT_DAY}"
if [[ -f "$ATTEMPT_MARKER" ]]; then
    print -r -- "[luxauracare-watchdog] slot $PENDING_DATE był już dziś uruchamiany — pomijam kolejną próbę"
    exit 0
fi
print -r -- "$(date -u +%FT%TZ)" > "$ATTEMPT_MARKER"

print -r -- "[luxauracare-watchdog] uruchamiam slot $PENDING_DATE"
cd "$ENGINE_DIR" || exit 1
EXPECTED_WEEK_KEY="$(SCHEDULED_FOR="$PENDING_DATE" "$NODE_BIN" --env-file=../.env --import tsx -e 'import { scheduledRunKey } from "./src/week.ts"; console.log(scheduledRunKey(new Date(`${process.env.SCHEDULED_FOR}T12:00:00.000Z`)))')"
# Gotowy tekst czekający tylko na grafiki nie jest pisany od nowa — kolejna próba
# dotyczy wyłącznie etapu, który się nie udał (oszczędza limity Claude/Codex i DeepSeek).
if [[ -n "$EXPECTED_WEEK_KEY" && -f "$ENGINE_DIR/out/run-status.json" ]] && \
    /usr/bin/jq -e --arg week "$EXPECTED_WEEK_KEY" '.status == "prepared" and .weekKey == $week' "$ENGINE_DIR/out/run-status.json" >/dev/null && \
    [[ -f "$ENGINE_DIR/out/prepared.json" && -f "$ENGINE_DIR/out/visual-prompts.json" ]]; then
    print -r -- "[luxauracare-watchdog] wznawiam wcześniej przygotowany slot $EXPECTED_WEEK_KEY"
else
    PREPARE_ONLY=true MODE=publish SCHEDULED_FOR="$PENDING_DATE" \
        "$NODE_BIN" --env-file=../.env --import tsx src/run.ts
    PREPARE_STATUS=$?

    if [[ $PREPARE_STATUS -ne 0 ]]; then
        print -u2 -r -- "[luxauracare-watchdog] przygotowanie artykułu zakończyło się kodem $PREPARE_STATUS"
        notify_final_failure "Przygotowanie artykułu dla slotu $PENDING_DATE zakończyło się kodem $PREPARE_STATUS."
        exit "$PREPARE_STATUS"
    fi
fi

if [[ ! -f "$ENGINE_DIR/out/run-status.json" || ! -f "$ENGINE_DIR/out/prepared.json" || ! -f "$ENGINE_DIR/out/visual-prompts.json" ]]; then
    print -u2 -r -- "[luxauracare-watchdog] przygotowanie nie utworzyło kompletu manifestów"
    notify_final_failure "Przygotowanie slotu $PENDING_DATE nie utworzyło kompletu manifestów."
    exit 1
fi

cd "$REPO_DIR" || exit 1
VISUALS_VALID=true
[[ -f "$ENGINE_DIR/out/visual-review.json" ]] || VISUALS_VALID=false
while IFS= read -r EXPECTED_IMAGE; do
    [[ -n "$EXPECTED_IMAGE" && -f "$ENGINE_DIR/out/codex-visuals/$EXPECTED_IMAGE" ]] || VISUALS_VALID=false
done < <(/usr/bin/jq -r '.items[].expectedFilename' "$ENGINE_DIR/out/visual-prompts.json")

if [[ "$VISUALS_VALID" == true ]]; then
    print -r -- "[luxauracare-watchdog] zatwierdzony komplet grafik Imagegen jest gotowy — wznawiam bez ponownej generacji"
else
    "$CODEX_BIN" exec \
        --ignore-user-config \
        --ignore-rules \
        --ephemeral \
        --skip-git-repo-check \
        -C "$REPO_DIR" \
        -m gpt-6-luna \
        -c approval_policy=never \
        -c default_permissions=copywriter-images \
        -c 'permissions.copywriter-images={extends=":workspace",filesystem={":root"="deny",":minimal"="read","/System/Library/OpenSSL"="read","~/.nvm/versions/node"="read","~/.codex/generated_images"="read",":workspace_roots"={".env"="deny",".env.*"="deny"}}}' \
        -c shell_environment_policy.inherit=core \
        - < "$REPO_DIR/automation/lux-aura-local-publisher.md"
    CODEX_STATUS=$?

    if [[ $CODEX_STATUS -ne 0 ]]; then
        print -u2 -r -- "[luxauracare-watchdog] generowanie grafik przez Codex zakończyło się kodem $CODEX_STATUS"
        notify_final_failure "Generowanie grafik dla slotu $PENDING_DATE zakończyło się kodem $CODEX_STATUS."
        exit "$CODEX_STATUS"
    fi
fi

cd "$ENGINE_DIR" || exit 1
"$NODE_BIN" --env-file=../.env --import tsx src/publish-prepared.ts
PUBLISH_STATUS=$?
if [[ $PUBLISH_STATUS -ne 0 ]]; then
    print -u2 -r -- "[luxauracare-watchdog] publikacja przygotowanego artykułu zakończyła się kodem $PUBLISH_STATUS"
    notify_final_failure "Publikacja slotu $PENDING_DATE zakończyła się kodem $PUBLISH_STATUS."
    exit "$PUBLISH_STATUS"
fi

NEXT_PENDING="$($NODE_BIN --env-file=../.env --import tsx src/find-pending-slot.ts)"
VERIFY_STATUS=$?
if [[ $VERIFY_STATUS -eq 0 && "$NEXT_PENDING" == "$PENDING_DATE" ]]; then
    print -u2 -r -- "[luxauracare-watchdog] slot $PENDING_DATE nadal nie jest opublikowany"
    notify_final_failure "Po wykonaniu Codex slot $PENDING_DATE nadal nie jest opublikowany."
    exit 1
fi
if [[ $VERIFY_STATUS -ne 0 && $VERIFY_STATUS -ne 10 ]]; then
    print -u2 -r -- "[luxauracare-watchdog] nie udało się potwierdzić publikacji"
    notify_final_failure "Nie udało się potwierdzić publikacji slotu $PENDING_DATE (kod $VERIFY_STATUS)."
    exit 1
fi

rm -f "${FAILURE_MARKER_PREFIX}.${PENDING_DATE}"
rm -f "$ATTEMPT_MARKER"
if [[ "$PRIORITY_ACTIVE" == true ]]; then
    rm -f "$PRIORITY_DATE_FILE"
fi
RUN_STATUS_TEMP="$ENGINE_DIR/out/run-status.json.$$"
if /usr/bin/jq --arg publishedAt "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.status = "published" | .publishedAt = $publishedAt' \
    "$ENGINE_DIR/out/run-status.json" > "$RUN_STATUS_TEMP"; then
    mv -f "$RUN_STATUS_TEMP" "$ENGINE_DIR/out/run-status.json"
else
    rm -f "$RUN_STATUS_TEMP"
    print -u2 -r -- "[luxauracare-watchdog] nie udało się zapisać końcowego stanu manifestu"
fi
print -r -- "[luxauracare-watchdog] slot $PENDING_DATE opublikowany i potwierdzony"
