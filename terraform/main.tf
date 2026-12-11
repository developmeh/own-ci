# One NixOS on-demand instance used as a remote nix builder. `box.sh up`
# creates it and `box.sh down` destroys it, disk included. The key pair,
# security group and budget stay when the box is down; they cost nothing.
#
# The box is not meant to be a server. It powers itself off after
# idle_minutes with no build and no ssh session (idle.sh), and the launch
# template turns that shutdown into a termination. The next `box.sh up`
# makes a new one, which answers ssh in about 80 to 100 seconds.

terraform {
  backend "local" {}
  required_version = ">= 1.8"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile
}

# The NixOS project's own image for var.nixos_release. The same release
# pins the channel the box rebuilds from (configuration.nix.tftpl).
data "aws_ami" "nixos" {
  owners      = ["427812963091"]
  most_recent = true

  filter {
    name   = "name"
    values = ["nixos/${var.nixos_release}-x86_64-linux"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

data "aws_vpc" "default" {
  default = true
}

# One default subnet per zone, so the fleet can look for capacity in all
# of them. Default subnets give an instance a public address at launch.
data "aws_subnets" "builder" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

data "aws_ec2_instance_type" "candidate" {
  for_each      = toset(var.instance_types)
  instance_type = each.value
}

locals {
  # nix sends the box a fixed number of jobs (maxJobs in buildMachines),
  # whatever type the fleet picked, so every candidate must have the same
  # vCPU count. The fleet's precondition holds them to it.
  vcpus = distinct([for t in data.aws_ec2_instance_type.candidate : t.default_vcpus])

  release     = split(".", var.nixos_release)
  idle_script = file("${path.module}/idle.sh")

  rendered = templatefile("${path.module}/configuration.nix.tftpl", {
    channel            = "https://releases.nixos.org/nixos/${local.release[0]}.${local.release[1]}/nixos-${var.nixos_release}"
    state_version      = "${local.release[0]}.${local.release[1]}"
    builder_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
    min_free_bytes     = var.min_free_gb * 1024 * 1024 * 1024
    max_free_bytes     = var.max_free_gb * 1024 * 1024 * 1024
    idle_minutes       = var.idle_minutes
    idle_script        = local.idle_script
  })

  # EC2 refuses user data over 16,384 bytes, and a plan does not ask EC2,
  # so an oversized configuration only fails at apply. The NixOS image
  # undoes gzip before amazon-init reads the file, so send it gzipped.
  user_data = base64gzip(local.rendered)
}

resource "aws_key_pair" "builder" {
  key_name   = "${var.name}"
  public_key = file(pathexpand(var.ssh_public_key_path))
}

resource "aws_security_group" "builder" {
  name        = var.name
  description = "SSH to the remote nix builder from one address"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "SSH from the machine that sends builds"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.ssh_cidr]
  }

  # Builds fetch from cache.nixos.org and arbitrary source URLs.
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = var.name }
}

# Everything about the box except its type and zone, which the fleet
# picks per launch.
resource "aws_launch_template" "builder" {
  name                   = var.name
  image_id               = data.aws_ami.nixos.id
  key_name               = aws_key_pair.builder.key_name
  vpc_security_group_ids = [aws_security_group.builder.id]

  block_device_mappings {
    device_name = data.aws_ami.nixos.root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = var.root_volume_gb
      delete_on_termination = true
    }
  }

  # The whole trick: a shutdown from inside the box terminates it, disk
  # included. The idle auto-down ends the box rather than parking it, so
  # an idle box costs nothing, and a stopped box can never be forgotten.
  # Rehydrating the store from the binary cache is cheaper than keeping
  # an EBS volume around.
  instance_initiated_shutdown_behavior = "terminate"

  # The NixOS image's amazon-init reads user data that is not a script as
  # /etc/nixos/configuration.nix and runs `nixos-rebuild switch` at boot.
  user_data = local.user_data

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = var.name }
  }

  tags = { Name = var.name }

  lifecycle {
    # idle.sh is embedded in a Nix '' string, which reads a dollar-brace
    # as interpolation and two single quotes as its end.
    precondition {
      condition     = !strcontains(local.idle_script, "$${") && !strcontains(local.idle_script, "''")
      error_message = "idle.sh must hold no dollar-brace and no two single quotes in a row: it is embedded in a Nix '' string."
    }
    precondition {
      condition     = length(local.user_data) <= 14336
      error_message = "The user data is ${length(local.user_data)} bytes gzipped and base64'd, over 14336 (EC2's limit is 16384; the rest is margin)."
    }
  }
}

# One on-demand box: the first type in instance_types that has capacity,
# in any zone. On-demand, not spot: spot was reclaimed twice in 38 minutes,
# mid-check, and a half-finished check is worth less than the discount.
# An instant fleet launches once and then only records what it launched;
# destroying it terminates the instance.
resource "aws_ec2_fleet" "builder" {
  count = var.running ? 1 : 0

  type                = "instant"
  terminate_instances = true

  launch_template_config {
    launch_template_specification {
      launch_template_id = aws_launch_template.builder.id
      version            = aws_launch_template.builder.latest_version
    }
    dynamic "override" {
      for_each = setproduct(var.instance_types, data.aws_subnets.builder.ids)
      content {
        instance_type = override.value[0]
        subnet_id     = override.value[1]
        # Lower is tried first: the order of instance_types.
        priority = index(var.instance_types, override.value[0])
      }
    }
  }

  target_capacity_specification {
    default_target_capacity_type = "on-demand"
    total_target_capacity        = 1
  }

  on_demand_options {
    allocation_strategy  = "prioritized"
    single_instance_type = true
    min_target_capacity  = 1
  }

  lifecycle {
    precondition {
      condition     = length(local.vcpus) == 1
      error_message = "Every instance type must have the same vCPU count, because nix sends the box a fixed number of jobs."
    }
    # A fleet error about quota is cryptic; a plan-time refusal names it.
    precondition {
      condition     = alltrue([for v in local.vcpus : v <= var.vcpu_quota])
      error_message = "These instance types have ${join(", ", [for v in local.vcpus : tostring(v)])} vCPUs, above the on-demand vCPU quota of ${var.vcpu_quota} (L-1216C47A). Ask AWS to raise it, then set vcpu_quota."
    }
  }

  tags = { Name = var.name }
}

# Alerts only: a budget stops nothing. Credits are excluded, or spend paid
# from a promotional credit would count as zero and no alert would fire
# until the credit had run out.
resource "aws_budgets_budget" "builder" {
  name         = var.name
  budget_type  = "COST"
  limit_amount = tostring(var.budget_usd)
  limit_unit   = "USD"
  time_unit    = "ANNUALLY"

  cost_types {
    include_credit = false
    include_refund = false
  }

  dynamic "notification" {
    for_each = [50, 80, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }
}
