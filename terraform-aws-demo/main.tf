###############################################################################
# Demo: Terraform provisioning "AWS" resources into floci (the AWS emulator).
# floci is a drop-in LocalStack replacement listening on :4566.
#
#   run:    terraform init && terraform apply
#   verify: aws --endpoint-url http://floci.homelab.local s3 ls
#           aws --endpoint-url http://floci.homelab.local dynamodb list-tables
#
# Credentials can be any non-empty values with floci (no real AWS account).
###############################################################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"

  access_key = "test" # any non-empty value works against floci
  secret_key = "test"

  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true

  endpoints {
    s3       = "http://floci.homelab.local"
    dynamodb = "http://floci.homelab.local"
  }
}

resource "aws_s3_bucket" "demo" {
  bucket = "homelab-demo-bucket"
}

resource "aws_dynamodb_table" "demo" {
  name         = "homelab-demo-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }
}

output "s3_bucket" {
  value = aws_s3_bucket.demo.id
}

output "dynamodb_table" {
  value = aws_dynamodb_table.demo.name
}
