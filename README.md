# unter-hs

Symulator ride-hailingu (klon Ubera) — backend w Haskellu (Servant,
PostgreSQL, Redis) i frontend w Elmie z mapą 3D Wrocławia. Kierowcy to
wątki (`forkIO`) poruszające się losowo po mieście, dopóki nie dostaną
zamówienia — wtedy jadą po klienta, a potem do celu.

## Co jest w środku

* **Logowanie/rejestracja** — argon2id, sesje w Redisie
* **Symulacja kierowców** — każdy kierowca to osobny wątek, losowy ruch
  wewnątrz granic miasta (ray casting, nie poza polygon), dopasowanie
  najbliższego wolnego kierowcy do zamówienia, trasa dwuetapowa (odbiór →
  cel)
* **Zamówienia** — zapisywane do Postgresa (`rides`), historia per user
  (`/mojeprzejazdy`), blokada drugiego zamówienia póki poprzednie trwa
* **Komentarze/opinie** o kierowcach — autoryzowane, sanityzowane (XSS),
  walidowane, data/autor ustalane po stronie serwera
* **Rate limiting** po IP (licznik w oknie czasowym, nie tylko cooldown)
* **Frontend 3D** — modele aut i mapa Wrocławia (Three.js + podkład z Esri),
  zapasowa płaska mapa 2D bez WebGL
* **Docker/k8s** — multistage, non-root obraz; manifesty k8s + Flux

## API

| metoda | ścieżka | nagłówki | odpowiedź |
|---|---|---|---|
| `GET` | `/` | | strona aplikacji (Elm) |
| `GET` | `/zdrowie` | | `200 "ok"` |
| `POST` | `/login` | `content-type: application/json` | `200 {"token":"<64 hex>"}` albo `401` |
| `POST` | `/rejestracja` | `content-type: application/json` | `200 {"token":"<64 hex>"}` (loguje od razu), `409` gdy email zajęty |
| `GET` | `/ja` | `Authorization: Bearer <token>` | `200 {"mojemail":"...","przejadz": null \| "<idKierowcy>","rola":"client"}` albo `401` |
| `POST` | `/wyloguj` | `Authorization: Bearer <token>` | `200` (usuwa token z Redisa) |
| `GET` | `/kierowcy` | | `200 [Kierowca]` — pozycje, `cel`, `celKoncowy`, wolne miejsca |
| `POST` | `/zamowienie` | `Authorization: Bearer <token>`, JSON | `200 Kierowca` (dopasowany, z ustawionym `cel`), `400`/`401`/`403`/`409` (już masz aktywny przejazd) |
| `GET` | `/mojeprzejazdy` | `Authorization: Bearer <token>` | `200 [Przejazd]` — historia z `rides` |
| `POST` | `/komentarze` | `Authorization: Bearer <token>`, `{"reqidkier":"..."}` | `200 [Komentarz]` dla danego kierowcy |
| `POST` | `/wystawkomentarz` | `Authorization: Bearer <token>`, JSON | `200 "OK"`, `406` gdy walidacja nie przeszła |
| `GET` | `/admin/uzytkownicy` | `Authorization: Bearer <token>` | `200 [Uzytkownik]` tylko dla roli `admin`, inaczej `403` |
| `GET` | `/swagger-ui` | | interaktywna dokumentacja API |

Ciało `/login`/`/rejestracja`: `{"email":"...","haslo":"..."}`.
Ciało `/zamowienie`: `{"lat_startowy","lon_startowy","lat_koncowy","lon_koncowy","miejsca"}`.

Uwierzytelnienie przyjmuje dwa źródła tokenu i sprawdza je w tej kolejności:
nagłówek `Authorization: Bearer <64 hex>` albo ciasteczko `sesja` (HttpOnly,
ustawiane przez `/login` i `/rejestracja`). Goły token bez prefiksu `Bearer `
dostaje `401`, tak samo jak token o innej długości niż 64 znaki hex — taki
nawet nie trafia do Redisa.

Odpowiedzi `5xx` mają stałe ciało `{"blad":"Blad serwera"}`; komunikaty
walidacji `4xx` zostają, bo są dla użytkownika, a nie o wnętrzu aplikacji.

## Wymagania

* GHC 9.10 z pakietami w `shell.nix`: `servant-server`, `warp`, `aeson`,
  `password`, `text`, `crypton`, `bytestring`, `containers`,
  `postgresql-simple`, `resource-pool`, `hedis`, `servant-swagger`,
  `servant-swagger-ui`, `swagger2`, `random`, `xss-sanitize`
* Elm 0.19.1 (tylko do zbudowania frontendu)
* PostgreSQL 15+ i Redis (schemat w `migrations/`, patrz niżej)

Przy nixie nie instalujesz niczego ręcznie, `shell.nix` ma wszystko poza
Redisem — tego lokalnie (bez Dockera) nie masz, patrz sekcja Docker Compose.

`shell.nix` przypina nixpkgs do konkretnych commitów, nie do kanałów, więc
`nix-shell` daje to samo lokalnie i w obrazie builder. Bez tego ten sam commit
potrafił przejść lokalnie i wywalić się na CI, bo kanał w `nixos/nix:latest`
podrzucał inne wersje niż kanał lokalny.

Piny są dwa, bo wymagane wersje nie współistnieją w jednej rewizji:

* **toolchain Haskella** z `nixos-25.11` — GHC 9.10.3 i hedis 0.15.2. W hedisie
  0.16 `del` zmienił typ z `[ByteString]` na `NonEmpty ByteString`, co wywracało
  build na nowszym kanale
* **kompilator Elma** z `nixpkgs-unstable` — `frontend/elm.json` wymaga 0.19.2,
  a 25.11 ma jeszcze 0.19.1

Podbicie pinu to zmiana URL-a i `sha256` z `nix-prefetch-url --unpack <url>`,
więc aktualizacja toolchainu jest świadoma i ma build do sprawdzenia.

## Baza danych

Schemat w repo: `migrations/001_init.sql` (`users`, `vehicles`, `rides`,
`password_reset_tokens`), `migrations/002_comments.sql` (`komentarze`,
z `CHECK` constraintami pilnującymi tego samego co walidacja po stronie
Haskella — długości, zakres oceny) i `migrations/004_rbac.sql` (domknięcie
kolumny `role`: `NOT NULL`, `CHECK` na trzy dozwolone wartości, indeks).
Docker Compose odpala wszystkie automatycznie przy pierwszym starcie
kontenera postgresa; lokalnie trzeba ręcznie:

```bash
./baza.sh psql -d "$PGDATABASE" -f migrations/001_init.sql
./baza.sh psql -d "$PGDATABASE" -f migrations/002_comments.sql
./baza.sh psql -d "$PGDATABASE" -f migrations/004_rbac.sql
```

Rejestracja zawsze tworzy konto z rolą `client`, więc admina nie da się
przyznać sobie przez API — tylko ręcznie w bazie:

```bash
./baza.sh psql -c "UPDATE users SET role='admin' WHERE email='ty@przyklad.pl';"
```

`vehicles` nie jest seedowane migracją — backend wczytuje z niej same `id`
przy starcie i generuje każdemu kierowcy losową pozycję/liczbę miejsc w
pamięci (nie w bazie). Żeby `/kierowcy` cokolwiek zwróciło, potrzebujesz
chociaż kilku wierszy:

```bash
./baza.sh psql -c "INSERT INTO vehicles (registration_number, model) VALUES ('WR12345','Toyota');"
```

Kolumna na którą backend jest szczególnie wyczulony: `password_hash` musi
być `text`, nie `varchar(60)` — hash argon2id ma ~97 znaków, `varchar(60)`
uciąłby go bez błędu i logowanie przestałoby działać w sposób trudny do
zdiagnozowania.

Połączenie do Postgresa idzie przez pulę (`Data.Pool`, max 10 połączeń,
60s idle timeout) — handlery nie dzielą jednego gołego `Connection`
między wątkami. Zmienne środowiskowe standardowe: `PGHOST`, `PGDATABASE`,
`PGUSER`, `PGPASSWORD`.

## Sesje (Redis)

Tokeny żyją w Redisie (`token -> email`), nie w pamięci procesu — restart
appki nie wylogowuje wszystkich. Jeden email może mieć wiele aktywnych
tokenów naraz (różne urządzenia); `/wyloguj` kasuje tylko ten jeden token
z requestu. `R.Connection` z `hedis` to w środku pula połączeń, bezpieczna
do współdzielenia między wątkami bez dodatkowego locka.

## Linux (nix)

```bash
nix-shell
./baza.sh start

# frontend: BEZ tego kroku strona jest biała
cd frontend && nix-shell -p elmPackages.elm \
  --run 'elm make src/Main.elm --output=public/elm.js' && cd ..

runghc Main.hs       # http://localhost:8080
```

Dwie rzeczy, które łatwo przegapić:

1. Serwer musi być odpalany z katalogu `unter-hs/`, bo ścieżka do plików
   statycznych (`frontend/public`) jest relatywna.
2. `elm.js` nie odbudowuje się sam. Po każdej zmianie w `src/Main.elm`
   powtórz `elm make`.

Lokalnie (bez Dockera) **nie ma Redisa pod ręką** — `runghc Main.hs` padnie
przy starcie próbując połączyć się z hostem `redis`, którego nie ma poza
siecią `podman-compose`. Do testowania backendu z sesjami używaj Docker
Compose (niżej); `baza.sh` zarządza tylko lokalnym Postgresem.

Grafika 3D (modele aut i mapa Wrocławia) siedzi w `frontend/public/unter3d.js`
jako dwa custom elementy, `<unter-auto>` i `<unter-miasto>`, które Elm
renderuje jak zwykłe tagi. Three.js (0.160.0) ładuje się z jsdelivr, a podkład
mapy z serwerów Esri, więc przeglądarka potrzebuje internetu. Bez WebGL
strona pokazuje zapasową płaską mapę 2D z Elma. Frontend ma cztery widoki:
mapa z autami, zamówienie przejazdu, historia przejazdów, komentarze.

Szybki test z konsoli (lokalnie, bez Redisa to się nie uda — patrz wyżej):

```bash
curl -s -X POST localhost:8080/login -H 'content-type: application/json' \
  -d '{"email":"a@b.pl","haslo":"tajne"}'
curl -s localhost:8080/ja -H 'Authorization: Bearer <64 hex>'
```

## Docker Compose

Jedyny pełny sposób odpalenia całości (postgres + redis + appka) lokalnie:

```bash
cp .env.example .env   # ustawia POSTGRES_USER/PASSWORD/DB
docker compose up --build   # albo: podman-compose up --build
# appka: http://localhost:8081, postgres na hoście: 5433 (nie 5432)
```

`Dockerfile` jest multistage — finalny obraz bez toolchaina Nixa i bez
roota. Po `Ctrl+C` kontenery zostają zatrzymane, nie usunięte — przed
kolejnym `up` zrób `down`, inaczej dostaniesz "container already exists".
Appka czyta `vehicles` z bazy tylko raz, przy starcie — nowe wiersze
wstawione w locie wymagają restartu kontenera appki
(`podman restart unter_app`), nie całego stosu.

## Kubernetes / Flux

Manifesty w `k8s/` (namespace `unter`, sekrety zamiast plaintext haseł, PVC
dla Postgresa, hasło na Redisa, Flux `GitRepository`+`Kustomization`
śledzące ten branch). CI (`.github/workflows/ci.yml`) buduje i pushuje obraz
do GHCR z tagiem `github.sha` przy każdym pushu na `main`/`devops-test`.

## Windows

`nix-shell` nie działa na Windowsie natywnie. Dwie drogi:

### WSL2 (prościej)

```powershell
wsl --install -d Ubuntu
```

W Ubuntu zainstaluj nixa i dalej postępuj jak w sekcji Linux:

```bash
sh <(curl -L https://nixos.org/nix/install) --daemon
```

### Natywnie, bez nixa

1. [GHCup](https://www.haskell.org/ghcup/), GHC 9.10 i cabal
2. [PostgreSQL](https://www.postgresql.org/download/windows/) i Redis dla Windows
3. `cabal install --lib` z listą pakietów z sekcji Wymagania
4. [Elm 0.19.1](https://github.com/elm/compiler/releases), potem
   `elm make src/Main.elm --output=public/elm.js` w katalogu `frontend`
5. Ustaw zmienne `PGHOST`, `PGDATABASE`, `PGUSER`, `PGPASSWORD`
6. `runghc Main.hs` z katalogu `unter-hs`

## Bezpieczeństwo

Warstwa bezpieczeństwa siedzi w `Security.hs` (middleware, polityka haseł,
sesja) i w `Apis.hs` (uwierzytelnienie, autoryzacja, walidacja). Testy
w `test/Spec.hs` sprawdzają ją bez serwera: `runghc -i. test/Spec.hs`.

### Walidacja i sanityzacja wejścia

* `/zamowienie`: oba punkty muszą leżeć w granicach miasta (ten sam
  wielokąt `cityQuad`, po którym poruszają się kierowcy) — poprzedni test
  „współrzędna > 0" przepuszczał adresy z drugiej półkuli. Liczba pasażerów
  1..5, zgodnie z tym, ile miejsc faktycznie generuje flota
* `/komentarze` i `/wystawkomentarz`: identyfikator kierowcy musi być
  liczbą (trafia potem do kolumny `INT`), długości i zakres oceny
  walidowane po stronie Haskella **i** przez `CHECK` na bazie
* token sesji: dokładnie 64 znaki hex, sprawdzane przed odpytaniem Redisa
* email: regex + limit 254 znaków
* błędy parserów (aeson, nagłówki) zastępowane stałym komunikatem, żeby nie
  cytowały wnętrza requestu ani nazw pól

### SQL Injection

Wszystkie zapytania idą przez `postgresql-simple` z placeholderami `?`
i krotką parametrów — sterownik wysyła je jako parametry zapytania, nigdy
jako sklejony tekst. W kodzie nie ma ani jednej konkatenacji SQL-a.

### XSS

Treść, autor i identyfikator komentarza przechodzą przez `xss-sanitize`,
więc `<script>` nie przeżywa zapisu do bazy. Nagłówek CSP (niżej) jest
drugą warstwą po stronie przeglądarki.

### Kontrola dostępu (RBAC)

* role w kolumnie `users.role`: `client`, `driver`, `admin`, domknięte
  `CHECK`-iem i `NOT NULL` (`004_rbac.sql`)
* `/admin/uzytkownicy` wymaga roli `admin`; każde odrzucenie ląduje
  w logach jako `ACCESS_DENIED` z emailem, rolą posiadaną i wymaganą
* rejestracja zawsze nadaje `client` — awansu nie da się wymusić requestem
* każdy chroniony endpoint przechodzi przez jedną funkcję `uwierzytelnij`,
  więc nie ma ścieżki, która omija sprawdzenie tokenu

### Sesja i ciasteczka

* tokeny: 32 bajty z systemowego CSPRNG (256 bitów entropii), trzymane
  w Redisie z `SETEX` 1h — wygasają same
* `/login` i `/rejestracja` ustawiają ciasteczko `sesja` z `HttpOnly`
  (niedostępne dla JS), `Secure` (tylko po TLS) i `SameSite=Strict`
  (ochrona przed CSRF, bo przeglądarka nie dołączy go do żądania
  z obcej witryny). `Max-Age` równe TTL w Redisie
* lokalnie `COOKIE_SECURE=false` zdejmuje `Secure`, bo bez TLS przeglądarka
  takiego ciasteczka w ogóle nie odeśle. Na produkcji tej zmiennej się nie ustawia
* `/wyloguj` kasuje token z Redisa i wygasza ciasteczko (`Max-Age=0`)

### Hasła

* **argon2id** (`m=65536, t=2, p=1`) z solą generowaną per hasło przez
  bibliotekę; hasło jawne nigdy nie trafia do bazy ani do logów
* **pieprz**: `PASSWORD_PEPPER` z env, HMAC-SHA256 nad hasłem przed argon2.
  Sekret leży poza bazą, więc sam wyciek tabeli `users` nie wystarcza do
  łamania offline. Pusta wartość = zachowanie zgodne z hashami sprzed
  wdrożenia; ustawienie pieprza unieważnia wszystkie istniejące hasła
* polityka: min. 12 znaków, mała i wielka litera, cyfra, znak specjalny,
  maks. 128 znaków (żeby żądanie nie kazało argon2 mielić megabajta)
* weryfikacja hasła wykonuje tę samą pracę dla adresów istniejących
  i nieistniejących, więc czas odpowiedzi nie ujawnia które konta istnieją
  (zweryfikowane pomiarem: ~0,28s vs ~0,31s, nierozróżnialne)

### Nagłówki bezpieczeństwa

Dokładane przez middleware do **każdej** odpowiedzi, także błędów i plików
statycznych:

| nagłówek | wartość | przed czym chroni |
|---|---|---|
| `Content-Security-Policy` | `default-src 'none'` + whitelista | wstrzyknięty JS/CSS/iframe/font |
| `X-Frame-Options` | `DENY` | clickjacking |
| `X-Content-Type-Options` | `nosniff` | MIME sniffing |
| `Strict-Transport-Security` | `max-age=63072000; includeSubDomains` | downgrade do HTTP |
| `Referrer-Policy` | `no-referrer` | wyciek URL-a (i tokenu w nim) do obcych witryn |

Dwie rzeczy warte uwagi:

1. Polityka CSP w nagłówku musi zostać zgodna z tą w `<meta http-equiv>`
   w `index.html` — przeglądarka stosuje **część wspólną** obu, więc rozjazd
   zablokowałby legalne zasoby (Three.js z jsdelivr, kafelki Esri, fonty
   Google). Nagłówek dokłada `frame-ancestors`, który w wariancie `<meta>`
   jest ignorowany.
2. `/swagger-ui` dostaje osobną, luźniejszą politykę, bo bootstrapuje się
   skryptem inline — polityka aplikacji by go wyłączyła.

Nagłówek `Server` jest wyłączony (`setServerName ""`), więc wersja Warpa
nie wycieka.

### HTTPS i CORS

* ALB ma **wyłącznie** listener na 443 (`terraform/compute.tf`); portu 80 nie
  ma w ogóle, więc nie ma czego przekierowywać. Grupa bezpieczeństwa
  przepuszcza tylko 443
* CORS: lista dozwolonych originów w `CORS_ORIGINS` (po przecinku). Pusta
  (domyślnie) = zero nagłówków CORS, czyli dostęp tylko z tego samego
  originu — frontend serwuje ta sama aplikacja, więc to właściwy stan.
  Obcy `Origin` nie dostaje `Access-Control-Allow-Origin` i przeglądarka
  blokuje odczyt odpowiedzi

### Logi i monitoring

Logi idą na stdout, a stamtąd przez `awslogs` do CloudWatch (grupa
w `terraform/compute.tf`), czyli centralny punkt jest po stronie infry, nie
aplikacji. Tagowane zdarzenia:

* `LOGIN_OK` / `LOGIN_FAILED` / `REGISTER_OK` / `REGISTER_FAILED` — z emailem,
  z handlera
* `AUTH_OK` / `AUTH_FAILED` — z IP, metodą, ścieżką i kodem, z middleware;
  dwie linie na jedną próbę, bo email zna handler, a IP middleware
* `ACCESS_DENIED` — odrzucenie przez RBAC
* `RATE_LIMITED`, `APP_ERROR`, `HTTP_ERROR`

### Rate limiting

* limit ogólny: 100 żądań / 10 s na IP, na **każdym** endpoincie
* limit ostry: 5 żądań / 10 s na IP na `/login`, `/rejestracja`,
  `/zamowienie`, `/wystawkomentarz`, `/admin/uzytkownicy`
* okno stałe, cała operacja w jednym `modifyMVar` — poprzednia wersja
  czytała i zapisywała osobno, więc dwa równoległe żądania potrafiły
  nadpisać sobie licznik i ominąć limit
* mapa liczników jest przycinana po przekroczeniu 10 000 kluczy; wcześniej
  każde nowe IP zostawało w pamięci na zawsze
* `X-Forwarded-For` brany pod uwagę **tylko** przy `TRUST_ALB_PROXY=true`,
  bo bezpośrednio z internetu klient dopisałby go sobie sam i rozbroił limiter

### Zmienne środowiskowe

| zmienna | domyślnie | po co |
|---|---|---|
| `PASSWORD_PEPPER` | puste | pieprz do haseł; zmiana unieważnia hasła |
| `COOKIE_SECURE` | `true` | `false` tylko lokalnie, bez TLS |
| `CORS_ORIGINS` | puste | lista originów po przecinku |
| `TRUST_ALB_PROXY` | `false` | `true` za ALB — włącza czytanie `X-Forwarded-For` |

### Czego świadomie brakuje

* brak rotacji haseł: tabela `password_reset_tokens` istnieje od
  `001_init.sql`, ale nie ma endpointu, który by z niej korzystał
* brak 2FA, mimo kolumn `is_2fa_enabled` i `two_factor_secret` w `users`
* rate limiting jest per-instancja (licznik w `MVar`), więc przy kilku
  zadaniach ECS limit mnoży się przez ich liczbę; wspólny licznik
  wymagałby przeniesienia go do Redisa
* cache'owanie odczytów (`/komentarze`, `/mojeprzejazdy`) idzie zawsze do
  Postgresa, zero warstwy cache przed bazą
