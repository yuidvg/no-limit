# noli deploy

## Architecture

```
Cloudflare (DNS + TLS proxy)
  → EC2 t4g.small (NixOS, ARM64, ap-northeast-1)
    → Caddy (reverse proxy)
      → uvicorn (FastAPI, port 8000)
      → PostgreSQL 16 (local)
      → /var/lib/noli/data (audio storage)
```

## Prerequisites

- AWS credentials (`terraform-deploy` IAM user)
- age key at `secrets/age-key.txt` (never committed)
- Nix with flakes

## First-time setup

```bash
# 1. Terraform: provision EC2 + DNS
cd deploy/terraform
nix shell nixpkgs#opentofu -c tofu init
nix shell nixpkgs#opentofu -c tofu apply \
  -var "ssh_public_key=$(cat ~/.ssh/id_ed25519.pub)"

# 2. Copy server code to instance
rsync -avz --exclude .venv --exclude __pycache__ \
  ../../server/ root@noli.plural-reality.com:/var/lib/noli/server/

# 3. Create env file with decrypted secret
cd ../secrets
SOPS_AGE_KEY_FILE=./age-key.txt \
  nix shell nixpkgs#sops -c sops --decrypt --extract '["deepgram_api_key"]' secrets.yaml \
  | xargs -I{} echo "DEEPGRAM_API_KEY={}" \
  | ssh root@noli.plural-reality.com 'cat > /run/secrets/noli-env'

# 4. Deploy NixOS configuration
cd ..
nix shell nixpkgs#colmena -c colmena apply
```

## Updating server code

```bash
rsync -avz --exclude .venv --exclude __pycache__ \
  ../server/ root@noli.plural-reality.com:/var/lib/noli/server/
ssh root@noli.plural-reality.com systemctl restart noli-server
```

## Secrets management

- `secrets/age-key.txt` — age private key (gitignored, never committed)
- `secrets/secrets.yaml` — SOPS-encrypted secrets (committed)
- `secrets/.sops.yaml` — SOPS config with age public key

### Adding a team member

1. They generate their own age key: `age-keygen -o their-key.txt`
2. Add their public key to `.sops.yaml`
3. Re-encrypt: `sops updatekeys secrets.yaml`
4. They decrypt with their key: `SOPS_AGE_KEY_FILE=their-key.txt sops -d secrets.yaml`

### GitHub Actions

1. Add age private key to GitHub Secrets as `SOPS_AGE_KEY`
2. In workflow: `echo "$SOPS_AGE_KEY" > /tmp/age-key.txt && export SOPS_AGE_KEY_FILE=/tmp/age-key.txt`
