output "region" {
  value = var.region
}

output "bucket_name" {
  value = aws_s3_bucket.notes.bucket
}

output "table_name" {
  value = aws_dynamodb_table.notes.name
}

output "lambda_name" {
  value = aws_lambda_function.on_upload.function_name
}

# Consumed by the azure stack through terraform_remote_state and written to Key Vault.
output "azure_api_access_key_id" {
  value     = aws_iam_access_key.azure_api.id
  sensitive = true
}

output "azure_api_secret_access_key" {
  value     = aws_iam_access_key.azure_api.secret
  sensitive = true
}
