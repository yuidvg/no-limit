{
  description = "noli server – recording sync + STT pipeline";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        python = pkgs.python312;

        dev-up = pkgs.writeShellScriptBin "dev-up" ''
          set -euo pipefail
          cd "$(${pkgs.git}/bin/git rev-parse --show-toplevel)/server"

          export PGDATA="$PWD/.pgdata"

          # PostgreSQL
          if [ ! -d "$PGDATA" ]; then
            ${pkgs.postgresql_16}/bin/initdb -D "$PGDATA" --no-locale --encoding=UTF8
            echo "unix_socket_directories = '/tmp'" >> "$PGDATA/postgresql.conf"
            echo "listen_addresses = 'localhost'" >> "$PGDATA/postgresql.conf"
          fi
          ${pkgs.postgresql_16}/bin/pg_isready -p 5432 -h localhost -q 2>/dev/null \
            || ${pkgs.postgresql_16}/bin/pg_ctl start -D "$PGDATA" -l "$PGDATA/log" -o "-p 5432 -k /tmp" -w
          ${pkgs.postgresql_16}/bin/createdb -h localhost -p 5432 noli 2>/dev/null || true

          # Python venv
          [ -d .venv ] || ${python}/bin/python -m venv .venv
          source .venv/bin/activate
          [ -f .venv/.deps-installed ] || { pip install -e ".[dev]" --quiet && touch .venv/.deps-installed; }

          # .env
          [ -f .env ] || cp .env.example .env

          echo "PostgreSQL: localhost:5432/noli"
          echo "Starting uvicorn on 0.0.0.0:8000..."
          exec uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload
        '';
      in
      {
        packages.dev-up = dev-up;

        apps.default = {
          type = "app";
          program = "${dev-up}/bin/dev-up";
        };

        devShells.default = pkgs.mkShell {
          buildInputs = [
            python
            python.pkgs.pip
            python.pkgs.virtualenv
            pkgs.postgresql_16
            pkgs.process-compose
            dev-up
          ];

          shellHook = ''
            export PGDATA="$PWD/.pgdata"
            export PGHOST="/tmp"
            export PGPORT="5432"
            export DATABASE_URL="postgresql://$(whoami)@localhost:5432/noli"

            if [ ! -d ".venv" ]; then
              python -m venv .venv
            fi
            source .venv/bin/activate
            [ -f .venv/.deps-installed ] || { pip install -e ".[dev]" --quiet && touch .venv/.deps-installed; }
          '';
        };
      }
    );
}
