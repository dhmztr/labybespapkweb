module View.Admin exposing (widokAdmina)

import Html exposing (Html, div, h1, p, span, text)
import Html.Attributes exposing (class)
import Types exposing (..)


-- panel administratora (widoczny tylko dla roli "admin"; uprawnienia egzekwuje backend)


widokAdmina : Sesja -> List (Html Msg)
widokAdmina s =
    [ h1 [ class "panel__tytul" ] [ text "Użytkownicy" ]
    , case s.admin of
        AdminPusty ->
            text ""

        AdminLaduje ->
            p [ class "podpowiedz" ] [ text "Ładowanie użytkowników…" ]

        AdminBrakDostepu ->
            p [ class "blad" ] [ text "Brak dostępu." ]

        AdminBlad ->
            p [ class "blad" ] [ text "Nie udało się pobrać listy użytkowników." ]

        AdminGotowy lista ->
            div [ class "opinie" ]
                (p [ class "opinie__srednia" ] [ text ("Liczba użytkowników: " ++ String.fromInt (List.length lista)) ]
                    :: List.map widokUzytkownika lista
                )
    ]


{-| e-mail trafia do drzewa wyłącznie jako text, więc Elm go escapuje
-}
widokUzytkownika : Uzytkownik -> Html Msg
widokUzytkownika u =
    div [ class "opinia" ]
        [ div [ class "opinia__naglowek" ]
            [ span [ class "opinia__autor" ] [ text ("#" ++ String.fromInt u.id ++ " · " ++ u.email) ]
            , span [ class "etykieta" ] [ text (opisRoli u.rola) ]
            ]
        , text ("Utworzono: " ++ String.left 16 u.utworzony)
        ]


opisRoli : String -> String
opisRoli rola =
    case rola of
        "admin" ->
            "Administrator"

        "driver" ->
            "Kierowca"

        "client" ->
            "Klient"

        inna ->
            inna
