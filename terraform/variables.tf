variable "name" {
  description = "Name and tag for everything this creates."
  type        = string
  default     = "nix-buildbox"
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "aws_profile" {
  description = "A profile for an IAM user limited to this job. Never a root login."
  type        = string
  default     = "nix-buildbox"
}

variable "budget_email" {
  description = "Where the budget's 50, 80 and 100% alerts go. Set it in terraform.tfvars, which is gitignored."
  type        = string
}

variable "budget_usd" {
  description = "The yearly budget the alerts measure against."
  type        = number
  default     = 500
}

variable "ssh_cidr" {
  description = "The one address allowed to SSH in, as a /32. box.sh passes this machine's current public address on every apply."
  type        = string

  validation {
    condition     = can(cidrhost(var.ssh_cidr, 0)) && var.ssh_cidr != "0.0.0.0/0"
    error_message = "ssh_cidr must be a CIDR block, and not 0.0.0.0/0."
  }
}

variable "running" {
  description = "true creates the builder, false destroys it and its disk."
  type        = bool
  default     = true
}

# A NixOS release as its AMI names it. It sets both the image and the
# channel the box rebuilds from. Look one up with:
#   aws ec2 describe-images --owners 427812963091 --filters 'Name=name,Values=nixos/26.05*x86_64-linux' --query 'Images[].Name'
variable "nixos_release" {
  type = string
}

# Tried in this order, each in every zone. All must have the same vCPU
# count. Size by memory, not cores: a full check of the project this came
# from peaked at 28.5 GiB with 14 jobs and took no less time than with 4.
variable "instance_types" {
  type    = list(string)
  default = ["r7a.2xlarge", "r6i.2xlarge"]

  validation {
    condition     = length(var.instance_types) > 0
    error_message = "instance_types needs at least one type."
  }
}

# New accounts often start with an on-demand vCPU quota of 8. Set this to
# yours, so a bigger type fails at plan time with the quota named.
variable "vcpu_quota" {
  type    = number
  default = 8
}

variable "root_volume_gb" {
  type    = number
  default = 232
}

# nix collects garbage during a build once free space falls under
# min_free, and stops when it reaches max_free.
variable "min_free_gb" {
  type    = number
  default = 30
}

variable "max_free_gb" {
  type    = number
  default = 60
}

variable "idle_minutes" {
  description = "Minutes with no build and no SSH session before the box terminates itself."
  type        = number
  default     = 30

  validation {
    condition     = var.idle_minutes >= 5
    error_message = "idle_minutes under 5 would end a box between the steps of one check."
  }
}

variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/buildbox_ed25519.pub"
}
