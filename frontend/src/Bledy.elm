module Bledy exposing (..)

import Html exposing (a)
import Http
import Types exposing (..)


{-| Backend odrzuca hasła krótsze niż 9 znaków i e-maile bez formy a@b.c (400);
te same reguły sprawdzamy lokalnie, żeby nie marnować próby z limitu.
-}
minDlugoscHasla : Int
minDlugoscHasla =
    12


maxDlugoscHasla : Int
maxDlugoscHasla =
    128


maxDlugoscEmaila : Int
maxDlugoscEmaila =
    254


maxDlugoscOpinii : Int
maxDlugoscOpinii =
    500


{-| polityka haseł (tylko rejestracja): mała i duża litera, cyfra oraz znak specjalny (tak jak w backendzie)
-}
mocneHaslo : String -> Bool
mocneHaslo haslo =
    String.any Char.isLower haslo
        && String.any Char.isUpper haslo
        && String.any Char.isDigit haslo
        && String.any (\c -> not (Char.isAlphaNum c) && Char.toCode c >= 32) haslo


{-| znaki sterujące (w tym nowe linie i NUL) nie mają czego szukać w e-mailu ani haśle
-}
bezZnakowSterujacych : String -> Bool
bezZnakowSterujacych =
    not << String.any (\c -> Char.toCode c < 32 || Char.toCode c == 127)


sprawdzLogowanie : String -> String -> Maybe String
sprawdzLogowanie email haslo =
    if not (poprawnyEmail email) then
        Just "Podaj poprawny adres e-mail."

    else if String.isEmpty haslo || String.length haslo > maxDlugoscHasla then
        Just "Nieprawidłowy e-mail lub hasło."

    else
        Nothing


{-| zakresy zgodne z geografią i z formularzem (1-4 osoby)
-}
sprawdzZamowienie : Float -> Float -> Float -> Float -> Int -> Maybe String
sprawdzZamowienie sLat sLon cLat cLon miejsca =
    let
        wZakresie lat lon =
            lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180 && not (isNaN lat) && not (isNaN lon)
    in
    if not (wZakresie sLat sLon && wZakresie cLat cLon) then
        Just "Współrzędne poza dozwolonym zakresem."

    else if miejsca < 1 || miejsca > 4 then
        Just "Liczba osób musi mieścić się w przedziale 1–4."

    else
        Nothing


poprawnyEmail : String -> Bool
poprawnyEmail email =
    if String.length email > maxDlugoscEmaila || not (bezZnakowSterujacych email) then
        False

    else
        poprawnyFormatEmaila email


poprawnyFormatEmaila : String -> Bool
poprawnyFormatEmaila email =
    case String.split "@" email of
        [ lokalna, domena ] ->
            let
                bezSpacji s =
                    not (String.isEmpty s) && not (String.contains " " s)
            in
            bezSpacji lokalna
                && bezSpacji domena
                && (case String.split "." domena of
                        czesci ->
                            List.length czesci >= 2 && List.all (not << String.isEmpty) czesci
                   )

        _ ->
            False


sprawdzRejestracje : String -> String -> String -> Maybe String
sprawdzRejestracje email haslo powtorz =
    if not (poprawnyEmail email) then
        Just "Podaj poprawny adres e-mail."

    else if String.length haslo < minDlugoscHasla then
        Just ("Hasło jest za krótkie — minimum " ++ String.fromInt minDlugoscHasla ++ " znaków.")

    else if String.length haslo > maxDlugoscHasla then
        Just ("Hasło jest za długie — maksimum " ++ String.fromInt maxDlugoscHasla ++ " znaków.")

    else if not (mocneHaslo haslo) then
        Just "Hasło musi zawierać małą literę, wielką literę, cyfrę i znak specjalny."

    else if haslo /= powtorz then
        Just "Hasła nie są takie same."

    else
        Nothing


opisBleduRejestracji : Http.Error -> String
opisBleduRejestracji blad =
    case blad of
        Http.BadStatus 400 ->
            "Niepoprawny e-mail albo hasło niespełniające wymagań (minimum " ++ String.fromInt minDlugoscHasla ++ " znaków)."

        Http.BadStatus 409 ->
            "Konto z tym adresem e-mail już istnieje. Zaloguj się."

        Http.BadStatus 429 ->
            "Za dużo prób naraz. Odczekaj 10 sekund i spróbuj ponownie."

        _ ->
            opisBledu blad


opisBledu : Http.Error -> String
opisBledu blad =
    case blad of
        Http.BadStatus 401 ->
            "Nieprawidłowy e-mail lub hasło."

        Http.BadStatus 409 ->
            "Konto z tym adresem e-mail już istnieje."

        Http.BadStatus 429 ->
            "Za dużo prób logowania. Spróbuj ponownie za kilka minut."

        Http.NetworkError ->
            "Brak połączenia z serwerem."

        _ ->
            "Coś poszło nie tak. Spróbuj ponownie."


opisBleduZamowienia : Http.Error -> String
opisBleduZamowienia blad =
    case blad of
        Http.BadStatus 400 ->
            "Niepoprawne zamówienie. Sprawdź współrzędne i liczbę miejsc."

        Http.BadStatus 409 ->
            "Masz już aktywny przejazd."

        Http.BadStatus 429 ->
            "Za dużo prób naraz. Zamówienie złożysz za 10 sekund."

        Http.BadStatus 503 ->
            "Brak wolnego auta. Spróbuj za chwilę."

        Http.NetworkError ->
            "Brak połączenia z serwerem."

        _ ->
            "Coś poszło nie tak. Spróbuj ponownie."


opisBleduOpinii : Http.Error -> String
opisBleduOpinii blad =
    case blad of
        Http.BadStatus 429 ->
            "Za dużo prób naraz. Opinię dodasz za 10 sekund."

        _ ->
            "Nie udało się dodać opinii. Spróbuj ponownie."
