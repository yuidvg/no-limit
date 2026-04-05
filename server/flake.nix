{
  description = "noli server – chunk ingest + STT pipeline";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        python = pkgs.python312;
      in
      {
        devShells.default = pkgs.mkShell {
          buildInputs = [
            python
            python.pkgs.pip
            python.pkgs.virtualenv
            pkgs.postgresql_16
            pkgs.process-compose
          ];

          shellHook = ''
            export PGDATA="$PWD/.pgdata"
            export PGHOST="/tmp"
            export PGPORT="5432"
            export DATABASE_URL="postgresql://$(whoami)@localhost:5432/noli"

            if [ ! -d "$PGDATA" ]; then
              echo "Initializing PostgreSQL data directory..."
              initdb -D "$PGDATA" --no-locale --encoding=UTF8
              echo "unix_socket_directories = '/tmp'" >> "$PGDATA/postgresql.conf"
              echo "listen_addresses = 'localhost'" >> "$PGDATA/postgresql.conf"
            fi

            if [ ! -d ".venv" ]; then
              echo "Creating Python virtualenv..."
              python -m venv .venv
            fi
            source .venv/bin/activate

            if [ ! -f ".venv/.deps-installed" ]; then
              echo "Installing Python dependencies..."
              pip install -e ".[dev]" --quiet
              touch .venv/.deps-installed
            fi
          '';
        };
      }
    );
}
