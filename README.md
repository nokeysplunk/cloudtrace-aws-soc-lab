# CloudTrace: Cloud SOC Detection Lab (AWS + Splunk)

A working cloud SOC in miniature. AWS security logs flow into Splunk, where I write detections mapped to MITRE ATT&CK, simulate attacks against my own account, and document each incident.

## How the data flows

1. An action happens in AWS (an API call, an IAM change, a network connection).
2. CloudTrail writes the record to an encrypted S3 bucket.
3. S3 sends a notification to an SQS queue.
4. The Splunk Add-on for AWS reads the queue, downloads the log file, and indexes it.
5. Splunk searches run against the events.

![Data flow](screenshots/week1-data-flow.png)

## Tools

- AWS: CloudTrail, S3, SQS, IAM
- Splunk Enterprise with the Splunk Add-on for AWS
- Terraform for all AWS infrastructure
- Git and GitHub for version control

## Week 1: Log pipeline (complete)

- Built 13 AWS resources with Terraform: an encrypted, versioned log bucket with a 30-day lifecycle rule, a CloudTrail trail with log file validation, an SQS queue with a dead-letter queue, and a least-privilege IAM user for Splunk.
- Connected Splunk to AWS with an SQS-based S3 input.
- Verified the pipeline end to end by creating and deleting a test bucket, then finding both events in Splunk.

![Terraform apply](screenshots/week1-terraform-apply.png)

![First Splunk search](screenshots/week1-first-splunk-search.png)

## Week 2: More log sources and a SOC dashboard (complete)

- Added two more log sources with Terraform: VPC Flow Logs from a test server and S3 access logs from a bucket of fake patient data. Each source has its own SQS queue and Splunk input.
- Wrote six baseline SPL queries to learn what normal looks like: top API calls, active identities, source countries, failed calls, access key use, and blocked network traffic.
- Built a six-panel SOC dashboard in Splunk and saved its source in `dashboards/`.
- Added a GitHub Actions workflow that checks Terraform formatting and validity on every push.

![SOC dashboard](screenshots/week2-soc-dashboard.png)

Within hours of going online, the test server was probed hundreds of times by internet scanners. The firewall rule allowing only my own IP blocked every one.

![Allowed vs blocked traffic](screenshots/week2-vpcflow-allowed-blocked.png)

![Passing Terraform checks](screenshots/week2-github-actions-passing.png) 

## Troubleshooting log


**Problem:** CloudTrail delivered 55 log files to S3, but Splunk showed zero events.

**Investigation:** I checked each link in the chain. The bucket had files and the queue was empty, so Splunk was reading messages and then dropping them. The add-on's internal logs (`index=_internal sourcetype=aws:sqsbaseds3:log`) showed two causes in sequence.

**Cause 1:** The input was validating SNS signatures. My messages come straight from S3 and carry no signature, so every message was rejected. Fix: turned off signature validation on the input.

**Cause 2:** After that, downloads failed. The bucket has versioning on, and the Splunk IAM user was missing `s3:GetObjectVersion`. Fix: added the permission in Terraform and applied it.

**Recovery:** Rejected messages had moved to the dead-letter queue. I redrove them to the main queue and recovered every event.

**Problem 2:** IAM activity was missing from Splunk. A search for `eventSource=iam.amazonaws.com` returned zero events over seven days.

**Cause:** IAM is a global service, and AWS records its events in us-east-1. My trail was single-Region in us-east-2, so it never received them.

**Fix:** Changed the trail to multi-Region in Terraform and applied it. Confirmed with a test call (`GetUser`) that appeared in Splunk within 15 minutes.

**Problem 3:** VPC Flow Log events were collected but did not appear in the `aws_vpcflow` index.

**Cause:** The input's Index field was left on `default`, so events were filed in the main index.

**Fix:** Pointed the input at `aws_vpcflow`. Lesson: after creating any input, check the Index column on the Inputs page. 

## Next

- Week 3: Eight detections mapped to MITRE ATT&CK
- Week 4: Incident reports, automated response, AI-assisted triage