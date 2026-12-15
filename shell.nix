# nixpkgs przypięty do konkretnego commita, nie do kanału. Bez tego `<nixpkgs>`
# rozwiązuje się inaczej lokalnie i inaczej w obrazie builder (nixos/nix:latest),
# więc ten sam commit potrafił przejść lokalnie i wywalić się na CI: hedis 0.15
# ma `del :: [ByteString]`, a 0.16 `del :: NonEmpty ByteString`.
# Podbicie pinu = świadoma zmiana, z buildem do sprawdzenia, a nie niespodzianka.
let
  przypiety = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/b6018f87da91d19d0ab4cf979885689b469cdd41.tar.gz";
    sha256 = "0ln4yw7z3g9lb0x081hc0pd2j1wsx2qqf6bgmwwvdbkcl4bcy1dp";
  };
in
{
  pkgs ? import przypiety { },
}:
pkgs.mkShell {
  buildInputs = [
    pkgs.postgresql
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
        pkgs.elmPackages.elm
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
