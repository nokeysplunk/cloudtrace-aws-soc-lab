# CloudTrace - log pipeline
# Builds: log bucket -> CloudTrail trail -> SQS queues -> read-only user for Splunk
# The network, test server, and VPC Flow Logs live in network.tf
# The test data bucket and S3 access logs live in s3-access.tf

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.0"
    }
  }
}

provider "aws" {
  region = "us-east-2"
}

# Looks up your 12-digit account ID so nothing is hard-coded in this file.
data "aws_caller_identity" "current" {}

locals {
  account_id  = data.aws_caller_identity.current.account_id
  bucket_name = "cloudtrace-logs-${local.account_id}"
}

# ---------------------------------------------------------------------------
# 1. The log bucket: encrypted, versioned, private, 30-day cleanup
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "logs" {
  bucket        = local.bucket_name
  force_destroy = true # lets "terraform destroy" empty and remove the bucket
}

resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket                  = aws_s3_bucket.logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "expire-logs-after-30-days"
    status = "Enabled"

    filter {}

    expiration {
      days = 30
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  depends_on = [aws_s3_bucket_versioning.logs]
}

# CloudTrail is only allowed to write here because this policy says so.
data "aws_iam_policy_document" "logs_bucket" {
  statement {
    sid       = "AWSCloudTrailAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.logs.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }

  statement {
    sid       = "AWSCloudTrailWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/AWSLogs/${local.account_id}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }

  # Week 2: lets the VPC Flow Logs service write under the vpcflow/ prefix.
  statement {
    sid       = "AWSLogDeliveryAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.logs.arn]

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid       = "AWSLogDeliveryWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/vpcflow/AWSLogs/${local.account_id}/*"]

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  # Week 2B: lets S3 write access logs for the test bucket under s3access/.
  statement {
    sid       = "S3ServerAccessLogsWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/s3access/*"]

    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.patient_exports.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  bucket = aws_s3_bucket.logs.id
  policy = data.aws_iam_policy_document.logs_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.logs]
}

# ---------------------------------------------------------------------------
# 2. CloudTrail: records every management API call in the account
# ---------------------------------------------------------------------------

resource "aws_cloudtrail" "main" {
  name                          = "cloudtrace-trail"
  s3_bucket_name                = aws_s3_bucket.logs.id
  include_global_service_events = true # captures IAM activity
  is_multi_region_trail         = false
  enable_log_file_validation    = true

  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------
# 3. SQS: tells Splunk when a new CloudTrail file lands in the bucket
# ---------------------------------------------------------------------------

# Messages that fail repeatedly are parked here. The Splunk add-on requires it.
resource "aws_sqs_queue" "cloudtrail_dlq" {
  name                      = "cloudtrace-cloudtrail-dlq"
  message_retention_seconds = 1209600 # 14 days
}

resource "aws_sqs_queue" "cloudtrail" {
  name                       = "cloudtrace-cloudtrail-queue"
  visibility_timeout_seconds = 300

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.cloudtrail_dlq.arn
    maxReceiveCount     = 5
  })
}

# Only this bucket may drop messages on the queue.
data "aws_iam_policy_document" "cloudtrail_queue" {
  statement {
    sid       = "AllowLogBucketToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.cloudtrail.arn]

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

resource "aws_sqs_queue_policy" "cloudtrail" {
  queue_url = aws_sqs_queue.cloudtrail.id
  policy    = data.aws_iam_policy_document.cloudtrail_queue.json
}

resource "aws_s3_bucket_notification" "logs" {
  bucket = aws_s3_bucket.logs.id

  queue {
    id            = "cloudtrail-to-sqs"
    queue_arn     = aws_sqs_queue.cloudtrail.arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "AWSLogs/"
  }

  # Week 2: flow log files go to their own queue (defined in network.tf).
  queue {
    id            = "vpcflow-to-sqs"
    queue_arn     = aws_sqs_queue.vpcflow.arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "vpcflow/"
  }

  # Week 2B: S3 access log files go to a third queue (defined in s3-access.tf).
  queue {
    id            = "s3access-to-sqs"
    queue_arn     = aws_sqs_queue.s3access.arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "s3access/"
  }

  depends_on = [
    aws_sqs_queue_policy.cloudtrail,
    aws_sqs_queue_policy.vpcflow,
    aws_sqs_queue_policy.s3access,
  ]
}

# ---------------------------------------------------------------------------
# 4. Read-only user for Splunk: can read the queue and the bucket, nothing else
# ---------------------------------------------------------------------------

resource "aws_iam_user" "splunk" {
  name = "splunk-reader"
}

data "aws_iam_policy_document" "splunk" {
  statement {
    sid = "ReadTheQueues"
    actions = [
      "sqs:GetQueueUrl",
      "sqs:GetQueueAttributes",
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:SendMessage",
    ]
    resources = [
      aws_sqs_queue.cloudtrail.arn,
      aws_sqs_queue.cloudtrail_dlq.arn,
      aws_sqs_queue.vpcflow.arn,
      aws_sqs_queue.vpcflow_dlq.arn,
      aws_sqs_queue.s3access.arn,
      aws_sqs_queue.s3access_dlq.arn,
    ]
  }

  statement {
    sid       = "ListQueuesForTheAddOnMenu"
    actions   = ["sqs:ListQueues"]
    resources = ["*"]
  }

  statement {
    sid = "ReadTheLogFiles"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion", # needed because the bucket has versioning on
    ]
    resources = ["${aws_s3_bucket.logs.arn}/*"]
  }

  statement {
    sid = "SeeTheLogBucket"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
    ]
    resources = [aws_s3_bucket.logs.arn]
  }
}

resource "aws_iam_user_policy" "splunk" {
  name   = "splunk-read-cloudtrace-logs"
  user   = aws_iam_user.splunk.name
  policy = data.aws_iam_policy_document.splunk.json
}

# ---------------------------------------------------------------------------
# Outputs: values you will need in section D
# ---------------------------------------------------------------------------

output "log_bucket_name" {
  value = aws_s3_bucket.logs.id
}

output "cloudtrail_queue_url" {
  value = aws_sqs_queue.cloudtrail.url
}

output "splunk_user_name" {
  value = aws_iam_user.splunk.name
}
