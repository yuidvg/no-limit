{
  meta = {
    nixpkgs = import <nixpkgs> {
      system = "aarch64-linux";
    };
  };

  noli = { name, nodes, pkgs, ... }: {
    imports = [ ./nixos/configuration.nix ];

    deployment = {
      targetHost = "noli.plural-reality.com";
      targetUser = "root";
      tags = [ "server" ];
    };

    # SOPS-decrypted secret for Deepgram API key
    services.noli-server.deepgramApiKeyFile = "/run/secrets/noli-env";
  };
}
