# CloudTrace - Week 2, section B
# Builds: a test data bucket with fake files, S3 access logging, a third queue
# for Splunk, and an email alert topic for Week 4

# Your email for alerts. The value lives in terraform.tfvars, which is not
# committed to GitHub.
variable "alert_email" {
  type        = string
  description = "Email address that receives CloudTrace alerts"
}

# ---------------------------------------------------------------------------
# 1. The test data bucket: private, encrypted, holding fake patient exports.
#    This is the bucket you will misconfigure on purpose in Week 3.
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "patient_exports" {
  bucket        = "cloudtrace-patient-exports-${local.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "patient_exports" {
  bucket                  = aws_s3_bucket.patient_exports.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "patient_exports" {
  bucket = aws_s3_bucket.patient_exports.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Three small fake files. Every value is invented for this lab.
locals {
  fake_exports = {
    "exports/patients-2026-10.csv" = "FAKE DATA FOR A SECURITY LAB\npatient_id,visit_date,clinic\nP-0001,2026-10-03,North\nP-0002,2026-10-09,East\n"
    "exports/patients-2026-11.csv" = "FAKE DATA FOR A SECURITY LAB\npatient_id,visit_date,clinic\nP-0003,2026-11-12,North\nP-0004,2026-11-20,West\n"
    "exports/billing-2026-11.csv"  = "FAKE DATA FOR A SECURITY LAB\ninvoice_id,patient_id,amount_usd\nINV-1001,P-0003,120\nINV-1002,P-0004,85\n"
  }
}

resource "aws_s3_object" "fake_exports" {
  for_each = local.fake_exports

  bucket       = aws_s3_bucket.patient_exports.id
  key          = each.key
  content      = each.value
  content_type = "text/csv"
}

# ---------------------------------------------------------------------------
# 2. Access logging: every request to the test bucket is recorded in the
#    log bucket under s3access/
# ---------------------------------------------------------------------------

resource "aws_s3_bucket_logging" "patient_exports" {
  bucket        = aws_s3_bucket.patient_exports.id
  target_bucket = aws_s3_bucket.logs.id
  target_prefix = "s3access/"

  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------
# 3. A third queue, so Splunk hears about new access log files
# ---------------------------------------------------------------------------

resource "aws_sqs_queue" "s3access_dlq" {
  name                      = "cloudtrace-s3access-dlq"
  message_retention_seconds = 1209600 # 14 days
}

resource "aws_sqs_queue" "s3access" {
  name                       = "cloudtrace-s3access-queue"
  visibility_timeout_seconds = 300

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.s3access_dlq.arn
    maxReceiveCount     = 5
  })
}

data "aws_iam_policy_document" "s3access_queue" {
  statement {
    sid       = "AllowLogBucketToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.s3access.arn]

    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.logs.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "s3access" {
  queue_url = aws_sqs_queue.s3access.id
  policy    = data.aws_iam_policy_document.s3access_queue.json
}

# ---------------------------------------------------------------------------
# 4. Email alert topic, ready for the Week 4 automated response
# ---------------------------------------------------------------------------

resource "aws_sns_topic" "alerts" {
  name = "cloudtrace-alerts"
}

resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "patient_exports_bucket" {
  value = aws_s3_bucket.patient_exports.id
}

output "s3access_queue_url" {
  value = aws_sqs_queue.s3access.url
}
