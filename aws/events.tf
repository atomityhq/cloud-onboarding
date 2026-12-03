variable "aws_events_webhook_url" {
  type        = string
  default     = ""
  description = "Atomity AWS webhook endpoint. Leave empty to disable SNS delivery."

  validation {
    condition = var.aws_events_webhook_url == "" || can(regex(
      "^https://[A-Za-z0-9.-]+(:[0-9]+)?/api/v1/webhooks/aws/[0-9a-fA-F-]{36}$",
      var.aws_events_webhook_url,
    ))
    error_message = "Use the HTTPS AWS event endpoint returned by Atomity registration."
  }
}

locals {
  aws_events_enabled = var.aws_events_webhook_url != ""
  aws_export_root    = join("/", compact([trim(var.s3_prefix, "/"), var.export_name]))
}

resource "aws_sns_topic" "billing_events" {
  count             = local.aws_events_enabled ? 1 : 0
  name              = "${replace(var.s3_bucket, ".", "_")}-billing-events"
  signature_version = 2
  kms_master_key_id = aws_kms_key.billing_events[0].arn
}

resource "aws_kms_key" "billing_events" {
  count               = local.aws_events_enabled ? 1 : 0
  description         = "Encrypts Atomity billing notifications and their dead-letter queue"
  enable_key_rotation = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableAccountKeyAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # S3 publishes to the topic. SNS writes failed deliveries to the queue.
        Sid       = "AllowBillingNotificationServices"
        Effect    = "Allow"
        Principal = { Service = ["s3.amazonaws.com", "sns.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
      },
    ]
  })
}

resource "aws_sns_topic_policy" "billing_events" {
  count = local.aws_events_enabled ? 1 : 0
  arn   = aws_sns_topic.billing_events[0].arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "sns:*"
        Resource  = aws_sns_topic.billing_events[0].arn
      },
      {
        Effect    = "Allow"
        Principal = { Service = "s3.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.billing_events[0].arn
        Condition = {
          ArnEquals    = { "aws:SourceArn" = aws_s3_bucket.exports.arn }
          StringEquals = { "aws:SourceAccount" = local.account_id }
        }
      },
    ]
  })
}

resource "aws_sqs_queue" "billing_events_dlq" {
  count                     = local.aws_events_enabled ? 1 : 0
  name_prefix               = "atomity-billing-events-"
  message_retention_seconds = 1209600
  kms_master_key_id         = aws_kms_key.billing_events[0].arn
}

resource "aws_sqs_queue_policy" "billing_events_dlq" {
  count     = local.aws_events_enabled ? 1 : 0
  queue_url = aws_sqs_queue.billing_events_dlq[0].url

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "sns.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.billing_events_dlq[0].arn
      Condition = {
        ArnEquals = { "aws:SourceArn" = aws_sns_topic.billing_events[0].arn }
      }
    }]
  })
}

resource "aws_sns_topic_subscription" "atomity" {
  count                  = local.aws_events_enabled ? 1 : 0
  topic_arn              = aws_sns_topic.billing_events[0].arn
  protocol               = "https"
  endpoint               = var.aws_events_webhook_url
  endpoint_auto_confirms = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.billing_events_dlq[0].arn
  })

  depends_on = [aws_sns_topic_policy.billing_events, aws_sqs_queue_policy.billing_events_dlq]
}

resource "aws_s3_bucket_notification" "billing_events" {
  count  = local.aws_events_enabled ? 1 : 0
  bucket = aws_s3_bucket.exports.id

  topic {
    topic_arn     = aws_sns_topic.billing_events[0].arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "${local.aws_export_root}/metadata/"
    filter_suffix = "-Manifest.json"
  }
  dynamic "topic" {
    for_each = var.aws_manual_upload_prefix == "" ? [] : [var.aws_manual_upload_prefix]

    content {
      topic_arn     = aws_sns_topic.billing_events[0].arn
      events        = ["s3:ObjectCreated:*"]
      filter_prefix = topic.value
      filter_suffix = ".parquet"
    }
  }

  depends_on = [aws_sns_topic_subscription.atomity]
}

output "aws_events_topic_arn" {
  value = one(aws_sns_topic.billing_events[*].arn)
}

output "aws_events_dead_letter_queue_url" {
  value = one(aws_sqs_queue.billing_events_dlq[*].url)
}

variable "aws_manual_upload_prefix" {
  type        = string
  default     = ""
  description = "Manual upload prefix returned by the Atomity AWS binding."

  validation {
    condition = var.aws_manual_upload_prefix == "" || can(regex(
      "^atomity-manual/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/$",
      var.aws_manual_upload_prefix,
    ))
    error_message = "Use the manual_upload_prefix returned by the AWS event binding."
  }
}