{
  description = "noli pendant firmware (XIAO nRF54LM20A Sense, nRF Connect SDK)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    # Zephyr SDK (GNU toolchain) packaged for Nix. NCS v3.4.2 pins Zephyr SDK 1.0.1,
    # which is zephyr-nix's `sdks."1_0"`.
    zephyr-nix.url = "github:nix-community/zephyr-nix";
    zephyr-nix.inputs.nixpkgs.follows = "nixpkgs";

    # Rust toolchain pinned by pendant/rust-toolchain.toml.
    rust-overlay.url = "github:oxalica/rust-overlay";
    rust-overlay.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, zephyr-nix, rust-overlay }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];
      forEachSystem = f: nixpkgs.lib.genAttrs systems (system: f system);
    in
    {
      devShells = forEachSystem (system:
        let
          pkgs = import nixpkgs { inherit system; overlays = [ rust-overlay.overlays.default ]; };
          rust = pkgs.rust-bin.fromRustupToolchainFile ./pendant/rust-toolchain.toml;
          zephyr = zephyr-nix.lib.mkZephyr { inherit pkgs; };

          # Only the Cortex-M33 toolchain. Add "riscv64-zephyr-elf" when the
          # FLPR coprocessor is used.
          sdk = zephyr.sdks."1_0".sdk.override { targets = [ "arm-zephyr-eabi" ]; };

          python = pkgs.python312;

          # Idempotent: west workspace + Python deps. Safe to re-run.
          fw-setup = pkgs.writeShellApplication {
            name = "fw-setup";
            runtimeInputs = [ python pkgs.uv pkgs.git ];
            text = ''
              cd "$FW_ROOT"
              [ -d .venv ] || uv venv --python ${python}/bin/python .venv
              # shellcheck disable=SC1091
              source .venv/bin/activate
              uv pip install --quiet "west==1.4.0"
              [ -d .west ] || west init -l app
              west update --narrow --fetch-opt=--depth=1
              uv pip install --quiet \
                -r zephyr/scripts/requirements-base.txt \
                -r nrf/scripts/requirements-build.txt
              west zephyr-export >/dev/null
              echo "fw-setup: workspace ready at $FW_ROOT"
            '';
          };
        in
        {
          default = pkgs.mkShell {
            packages = [
              sdk
              python
              pkgs.uv
              pkgs.git
              pkgs.cmake
              pkgs.ninja
              pkgs.dtc
              pkgs.gperf
              pkgs.ccache
              pkgs.openocd   # flashes through the on-board SAMD11 CMSIS-DAP
              fw-setup

              # Rust firmware (pendant/)
              rust
              pkgs.probe-rs-tools   # flash + defmt log over the same CMSIS-DAP
              pkgs.flip-link
            ];

            ZEPHYR_TOOLCHAIN_VARIANT = "zephyr";
            ZEPHYR_SDK_INSTALL_DIR = "${sdk}";

            shellHook = ''
              export FW_ROOT="$(git rev-parse --show-toplevel)/firmware"
              if [ -f "$FW_ROOT/.venv/bin/activate" ]; then
                source "$FW_ROOT/.venv/bin/activate"
              else
                echo "firmware: run 'fw-setup' once to fetch NCS and Python deps"
              fi
            '';
          };
        });
    };
}
