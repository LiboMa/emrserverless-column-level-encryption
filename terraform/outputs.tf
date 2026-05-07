output "region"              { value = var.region }
output "profile"             { value = var.profile }
output "data_bucket"         { value = aws_s3_bucket.data.bucket }
output "logs_bucket"         { value = aws_s3_bucket.logs.bucket }
output "kms_key_arn"         { value = aws_kms_key.data.arn }
output "kms_alias"           { value = aws_kms_alias.data.name }
output "emr_application_id"  { value = aws_emrserverless_application.this.id }
output "job_execution_role"  { value = aws_iam_role.job_execution.arn }

output "example_submit_command" {
  value = <<-EOT
    ./scripts/submit_job.sh
  EOT
}
