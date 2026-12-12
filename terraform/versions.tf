terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }

  # Partial config: bucket, key and region come from envs/<env>.s3.tfbackend.
  # S3 native locking (use_lockfile) replaces the DynamoDB lock table.
  backend "s3" {}
}
