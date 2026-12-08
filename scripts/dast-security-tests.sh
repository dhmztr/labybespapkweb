#!/usr/bin/env bash
set -uo pipefail

TARGET_URL="${1:-http://localhost:8080}"
REPORT_FILE="${2:-dast-reports/custom-dast-report.txt}"

mkdir -p "$(dirname "$REPORT_FILE")"
: > "$REPORT_FILE"

FAILURES=0

log() {
  echo "$1" | tee -a "$REPORT_FILE"
}

log "=========================================="
log "Custom DAST Security Tests (SQLi, XSS, IDOR)"
log "Target: $TARGET_URL"
log "Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
log "=========================================="
log ""

# 1. SQL Injection (SQLi) checks
log "[1/3] SQL Injection (SQLi) tests"
SQLI_PAYLOADS=(
  "' OR '1'='1"
  "1; DROP TABLE kierowcy;--"
  "' UNION SELECT NULL,NULL--"
)

for payload in "${SQLI_PAYLOADS[@]}"; do
  RESPONSE=$(curl -sS -w "\n%{http_code}" --get \
    --data-urlencode "q=$payload" \
    --data-urlencode "id=$payload" \
    "$TARGET_URL/kierowcy" || printf "\n000")
  HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
  BODY=$(echo "$RESPONSE" | sed '$d')

  if [ "$HTTP_CODE" = "500" ] || echo "$BODY" | grep -qiE "(syntax error at or near|postgresql|sqlstate|unterminated quoted string|pq:)"; then
    log "  [FAIL] SQLi: Podejrzenie podatności dla payloadu: $payload (HTTP $HTTP_CODE)"
    FAILURES=$((FAILURES + 1))
  else
    log "  [PASS] SQLi: Brak błędów SQL / HTTP 500 dla payloadu: $payload (HTTP $HTTP_CODE)"
  fi
done
log ""

# 2. Cross-Site Scripting (XSS) checks
log "[2/3] Cross-Site Scripting (XSS) tests"
XSS_PAYLOADS=(
  "<script>alert(1)</script>"
  "\"><img src=x onerror=alert(1)>"
)

for endpoint in "/" "/kierowcy"; do
  for payload in "${XSS_PAYLOADS[@]}"; do
    RESPONSE=$(curl -sS -w "\n%{http_code}" --get \
      --data-urlencode "q=$payload" \
      --data-urlencode "msg=$payload" \
      "$TARGET_URL$endpoint" || printf "\n000")
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')

    if echo "$BODY" | grep -qF "$payload"; then
      log "  [FAIL] XSS: Niesanitowane odbicie payloadu na $endpoint: $payload (HTTP $HTTP_CODE)"
      FAILURES=$((FAILURES + 1))
    else
      log "  [PASS] XSS: Brak odbicia surowego payloadu na $endpoint (HTTP $HTTP_CODE)"
    fi
  done
done
log ""

# 3. IDOR (Insecure Direct Object Reference) checks
log "[3/3] IDOR (Broken Access Control) tests"
IDOR_ENDPOINTS=(
  "/uzytkownicy/1"
  "/uzytkownicy/2"
  "/admin"
  "/konto/1"
  "/profil/1"
  "/zamowienia/1"
)

for endpoint in "${IDOR_ENDPOINTS[@]}"; do
  RESPONSE=$(curl -sS -w "\n%{http_code}" "$TARGET_URL$endpoint" || printf "\n000")
  HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
  BODY=$(echo "$RESPONSE" | sed '$d')

  if [ "$HTTP_CODE" = "200" ] && echo "$BODY" | grep -qiE "(password|haslo|hash|secret|token|email)"; then
    log "  [FAIL] IDOR: Nieautoryzowany dostęp do wrażliwych danych pod $endpoint (HTTP $HTTP_CODE)"
    FAILURES=$((FAILURES + 1))
  else
    log "  [PASS] IDOR: Brak wycieku wrażliwych danych bez autoryzacji na $endpoint (HTTP $HTTP_CODE)"
  fi
done

DRIVERS_BODY=$(curl -sS "$TARGET_URL/kierowcy" || true)
if echo "$DRIVERS_BODY" | grep -qiE "\"(password|haslo|password_hash|secret|token)\""; then
  log "  [FAIL] IDOR/Data Exposure: Endpoint /kierowcy ujawnia wrażliwe pola (hasło/token)."
  FAILURES=$((FAILURES + 1))
else
  log "  [PASS] IDOR/Data Exposure: Endpoint /kierowcy nie ujawnia pól z hasłami/tokenami."
fi
log ""

log "=========================================="
if [ "$FAILURES" -gt 0 ]; then
  log "RESULT: FAILED ($FAILURES wykrytych problemów bezpieczeństwa)"
  exit 1
else
  log "RESULT: PASSED (0 krytycznych problemów SQLi/XSS/IDOR)"
  exit 0
fi
