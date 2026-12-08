resource "aws_s3_bucket" "mtnt_lb_access_bucket" {
  bucket = "s3-${var.env_tag}-lb-access-logs-bucket"
  acl    = "private"
  tags = {
    Used_By        = "Infra_Team"
    Owned_By = "Infra_Team"
  }
}


resource "aws_s3_bucket_server_side_encryption_configuration" "mtnt_lb_access_bucket" {
  bucket = aws_s3_bucket.mtnt_lb_access_bucket.bucket

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "mtnt_lb_access_bucket" {
  bucket = aws_s3_bucket.mtnt_lb_access_bucket.id

  block_public_acls   = true
  block_public_policy = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "mtnt1_lb_s3_policy" {
  bucket = aws_s3_bucket.mtnt_lb_access_bucket.id
  policy = <<EOF
  {
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": {
                "AWS": "arn:aws:iam::718504428378:root"
            },
            "Action": "s3:PutObject",
            "Resource": "arn:aws:s3:::s3-${var.env_tag}-lb-access-logs-bucket/*"
        },
        {
            "Effect": "Allow",
            "Principal": {
                "Service": "delivery.logs.amazonaws.com"
            },
            "Action": "s3:PutObject",
            "Resource": "arn:aws:s3:::s3-${var.env_tag}-lb-access-logs-bucket/*",
            "Condition": {
                "StringEquals": {
                    "s3:x-amz-acl": "bucket-owner-full-control"
                }
            }
        },
        {
            "Effect": "Allow",
            "Principal": {
                "Service": "delivery.logs.amazonaws.com"
            },
            "Action": "s3:GetBucketAcl",
            "Resource": "arn:aws:s3:::s3-${var.env_tag}-lb-access-logs-bucket"
        }
    ]
}
EOF
}