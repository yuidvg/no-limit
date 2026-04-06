{ config, pkgs, lib, ... }:

{
  imports = [
    ./noli-server.nix
  ];

  # --- System ---
  system.stateVersion = "24.11";
  nixpkgs.hostPlatform = "aarch64-linux";

  # --- Boot (EC2) ---
  boot.loader.grub.device = "nodev";

  # --- Networking ---
  networking.hostName = "noli";
  networking.firewall.allowedTCPPorts = [ 22 80 443 ];

  # --- SSH ---
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  # --- PostgreSQL ---
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
    ensureDatabases = [ "noli" ];
    ensureUsers = [{
      name = "noli";
      ensureDBOwnership = true;
    }];
    authentication = ''
      local noli noli trust
      host  noli noli 127.0.0.1/32 trust
    '';
  };

  # --- Caddy (reverse proxy + auto TLS) ---
  services.caddy = {
    enable = true;
    virtualHosts."noli.plural-reality.com" = {
      extraConfig = ''
        reverse_proxy localhost:8000
      '';
    };
  };

  # --- noli server ---
  services.noli-server = {
    enable = true;
    databaseUrl = "postgresql://noli@localhost:5432/noli";
    dataDir = "/var/lib/noli/data";
    port = 8000;
  };

  # --- Automatic garbage collection ---
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  environment.systemPackages = with pkgs; [
    vim
    htop
    git
  ];
}
