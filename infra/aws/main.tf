terraform {
  required_version = ">= 1.10"
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 6.0" }
    archive = { source = "hashicorp/archive", version = "~> 2.7" }
  }
  # Bucket/key/region are passed with -backend-config (see backend.hcl / workflow).
  backend "s3" {
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = { project = "studynotes", course = "cse415", managed_by = "terraform" } }
}

data "aws_caller_identity" "current" {}

locals {
  name = "studynotes"
}

# ---------------- Object storage (private) ----------------
resource "aws_s3_bucket" "notes" {
  bucket        = "${local.name}-notes-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "notes" {
  bucket                  = aws_s3_bucket.notes.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "notes" {
  bucket = aws_s3_bucket.notes.id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "notes" {
  bucket = aws_s3_bucket.notes.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

# Browser uploads/downloads go directly to S3 with presigned URLs.
resource "aws_s3_bucket_cors_configuration" "notes" {
  bucket = aws_s3_bucket.notes.id
  cors_rule {
    allowed_methods = ["PUT", "GET"]
    allowed_origins = var.allowed_origins
    allowed_headers = ["content-type"]
    max_age_seconds = 3600
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "notes" {
  bucket = aws_s3_bucket.notes.id
  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload { days_after_initiation = 1 }
  }
}

# ---------------- Database ----------------
resource "aws_dynamodb_table" "notes" {
  name         = "${local.name}-notes"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "ownerId"
  range_key    = "noteId"

  attribute {
    name = "ownerId"
    type = "S"
  }
  attribute {
    name = "noteId"
    type = "S"
  }
}

# ---------------- Event-driven Lambda (S3 ObjectCreated) ----------------
data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/../../lambda/index.mjs"
  output_path = "${path.module}/.build/lambda.zip"
}

resource "aws_iam_role" "lambda" {
  name = "${local.name}-on-upload"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_logs" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "lambda_ddb" {
  name = "update-notes"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = ["dynamodb:UpdateItem"], Resource = aws_dynamodb_table.notes.arn }]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.name}-on-upload"
  retention_in_days = 7
}

resource "aws_lambda_function" "on_upload" {
  function_name    = "${local.name}-on-upload"
  role             = aws_iam_role.lambda.arn
  runtime          = "nodejs22.x"
  handler          = "index.handler"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  timeout          = 10
  memory_size      = 128
  environment { variables = { TABLE_NAME = aws_dynamodb_table.notes.name } }
  depends_on = [aws_cloudwatch_log_group.lambda]
}

resource "aws_lambda_permission" "s3" {
  statement_id   = "AllowS3Invoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.on_upload.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.notes.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "notes" {
  bucket = aws_s3_bucket.notes.id
  lambda_function {
    lambda_function_arn = aws_lambda_function.on_upload.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = "uploads/"
  }
  depends_on = [aws_lambda_permission.s3]
}

# ---------------- Least-privilege identity used by the Azure API ----------------
# The access key is stored in Azure Key Vault by the azure stack; it never appears in code or app settings.
resource "aws_iam_user" "azure_api" {
  name = "${local.name}-azure-api"
}

resource "aws_iam_user_policy" "azure_api" {
  name = "notes-api"
  user = aws_iam_user.azure_api.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["dynamodb:Query", "dynamodb:PutItem", "dynamodb:GetItem"], Resource = aws_dynamodb_table.notes.arn },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject"], Resource = "${aws_s3_bucket.notes.arn}/uploads/*" },
    ]
  })
}

resource "aws_iam_access_key" "azure_api" {
  user = aws_iam_user.azure_api.name
}
