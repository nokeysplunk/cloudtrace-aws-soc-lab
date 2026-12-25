# CloudTrace - Week 2, section A
# Builds: a small network, one test server, VPC Flow Logs, and a queue for Splunk

# Looks up your current public IP so SSH is allowed from you and nobody else.
data "http" "my_ip" {
  url = "https://checkip.amazonaws.com"
}

locals {
  my_ip_cidr = "${chomp(data.http.my_ip.response_body)}/32"
}

# ---------------------------------------------------------------------------
# 1. The network: one VPC, one public subnet, a route to the internet
# ---------------------------------------------------------------------------

resource "aws_vpc" "lab" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "cloudtrace-vpc"
  }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.20.1.0/24"
  map_public_ip_on_launch = true

  tags = {
    Name = "cloudtrace-public-subnet"
  }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id

  tags = {
    Name = "cloudtrace-igw"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }

  tags = {
    Name = "cloudtrace-public-routes"
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# ---------------------------------------------------------------------------
# 2. The firewall: SSH from your IP only. Everything else inbound is rejected,
#    and those rejects are what you will see in the flow logs.
# ---------------------------------------------------------------------------

resource "aws_security_group" "test_server" {
  name        = "cloudtrace-test-server"
  description = "SSH from my IP only"
  vpc_id      = aws_vpc.lab.id

  ingress {
    description = "SSH from my IP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.my_ip_cidr]
  }

  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "cloudtrace-test-server"
  }
}

# ---------------------------------------------------------------------------
# 3. The test server: one small instance that acts as the target
# ---------------------------------------------------------------------------

# Finds the newest Amazon Linux 2023 image so no image ID is hard-coded.
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "test_server" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.test_server.id]

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name = "cloudtrace-test-server"
  }

  lifecycle {
    ignore_changes = [ami] # a newer image release should not rebuild the server
  }
}

# ---------------------------------------------------------------------------
# 4. VPC Flow Logs: a record of every accepted and rejected connection,
#    written to the log bucket under vpcflow/
# ---------------------------------------------------------------------------

resource "aws_flow_log" "lab" {
  vpc_id                   = aws_vpc.lab.id
  traffic_type             = "ALL"
  log_destination_type     = "s3"
  log_destination          = "${aws_s3_bucket.logs.arn}/vpcflow/"
  max_aggregation_interval = 60

  tags = {
    Name = "cloudtrace-vpc-flow-logs"
  }

  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------
# 5. A second queue, so Splunk hears about new flow log files
#    (each Splunk input needs its own queue)
# ---------------------------------------------------------------------------

resource "aws_sqs_queue" "vpcflow_dlq" {
  name                      = "cloudtrace-vpcflow-dlq"
  message_retention_seconds = 1209600 # 14 days
}

resource "aws_sqs_queue" "vpcflow" {
  name                       = "cloudtrace-vpcflow-queue"
  visibility_timeout_seconds = 300

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.vpcflow_dlq.arn
    maxReceiveCount     = 5
  })
}

data "aws_iam_policy_document" "vpcflow_queue" {
  statement {
    sid       = "AllowLogBucketToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.vpcflow.arn]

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

resource "aws_sqs_queue_policy" "vpcflow" {
  queue_url = aws_sqs_queue.vpcflow.id
  policy    = data.aws_iam_policy_document.vpcflow_queue.json
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "test_server_id" {
  value = aws_instance.test_server.id
}

output "vpcflow_queue_url" {
  value = aws_sqs_queue.vpcflow.url
}
