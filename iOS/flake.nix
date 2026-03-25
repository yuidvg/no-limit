{
  description = "Project-local development environment for the no-limit iOS app";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    devshell.url = "github:numtide/devshell";
    devshell.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, devshell, ... }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];

      forEachSystem = f: nixpkgs.lib.genAttrs systems (system: f system);

      pkgsFor = system:
        import nixpkgs {
          inherit system;
          overlays = [ devshell.overlays.default ];
        };

      toolsFor = system:
        let
          pkgs = pkgsFor system;
          projectRootPrelude = ''
            project_root="$PWD"
            if [ -f "''${project_root}/.swiftlint.yml" ]; then
              :
            elif [ -f "''${project_root}/iOS/.swiftlint.yml" ]; then
              project_root="''${project_root}/iOS"
            else
              git_root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
              if [ -n "''${git_root}" ] && [ -f "''${git_root}/iOS/.swiftlint.yml" ]; then
                project_root="''${git_root}/iOS"
              elif [ -n "''${git_root}" ] && [ -f "''${git_root}/.swiftlint.yml" ]; then
                project_root="''${git_root}"
              else
                echo "error: unable to locate the no-limit iOS project root." >&2
                exit 1
              fi
            fi
            cd "''${project_root}"
          '';

          mkTool = {
            name,
            runtimeInputs ? [ ],
            file ? null,
            text ? null,
          }:
            pkgs.writeShellApplication {
              inherit name runtimeInputs;
              text = if file != null then builtins.readFile file else text;
            };

          inProject = command: ''
            set -euo pipefail
            ${projectRootPrelude}
            exec ${command}
          '';
        in
        rec {
          lint = mkTool {
            name = "lint";
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs.swiftlint
            ];
            file = ./scripts/lint;
          };

          lintAll = mkTool {
            name = "lint-all";
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs.swiftlint
            ];
            text = inProject "swiftlint lint --strict --config .swiftlint.yml";
          };

          lintRefreshBaseline = mkTool {
            name = "lint-refresh-baseline";
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs.swiftlint
            ];
            text = inProject "swiftlint lint --strict --config .swiftlint.yml --write-baseline .swiftlint-baseline.json";
          };

          formatCheck = mkTool {
            name = "format-check";
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs."swift-format"
            ];
            text = inProject "swift-format lint --recursive --strict no-limit NoLimitTests";
          };

          format = mkTool {
            name = "format";
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs."swift-format"
            ];
            text = inProject "swift-format format --in-place --recursive no-limit NoLimitTests";
          };

          xbuild = mkTool {
            name = "xbuild";
            runtimeInputs = [ pkgs.xcbeautify ];
            file = ./scripts/xbuild;
          };

          default = lint;
        };

      mkApp = program: {
        type = "app";
        inherit program;
      };
    in
    {
      packages = forEachSystem toolsFor;

      apps = forEachSystem (system:
        let
          tools = self.packages.${system};
        in
        {
          default = mkApp "${tools.lint}/bin/lint";
          lint = mkApp "${tools.lint}/bin/lint";
          lintAll = mkApp "${tools.lintAll}/bin/lint-all";
          lintRefreshBaseline = mkApp "${tools.lintRefreshBaseline}/bin/lint-refresh-baseline";
          formatCheck = mkApp "${tools.formatCheck}/bin/format-check";
          format = mkApp "${tools.format}/bin/format";
          xbuild = mkApp "${tools.xbuild}/bin/xbuild";
        });

      devShells = forEachSystem (system:
        let
          pkgs = pkgsFor system;
          tools = self.packages.${system};
        in
        {
          default = pkgs.devshell.mkShell {
            name = "no-limit";

            motd = ''
              no-limit devshell
              Xcode itself stays on the host; this flake pins iOS-local CLI tooling.
            '';

            packages = [
              pkgs.swiftlint
              pkgs."swift-format"
              pkgs.xcbeautify
              tools.lint
              tools.lintAll
              tools.lintRefreshBaseline
              tools.formatCheck
              tools.format
              tools.xbuild
            ];
          };
        });
    };
}
