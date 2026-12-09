#!/usr/bin/env bash
# Custom DAST against the running unter-hs API (isolated test environment).
# Usage: dast-security-tests.sh [TARGET_URL] [REPORT_FILE]
# Exit codes: 0 = all checks passed, 1 = at least one FAIL, 2 = infrastructure error.
set -uo pipefail

TARGET_URL="${1:-http://localhost:8080}"
REPORT_FILE="${2:-dast-reports/custom-dast-report.txt}"
# Rate limiter: 5 requests / 10 s per IP shared by /login, /rejestracja,
# /wystawkomentarz and /zamowienie. Wait before every such call.
RL_BUDGET="${DAST_RL_BUDGET:-4}"
RL_WINDOW="${DAST_RL_WINDOW:-10.5}"
RL_USED="$RL_BUDGET"
PASSWORD="BezpieczneHaslo123!"
SQL_ERROR_RE='syntax error|sqlstate|postgres|unterminated'

mkdir -p "$(dirname "$REPORT_FILE")"
: > "$REPORT_FILE"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

PASSES=0
FAILURES=0
SKIPS=0
HTTP_CODE=""
CTYPE=""
BODY=""

log() { printf '%s\n' "$1" | tee -a "$REPORT_FILE"; }
pass() { PASSES=$((PASSES + 1)); log "  [PASS] $1"; }
fail() { FAILURES=$((FAILURES + 1)); log "  [FAIL] $1"; }
skip() { SKIPS=$((SKIPS + 1)); log "  [SKIP] $1"; }
infra_error() { log "[INFRA] $1"; log "Przerwano: blad infrastruktury testowej, nie wynik bezpieczenstwa."; exit 2; }
rl_wait() {
  if [ "$RL_USED" -ge "$RL_BUDGET" ]; then
    sleep "$RL_WINDOW"
    RL_USED=0
  fi
  RL_USED=$((RL_USED + 1))
}

# req METHOD PATH TOKEN [JSON_BODY]
# TOKEN: "" = no Authorization header, otherwise "Bearer TOKEN" is sent.
# Sets HTTP_CODE, CTYPE, BODY.
req() {
  local method="$1" path="$2" token="$3" body="${4:-}"
  local args=(-sS -X "$method" -o "$WORKDIR/body" -w '%{http_code}\n%{content_type}' --max-time 15)
  if [ -n "$token" ]; then
    args+=(-H "Authorization: Bearer $token")
  fi
  if [ -n "$body" ]; then
    args+=(-H "Content-Type: application/json" --data-binary "$body")
  fi
  local meta
  meta="$(curl "${args[@]}" "$TARGET_URL$path" 2>/dev/null)" || meta=$'000\n'
  HTTP_CODE="$(printf '%s\n' "$meta" | sed -n 1p)"
  CTYPE="$(printf '%s\n' "$meta" | sed -n 2p)"
  BODY="$(cat "$WORKDIR/body" 2>/dev/null || true)"
}

json_len() {
  local n
  n="$(printf '%s' "$BODY" | jq -r 'if type == "array" then length else -1 end' 2>/dev/null)"
  case "$n" in
    ''|*[!0-9-]*) echo -1 ;;
    *) echo "$n" ;;
  esac
}
has_sql_error() { printf '%s' "$BODY" | grep -qiE "$SQL_ERROR_RE"; }
short_body() { printf '%s' "$BODY" | tr '\n' ' ' | cut -c1-160; }

creds() { jq -cn --arg e "$1" --arg h "$2" '{email: $e, haslo: $h}'; }

# register EMAIL -> sets REG_TOKEN (empty on failure); HTTP_CODE/BODY stay visible.
REG_TOKEN=""
register() {
  rl_wait
  req POST /rejestracja "" "$(creds "$1" "$PASSWORD")"
  REG_TOKEN="$(printf '%s' "$BODY" | jq -r '.token // empty' 2>/dev/null || true)"
}

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || infra_error "Brak narzedzia '$tool'."
done

log "=========================================="
log "Custom DAST: SQLi, XSS, IDOR / access control, rate limit"
log "Target: $TARGET_URL"
log "Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
log "=========================================="

# ---------------------------------------------------------------- setup
RAND="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
EMAIL_A="dast-a-$RAND@unter.pl"
EMAIL_B="dast-b-$RAND@unter.pl"
VICTIM="ofiara@x.pl"

log ""
log "[setup] Rejestracja uzytkownikow testowych"
register "$EMAIL_A"
TOKEN_A="$REG_TOKEN"
[ -n "$TOKEN_A" ] || infra_error "Rejestracja $EMAIL_A nie zwrocila tokenu (HTTP $HTTP_CODE: $(short_body))."
register "$EMAIL_B"
TOKEN_B="$REG_TOKEN"
[ -n "$TOKEN_B" ] || infra_error "Rejestracja $EMAIL_B nie zwrocila tokenu (HTTP $HTTP_CODE: $(short_body))."
log "  uzytkownik A: $EMAIL_A, uzytkownik B: $EMAIL_B"

# ------------------------------------------------- 1. SQLi auth bypass
log ""
log "[1] SQL Injection: obejscie logowania (/login)"
for payload in "' OR '1'='1' --" "admin'--" "x' UNION SELECT 'h'--"; do
  rl_wait
  req POST /login "" "$(creds "$payload" "dowolne-haslo")"
  if [ "$HTTP_CODE" = "401" ] && ! has_sql_error; then
    pass "login z email='$payload' -> HTTP 401"
  elif has_sql_error; then
    fail "login z email='$payload' -> HTTP $HTTP_CODE, w odpowiedzi blad SQL: $(short_body)"
  else
    fail "login z email='$payload' -> HTTP $HTTP_CODE (oczekiwano 401)"
  fi
done

# --------------------------------------- 2. Stored XSS + mass assignment
log ""
log "[2] Stored XSS i mass assignment (/zamowienie, /wystawkomentarz, /komentarze)"
XSS_PAYLOAD='<script>alert(1)</script><img src=x onerror=alert(1)>'
DRIVER_ID=""
COMMENT_STORED=0

rl_wait
req POST /zamowienie "$TOKEN_A" '{"lat_startowy":51.10,"lon_startowy":17.03,"lat_koncowy":51.11,"lon_koncowy":17.04,"miejsca":1}'
if [ "$HTTP_CODE" = "200" ]; then
  DRIVER_ID="$(printf '%s' "$BODY" | jq -r '.idKierowcy // empty' 2>/dev/null || true)"
fi

if [ -z "$DRIVER_ID" ]; then
  skip "XSS: zamowienie przejazdu nie powiodlo sie (HTTP $HTTP_CODE: $(short_body)), brak kierowcy do komentarza"
  skip "mass assignment: brak zapisanego komentarza (zamowienie nieudane)"
else
  log "  przejazd A z kierowca id=$DRIVER_ID"
  COMMENT_BODY="$(jq -cn --arg id "$DRIVER_ID" --arg w "$VICTIM" --arg t "$XSS_PAYLOAD" \
    '{idKier: $id, wystawiajacy: $w, czasotrzymania: "2026-01-01 00:00:00", ocena: 5, tresc: $t}')"
  rl_wait
  req POST /wystawkomentarz "$TOKEN_A" "$COMMENT_BODY"
  if [ "$HTTP_CODE" != "200" ]; then
    skip "XSS: zapis komentarza nie powiodl sie (HTTP $HTTP_CODE: $(short_body))"
    skip "mass assignment: brak zapisanego komentarza"
  else
    COMMENT_STORED=1
    req POST /komentarze "$TOKEN_A" "$(jq -cn --arg id "$DRIVER_ID" '{reqidkier: $id}')"
    COUNT="$(json_len)"
    if [ "$HTTP_CODE" != "200" ] || [ "$COUNT" -lt 1 ]; then
      skip "XSS: zapisany komentarz nie jest zwracany przez /komentarze (HTTP $HTTP_CODE, elementow: $COUNT)"
      skip "mass assignment: komentarz nieodnaleziony"
    else
      if printf '%s' "$BODY" | jq -r '.[].tresc' | grep -qiE '<script|onerror='; then
        fail "XSS: tresc komentarza zawiera aktywny HTML: $(printf '%s' "$BODY" | jq -r '.[].tresc' | tr '\n' ' ' | cut -c1-120)"
      else
        pass "XSS: tresc komentarza zsanityzowana (brak '<script' i 'onerror=')"
      fi
      case "$CTYPE" in
        application/json*) pass "XSS: Content-Type odpowiedzi /komentarze = $CTYPE" ;;
        *) fail "XSS: Content-Type odpowiedzi /komentarze = '${CTYPE:-brak}' (oczekiwano application/json)" ;;
      esac
      if printf '%s' "$BODY" | jq -e --arg v "$VICTIM" 'any(.[]; .wystawiajacy == $v)' >/dev/null; then
        fail "mass assignment: serwer zapisal 'wystawiajacy' z body ($VICTIM)"
      elif printf '%s' "$BODY" | jq -e --arg a "$EMAIL_A" 'any(.[]; .wystawiajacy == $a)' >/dev/null; then
        pass "mass assignment: 'wystawiajacy' ustawiony przez serwer na email z tokenu ($EMAIL_A)"
      else
        fail "mass assignment: 'wystawiajacy' nie odpowiada emailowi z tokenu"
      fi
    fi
  fi
fi

# ------------------------------------------------ 3. SQLi boolean-based
log ""
log "[3] SQL Injection boolean-based (/komentarze)"
BASE_ID="nieistniejacy-$RAND"
req POST /komentarze "$TOKEN_A" "$(jq -cn --arg id "$BASE_ID" '{reqidkier: $id}')"
BASE_COUNT="$(json_len)"
if [ "$HTTP_CODE" = "200" ] && [ "$BASE_COUNT" = "0" ]; then
  pass "baseline reqidkier='$BASE_ID' -> 0 elementow"
else
  fail "baseline reqidkier='$BASE_ID' -> HTTP $HTTP_CODE, elementow: $BASE_COUNT (oczekiwano 200 i 0)"
fi
for payload in "nieistniejacy' OR '1'='1" "x' OR 1=1--"; do
  req POST /komentarze "$TOKEN_A" "$(jq -cn --arg id "$payload" '{reqidkier: $id}')"
  COUNT="$(json_len)"
  if [ "$HTTP_CODE" = "500" ] || has_sql_error; then
    fail "reqidkier='$payload' -> HTTP $HTTP_CODE, blad bazy: $(short_body)"
  elif [ "$HTTP_CODE" = "200" ] && [ "$COUNT" = "0" ]; then
    if [ "$COMMENT_STORED" = "1" ]; then
      pass "reqidkier='$payload' -> 0 elementow (payload nie ujawnia cudzych komentarzy)"
    else
      skip "reqidkier='$payload' -> 0 elementow, ale tabela komentarze jest pusta, wiec test nie rozstrzyga"
    fi
  elif [ "$COUNT" -gt 0 ]; then
    fail "reqidkier='$payload' -> $COUNT elementow (warunek wstrzykniety do zapytania)"
  else
    fail "reqidkier='$payload' -> HTTP $HTTP_CODE (oczekiwano 200 i 0 elementow)"
  fi
done

# -------------------------------------------------- 4. SQLi on write
log ""
log "[4] SQL Injection przy zapisie (/rejestracja)"
rl_wait
req POST /rejestracja "" "$(creds "a'or'1'='1@x.pl" "$PASSWORD")"
case "$HTTP_CODE" in
  200|400|409)
    if has_sql_error; then
      fail "rejestracja email=\"a'or'1'='1@x.pl\" -> HTTP $HTTP_CODE z bledem SQL: $(short_body)"
    else
      pass "rejestracja email=\"a'or'1'='1@x.pl\" -> HTTP $HTTP_CODE"
    fi ;;
  *) fail "rejestracja email=\"a'or'1'='1@x.pl\" -> HTTP $HTTP_CODE (oczekiwano 200/400/409): $(short_body)" ;;
esac
req GET /ja "$TOKEN_A"
if [ "$HTTP_CODE" = "200" ] && [ "$(printf '%s' "$BODY" | jq -r '.mojemail // empty' 2>/dev/null)" = "$EMAIL_A" ]; then
  pass "po probie wstrzykniecia /ja dla A dalej zwraca $EMAIL_A (tabela users nienaruszona)"
else
  fail "po probie wstrzykniecia /ja dla A -> HTTP $HTTP_CODE: $(short_body)"
fi

# --------------------------------------- 5. IDOR / broken access control
log ""
log "[5] IDOR i kontrola dostepu"
req GET /mojeprzejazdy "$TOKEN_A"
A_RIDES="$(json_len)"
req GET /mojeprzejazdy "$TOKEN_B"
B_RIDES="$(json_len)"
if [ "$B_RIDES" != "0" ]; then
  fail "/mojeprzejazdy z tokenem B -> HTTP $HTTP_CODE, elementow: $B_RIDES (B nie zamawial przejazdow)"
elif [ "$A_RIDES" -ge 1 ] 2>/dev/null; then
  pass "/mojeprzejazdy: B widzi 0 przejazdow, A widzi $A_RIDES"
else
  skip "/mojeprzejazdy: B widzi 0, ale A nie ma przejazdu (elementow: $A_RIDES), wiec test nie rozstrzyga"
fi

req GET "/mojeprzejazdy?user=$EMAIL_A" "$TOKEN_B"
COUNT="$(json_len)"
if [ "$COUNT" = "0" ]; then
  pass "/mojeprzejazdy?user=<A> z tokenem B -> 0 elementow (parametr ignorowany)"
else
  fail "/mojeprzejazdy?user=<A> z tokenem B -> HTTP $HTTP_CODE, elementow: $COUNT"
fi

for path in "/ja" "/ja?user=$EMAIL_A"; do
  req GET "$path" "$TOKEN_B"
  GOT="$(printf '%s' "$BODY" | jq -r '.mojemail // empty' 2>/dev/null || true)"
  if [ "$HTTP_CODE" = "200" ] && [ "$GOT" = "$EMAIL_B" ]; then
    pass "GET $path z tokenem B -> $EMAIL_B"
  else
    fail "GET $path z tokenem B -> HTTP $HTTP_CODE, mojemail='$GOT' (oczekiwano $EMAIL_B)"
  fi
done

if [ -n "$DRIVER_ID" ]; then
  rl_wait
  req POST /wystawkomentarz "$TOKEN_B" "$(jq -cn --arg id "$DRIVER_ID" --arg w "$EMAIL_B" \
    '{idKier: $id, wystawiajacy: $w, czasotrzymania: "2026-01-01 00:00:00", ocena: 1, tresc: "nie jechalem"}')"
  if [ "$HTTP_CODE" = "403" ]; then
    pass "B komentuje kierowce $DRIVER_ID bez wlasnego przejazdu -> HTTP 403"
  else
    fail "B komentuje kierowce $DRIVER_ID bez wlasnego przejazdu -> HTTP $HTTP_CODE (oczekiwano 403)"
  fi
else
  skip "B komentuje cudzego kierowce: brak kierowcy z przejazdu A"
fi

ORDER_BODY='{"lat_startowy":51.10,"lon_startowy":17.03,"lat_koncowy":51.11,"lon_koncowy":17.04,"miejsca":1}'
ANON_COMMENT='{"idKier":"1","wystawiajacy":"anon@x.pl","czasotrzymania":"2026-01-01 00:00:00","ocena":3,"tresc":"anon"}'
check_unauth() {
  local method="$1" path="$2" body="$3" limited="$4" token label
  for token in "" "deadbeef"; do
    label="bez tokenu"
    [ -n "$token" ] && label="Bearer deadbeef"
    [ "$limited" = "1" ] && rl_wait
    req "$method" "$path" "$token" "$body"
    if [ "$HTTP_CODE" = "401" ]; then
      pass "$method $path ($label) -> HTTP 401"
    else
      fail "$method $path ($label) -> HTTP $HTTP_CODE (oczekiwano 401)"
    fi
  done
}
check_unauth GET /ja "" 0
check_unauth GET /mojeprzejazdy "" 0
check_unauth POST /komentarze '{"reqidkier":"1"}' 0
check_unauth POST /zamowienie "$ORDER_BODY" 1
check_unauth POST /wystawkomentarz "$ANON_COMMENT" 1

req POST /wyloguj "$TOKEN_A"
if [ "$HTTP_CODE" = "200" ]; then
  req GET /ja "$TOKEN_A"
  if [ "$HTTP_CODE" = "401" ]; then
    pass "po /wyloguj token A -> HTTP 401 na /ja"
  else
    fail "po /wyloguj token A dalej dziala na /ja (HTTP $HTTP_CODE)"
  fi
else
  fail "/wyloguj z tokenem A -> HTTP $HTTP_CODE (oczekiwano 200)"
fi

# ------------------------------------------------- 6. rate limit (bonus)
log ""
log "[6] Rate limiting (/login, 6 zadan bez przerwy)"
sleep "$RL_WINDOW"
RL_USED=0
GOT_429=0
CODES=""
for _ in 1 2 3 4 5 6; do
  req POST /login "" "$(creds "ratelimit-$RAND@unter.pl" "zle-haslo")"
  CODES="$CODES $HTTP_CODE"
  [ "$HTTP_CODE" = "429" ] && GOT_429=1
done
if [ "$GOT_429" = "1" ]; then
  pass "limiter zwrocil 429 (kody:$CODES)"
else
  fail "brak 429 po 6 zadaniach w oknie 10 s (kody:$CODES)"
fi

# ---------------------------------------------------------------- summary
log ""
log "=========================================="
log "Podsumowanie: PASS=$PASSES FAIL=$FAILURES SKIP=$SKIPS"
if [ "$FAILURES" -gt 0 ]; then
  log "Wynik: FAIL"
  exit 1
fi
log "Wynik: OK"
exit 0
