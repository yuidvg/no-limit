terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 4.0"
    }
    sops = {
      source  = "carlpett/sops"
      version = "~> 1.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-1"
}

provider "cloudflare" {
  api_token = data.sops_file.secrets.data["cloudflare_api_token"]
}

provider "sops" {}

data "sops_file" "secrets" {
  source_file = "${path.module}/../secrets/secrets.yaml"
}

# --- NixOS AMI (ARM64) ---

data "aws_ami" "nixos" {
  most_recent = true
  owners      = ["427812963091"] # NixOS community AMIs

  filter {
    name   = "name"
    values = ["nixos/24.11*"]
  }
  filter {
    name   = "architecture"
    values = ["arm64"]
  }
}

# --- SSH Key ---

resource "aws_key_pair" "deploy" {
  key_name   = "noli-deploy"
  public_key = var.ssh_public_key
}

# --- Security Group ---

resource "aws_security_group" "noli" {
  name        = "noli-server"
  description = "noli server: SSH + HTTP + HTTPS"

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# --- EC2 Instance (Graviton ARM) ---

resource "aws_instance" "noli" {
  ami                    = data.aws_ami.nixos.id
  instance_type          = "t4g.small"
  key_name               = aws_key_pair.deploy.key_name
  vpc_security_group_ids = [aws_security_group.noli.id]

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  tags = {
    Name = "noli-server"
  }
}

# --- Elastic IP ---

resource "aws_eip" "noli" {
  instance = aws_instance.noli.id
  domain   = "vpc"
}

# --- Cloudflare DNS ---

data "cloudflare_zone" "plural_reality" {
  name = "plural-reality.com"
}

resource "cloudflare_record" "noli" {
  zone_id = data.cloudflare_zone.plural_reality.id
  name    = "noli"
  content = aws_eip.noli.public_ip
  type    = "A"
  proxied = true
}
