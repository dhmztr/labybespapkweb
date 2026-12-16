// Ochrona przed clickjackingiem (X-Frame-Options/frame-ancestors ustawia serwer; to zabezpieczenie dodatkowe):
// jeśli strona została osadzona w cudzej ramce, nie pokazujemy aplikacji.
if (window.top !== window.self) {
  document.documentElement.textContent = "";
  try { window.top.location = window.self.location; } catch (e) {}
  throw new Error("Osadzanie w ramce jest zablokowane.");
}

// Sesja siedzi w ciasteczku HttpOnly + SameSite=Strict ustawianym przez backend (Max-Age 1 h), więc JS
// nie widzi tokenu. W sessionStorage trzymamy wyłącznie znacznik "mogła być sesja" z czasem logowania,
// żeby nie pytać /ja (i nie zbierać 401) przy każdej wizycie anonimowego użytkownika.
// Dodatkowo front wylogowuje po BEZCZYNNOSC; prawdziwe wygaszanie egzekwuje backend (401).
var KLUCZ_SESJI = "sesjaCzas";
var KLUCZ_OCEN = "doOceny";
var MAKS_SESJA = 60 * 60 * 1000; // tyle co Max-Age ciasteczka
var BEZCZYNNOSC = 15 * 60 * 1000;
var maSesje = false;
var oceny = {};

function wyczyscSesje() {
  try { sessionStorage.removeItem(KLUCZ_SESJI); } catch (e) {}
}
// sprzątanie po starych wersjach, które trzymały token w JS
try { localStorage.removeItem("token"); sessionStorage.removeItem("token"); sessionStorage.removeItem("tokenCzas"); } catch (e) {}
try {
  var czas = Number(sessionStorage.getItem(KLUCZ_SESJI));
  if (czas && Date.now() - czas < MAKS_SESJA) maSesje = true;
  else wyczyscSesje();
} catch (e) {}
try {
  var surowe = JSON.parse(localStorage.getItem(KLUCZ_OCEN));
  // tylko { tekst: [teksty] }; wszystko inne odrzucamy
  if (surowe && typeof surowe === "object" && !Array.isArray(surowe)) {
    Object.keys(surowe).forEach(function (k) {
      if (Array.isArray(surowe[k]) && surowe[k].every(function (x) { return typeof x === "string"; })) oceny[k] = surowe[k];
    });
  }
} catch (e) {}
var app = Elm.Main.init({ node: document.getElementById("app"), flags: { sesja: maSesje, oceny: oceny } });

// automatyczne wylogowanie po bezczynności: unieważniamy sesję na serwerze (kasuje też ciasteczko)
(function () {
  var licznik = null;
  function wyloguj() {
    var ma = false;
    try { ma = !!sessionStorage.getItem(KLUCZ_SESJI); } catch (e) {}
    if (!ma) return;
    wyczyscSesje();
    fetch("/wyloguj", { method: "POST", credentials: "same-origin" })
      .catch(function () {})
      .then(function () { location.reload(); });
  }
  function odnow() { clearTimeout(licznik); licznik = setTimeout(wyloguj, BEZCZYNNOSC); }
  ["pointerdown", "keydown", "touchstart", "scroll"].forEach(function (z) {
    addEventListener(z, odnow, { passive: true });
  });
  odnow();
})();

app.ports.zapiszToken.subscribe(function () {
  try { sessionStorage.setItem(KLUCZ_SESJI, String(Date.now())); } catch (e) {}
});
app.ports.usunToken.subscribe(function () {
  wyczyscSesje();
});
// auta do oceny, per e-mail: pozwolenie na opinię przeżywa odświeżenie strony
app.ports.zapiszOceny.subscribe(function (mapa) {
  try { localStorage.setItem(KLUCZ_OCEN, JSON.stringify(mapa)); } catch (e) {}
});

// Postęp przewijania nagłówka (0..1) w zmiennej --p: z niej CSS przesuwa taśmę kadrów.
// Elm nie ustawia stylu na #hero, więc nie nadpisze tej zmiennej przy rysowaniu.
(function () {
  var czeka = false;
  function hero() {
    czeka = false;
    var el = document.getElementById("hero");
    if (!el) return;
    var zakres = el.offsetHeight - window.innerHeight;
    var p = zakres > 0 ? Math.min(1, Math.max(0, -el.getBoundingClientRect().top / zakres)) : 0;
    el.style.setProperty("--p", p.toFixed(4));
  }
  function zaplanuj() { if (!czeka) { czeka = true; requestAnimationFrame(hero); } }
  addEventListener("scroll", zaplanuj, { passive: true });
  addEventListener("resize", zaplanuj);
  new MutationObserver(zaplanuj).observe(document.body, { childList: true });
  hero();
})();

// Wejścia sekcji: elementy z data-wejdz dostają data-widoczne, gdy wjadą na ekran.
(function () {
  if (!("IntersectionObserver" in window)) return;
  document.documentElement.classList.add("ruch");
  var io = new IntersectionObserver(function (wpisy) {
    wpisy.forEach(function (w) {
      if (w.isIntersecting) { w.target.setAttribute("data-widoczne", ""); io.unobserve(w.target); }
    });
  }, { rootMargin: "0px 0px -8% 0px" });
  function obserwuj() {
    document.querySelectorAll("[data-wejdz]:not([data-obserwowane])").forEach(function (el) {
      el.setAttribute("data-obserwowane", "");
      io.observe(el);
    });
  }
  new MutationObserver(obserwuj).observe(document.body, { childList: true, subtree: true });
  obserwuj();
})();
