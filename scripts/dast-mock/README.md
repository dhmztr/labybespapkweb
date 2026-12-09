# dast-mock

Mock API `unter-hs` do weryfikacji `scripts/dast-security-tests.sh` bez Dockera, Postgresa i Redisa. Nie jest używany w pipeline.

- `secure`: odwzorowuje kontrakt prawdziwego API. Parametryzowane zapytania, sanityzacja komentarzy, tożsamość wyłącznie z tokenu, 401 przy złym tokenie, 403 przy komentarzu bez przejazdu, rate limiter 5 żądań na 10 s (okno stałe) dla `/login`, `/rejestracja`, `/wystawkomentarz` i `/zamowienie`.
- `vulnerable`: celowo podatny. SQLi przez konkatenację, surowy HTML w komentarzach, tożsamość z `?user=`, brak 401, `wystawiajacy` brany z body, `/wyloguj` nie unieważnia tokenu, brak limitera, `/komentarze` zwraca `text/html`.

```bash
python3 scripts/dast-mock/mock_api.py secure 18081 &
python3 scripts/dast-mock/mock_api.py vulnerable 18082 &
bash scripts/dast-security-tests.sh http://127.0.0.1:18081 /tmp/secure.txt   # oczekiwany exit 0
bash scripts/dast-security-tests.sh http://127.0.0.1:18082 /tmp/vuln.txt     # oczekiwany exit 1, FAIL w każdej sekcji
```

Kod wyjścia 2 oznacza błąd infrastruktury, np. API niedostępne albo rejestracja nie zwróciła tokenu.
