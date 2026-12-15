# nixpkgs przypięty do konkretnych commitów, nie do kanałów. Bez tego
# `<nixpkgs>` rozwiązuje się inaczej lokalnie i inaczej w obrazie builder
# (nixos/nix:latest), więc ten sam commit potrafił przejść lokalnie i wywalić
# się na CI. Podbicie pinu = świadoma zmiana z buildem do sprawdzenia.
#
# Dwa piny, bo wymagane wersje nie współistnieją w jednej rewizji:
#   * toolchain Haskella z nixos-25.11 — GHC 9.10.3 i hedis 0.15.2
#     (hedis 0.16 zmienił `del` z `[ByteString]` na `NonEmpty ByteString`)
#   * sam kompilator Elma z nixpkgs-unstable — frontend/elm.json wymaga
#     0.19.2, a 25.11 ma jeszcze 0.19.1
# sha256 bierze się z `nix-prefetch-url --unpack <url>`.
let
  pinHaskell = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/b6018f87da91d19d0ab4cf979885689b469cdd41.tar.gz";
    sha256 = "0ln4yw7z3g9lb0x081hc0pd2j1wsx2qqf6bgmwwvdbkcl4bcy1dp";
  };
  pinElm = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/72a34294124e3cd4456561593ca31c92dfe2faa2.tar.gz";
    sha256 = "1gzr9h7riv4ab1yxrhc17jpqw9rpmvrv1s4vx6siv2cdv4cia1wy";
  };
in
{
  pkgs ? import pinHaskell { },
  pkgsElm ? import pinElm { },
}:
pkgs.mkShell {
  buildInputs = [
    pkgs.postgresql
    pkgsElm.elmPackages.elm
    (pkgs.haskellPackages.ghcWithPackages (
      p: with p; [
        servant-server
        warp
        aeson
        password
        text
        crypton
        bytestring
        containers
        postgresql-simple
        servant-swagger
        servant-swagger-ui
        swagger2
        random
        xss-sanitize
        hedis
        resource-pool
        regex-tdfa
      ]
    ))
  ];

  # baza w katalogu projektu, bez zmian w systemie
  shellHook = ''
    export PGDATA="$PWD/.pgdata"
    export PGHOST="$PWD/.pgsock"
    export PGDATABASE=unter_dev
    export PGUSER="$(whoami)"
  '';
}
