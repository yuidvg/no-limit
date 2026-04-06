{ config, pkgs, lib, ... }:

let
  cfg = config.services.noli-server;

  python = pkgs.python312;

  pythonEnv = python.withPackages (ps: with ps; [
    fastapi
    uvicorn
    asyncpg
    pydantic-settings
    httpx
  ]);

  # Deepgram SDK installed via pip in the service's venv
  # because it's not in nixpkgs
  serverDir = "/var/lib/noli/server";
in
{
  options.services.noli-server = {
    enable = lib.mkEnableOption "noli transcription server";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8000;
      description = "Port to listen on";
    };

    databaseUrl = lib.mkOption {
      type = lib.types.str;
      default = "postgresql://noli@localhost:5432/noli";
      description = "PostgreSQL connection string";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/noli/data";
      description = "Directory for audio file storage";
    };

    deepgramApiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to file containing Deepgram API key";
    };
  };

  config = lib.mkIf cfg.enable {
    # Sync server source code
    systemd.tmpfiles.rules = [
      "d ${serverDir} 0755 noli noli -"
      "d ${cfg.dataDir} 0755 noli noli -"
    ];

    users.users.noli = {
      isSystemUser = true;
      group = "noli";
      home = serverDir;
    };
    users.groups.noli = {};

    systemd.services.noli-server = {
      description = "noli transcription server";
      after = [ "network.target" "postgresql.service" ];
      wants = [ "postgresql.service" ];
      wantedBy = [ "multi-user.target" ];

      environment = {
        DATABASE_URL = cfg.databaseUrl;
        DATA_DIR = cfg.dataDir;
        PYTHONPATH = serverDir;
      };

      serviceConfig = {
        Type = "simple";
        User = "noli";
        Group = "noli";
        WorkingDirectory = serverDir;
        ExecStartPre = pkgs.writeShellScript "noli-setup" ''
          # Install deepgram-sdk in venv (not in nixpkgs)
          if [ ! -d ${serverDir}/.venv ]; then
            ${python}/bin/python -m venv ${serverDir}/.venv
          fi
          ${serverDir}/.venv/bin/pip install --quiet \
            "deepgram-sdk>=4.8.0,<5.0.0" \
            "fastapi>=0.115.0" \
            "uvicorn[standard]>=0.30.0" \
            "asyncpg>=0.29.0" \
            "pydantic-settings>=2.0.0"
        '';
        ExecStart = ''
          ${serverDir}/.venv/bin/uvicorn app.main:app \
            --host 0.0.0.0 \
            --port ${toString cfg.port}
        '';
        Restart = "always";
        RestartSec = 5;

        # Load DEEPGRAM_API_KEY from file if provided
        EnvironmentFile = lib.mkIf (cfg.deepgramApiKeyFile != null)
          cfg.deepgramApiKeyFile;

        # Hardening
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.dataDir serverDir ];
        PrivateTmp = true;
      };
    };
  };
}
