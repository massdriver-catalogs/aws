locals {
  name      = var.md_metadata.name_prefix
  region    = var.api.region
  has_image = var.image_uri != ""

  # An app running on this bundle declares its own databases, caches and
  # stores. The bundle names each one's type; the connection carries its data.
  runtime_dependencies = ["aws_authentication", "api", "codebase", "network"]
  connected            = try(jsondecode(file("/massdriver/dependencies.json")), {})
  declared = {
    for k, d in try(yamldecode(file("/massdriver/bundle/massdriver.yaml")).dependencies, {}) :
    k => { type = split("@", d.resource_type)[0], many = try(d.cardinality, "one") == "many" }
    if !contains(local.runtime_dependencies, k) && try(local.connected[k], null) != null
  }
  # A dependency that takes many resources arrives as a map keyed by resource
  # ID. Each member gets the same policies a single resource would.
  many_dependencies = merge([
    for k, d in local.declared : {
      for id, v in local.connected[k] : "${k}/${id}" => { type = d.type, value = v }
    } if d.many
  ]...)
  app_dependencies = merge(
    { for k, d in local.declared : k => { type = d.type, value = local.connected[k] } if !d.many },
    local.many_dependencies,
  )

  # What the function gets from each standard type. Other types pass through
  # only as the app's environment variables.
  # Databases hand the function their password directly, so their policies,
  # which read the secret, aren't needed.
  joins_security_group = ["aws-postgres", "aws-mariadb", "aws-valkey"]
  gets_policies = {
    "aws-dynamodb-table" = ["read-write"]
    "aws-s3-bucket"      = ["read-write"]
    "aws-sqs-queue"      = ["send", "consume"]
  }

  client_security_groups = [for d in values(local.app_dependencies) : d.value.client_security_group_id if contains(local.joins_security_group, d.type)]
  app_policies = merge([
    for k, d in local.app_dependencies : {
      for p in d.value.policies : "${k}-${p.name}" => p.arn if contains(local.gets_policies[d.type], p.name)
    } if contains(keys(local.gets_policies), d.type)
  ]...)

  # Lambda keeps configuration in plain environment variables, with nowhere to
  # hide a secret, so an app that declares secrets belongs on ecs-service.
  app_secrets = try(jsondecode(file("/massdriver/secrets.json")), {})

  # Databases and caches only listen inside the VPC. Functions that don't use
  # them stay out of it and keep reaching AWS APIs without the VPC's egress.
  in_vpc          = length(local.client_security_groups) > 0
  private_subnets = var.network == null ? [] : [for s in var.network.subnets : s.id if s.tier == "private"]

  connected_regions = {
    for k, v in merge(
      {
        network  = try(var.network.region, null)
        codebase = try(var.codebase.registry.region, null)
      },
      { for k, d in local.app_dependencies : k => try(d.value.region, null) },
    ) : k => v if v != null
  }
  wrong_region = [for k, v in local.connected_regions : "${k} (${v})" if v != local.region]

  codebase_policy = var.codebase == null ? null : one([for p in var.codebase.registry.policies : p if p.name == "pull"])

  queue_arns = [for d in values(local.app_dependencies) : d.value.arn if d.type == "aws-sqs-queue"]
  # An app that takes many queues drains every one of them; otherwise it
  # drains its only queue.
  many_queue_arns = { for k, d in local.many_dependencies : k => d.value.arn if d.type == "aws-sqs-queue" }
  consumed_queues = !var.consume_queue ? {} : (
    length(local.many_queue_arns) > 0 ? local.many_queue_arns :
    length(local.queue_arns) == 1 ? { queue = local.queue_arns[0] } : {}
  )

  # An application running on this bundle declares its own variables in its
  # app block; Massdriver renders them here before the step runs.
  environment = merge(
    try(jsondecode(file("/massdriver/envs.json")), {}),
    { for e in var.environment : e.name => e.value },
  )
}

data "archive_file" "placeholder" {
  type        = "zip"
  output_path = "${path.module}/placeholder.zip"

  source {
    filename = "handler.py"
    content  = file("${path.module}/placeholder/handler.py")
  }
}

resource "aws_cloudwatch_log_group" "function" {
  name              = "/aws/lambda/${local.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "function" {
  name = local.name
  # Policies attached before the app declared its own dependencies are no
  # longer tracked here, and would otherwise block deleting the role.
  force_detach_policies = true
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "logs" {
  name = "write-logs"
  role = aws_iam_role.function.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.function.arn}:*"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "xray" {
  role       = aws_iam_role.function.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy_attachment" "vpc" {
  count      = local.in_vpc ? 1 : 0
  role       = aws_iam_role.function.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "codebase" {
  count      = local.codebase_policy != null ? 1 : 0
  role       = aws_iam_role.function.name
  policy_arn = local.codebase_policy.arn
}

# Functions that pulled through a registry connection now pull through the
# codebase. Moving keeps the attachment instead of detaching the same policy.
moved {
  from = aws_iam_role_policy_attachment.registry
  to   = aws_iam_role_policy_attachment.codebase
}

resource "aws_iam_role_policy_attachment" "app" {
  for_each   = local.app_policies
  role       = aws_iam_role.function.name
  policy_arn = each.value
}

resource "aws_security_group" "function" {
  count       = local.in_vpc ? 1 : 0
  name        = local.name
  description = "Lambda function ${local.name}: outbound only"
  vpc_id      = try(var.network.id, null)

  egress {
    description = "Databases, cache, AWS APIs and the internet through the VPC egress"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle {
    precondition {
      condition     = !local.in_vpc || var.network != null
      error_message = "A database or cache is connected, and they are only reachable inside the VPC. Connect the VPC (aws-vpc) to this function too."
    }
  }
}

resource "aws_lambda_function" "main" {
  function_name = local.name
  role          = aws_iam_role.function.arn
  architectures = ["arm64"]
  memory_size   = var.memory_mb
  timeout       = var.timeout_seconds

  package_type     = local.has_image ? "Image" : "Zip"
  image_uri        = local.has_image ? var.image_uri : null
  runtime          = local.has_image ? null : "python3.13"
  handler          = local.has_image ? null : "handler.handler"
  filename         = local.has_image ? null : data.archive_file.placeholder.output_path
  source_code_hash = local.has_image ? null : data.archive_file.placeholder.output_base64sha256

  logging_config {
    log_format = "JSON"
    log_group  = aws_cloudwatch_log_group.function.name
  }

  tracing_config {
    mode = "Active"
  }

  dynamic "vpc_config" {
    for_each = local.in_vpc ? [1] : []
    content {
      subnet_ids         = local.private_subnets
      security_group_ids = concat([aws_security_group.function[0].id], local.client_security_groups)
    }
  }

  dynamic "environment" {
    for_each = length(local.environment) > 0 ? [1] : []
    content {
      variables = local.environment
    }
  }

  lifecycle {
    precondition {
      condition     = !local.in_vpc || length(local.private_subnets) > 0
      error_message = "The connected VPC has no private subnets to run the function in."
    }
    precondition {
      condition     = length(local.wrong_region) == 0
      error_message = "This function runs in ${local.region}, the HTTP API's region, but these connected resources are elsewhere: ${join(", ", local.wrong_region)}. Connect ones from ${local.region}."
    }
    precondition {
      condition     = !var.consume_queue || length(local.consumed_queues) > 0
      error_message = "Consume from the queue is on, so the app needs exactly one SQS queue connected, or at least one in a dependency that takes many. It has ${length(local.queue_arns)} single queues and no many queues."
    }
    precondition {
      condition     = length(local.app_secrets) == 0
      error_message = "The app declares secrets (${join(", ", keys(local.app_secrets))}), and Lambda would keep them in plain environment variables. Run it on ecs-service, which injects them from Secrets Manager."
    }
  }

  depends_on = [
    aws_iam_role_policy.logs,
    aws_iam_role_policy_attachment.vpc,
    aws_iam_role_policy_attachment.codebase,
  ]
}

check "vpc_egress" {
  assert {
    condition     = !local.in_vpc || var.network == null || var.network.internet_egress || length(local.queue_arns) == 0
    error_message = "The function runs in the VPC to reach its database or cache, but the VPC has no internet egress, so calls to SQS will time out unless the VPC has an endpoint for it. S3 and DynamoDB go through the VPC's gateway endpoints."
  }
}

resource "aws_apigatewayv2_integration" "main" {
  api_id                 = var.api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.main.invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 30000
}

resource "aws_apigatewayv2_route" "main" {
  for_each  = toset(var.routes)
  api_id    = var.api.id
  route_key = each.value
  target    = "integrations/${aws_apigatewayv2_integration.main.id}"
}

resource "aws_lambda_permission" "api" {
  statement_id  = "AllowInvokeFromApi"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.main.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${var.api.execution_arn}/*/*"

  # Swapping the placeholder for an image replaces the function, and AWS drops
  # its permissions with it.
  lifecycle {
    replace_triggered_by = [aws_lambda_function.main.package_type]
  }
}

resource "aws_lambda_event_source_mapping" "queue" {
  for_each         = local.consumed_queues
  event_source_arn = each.value
  function_name    = aws_lambda_function.main.arn
  batch_size       = 10
  # Only the messages the function reports as failed are retried, so one bad
  # message doesn't send the rest of its batch to the dead-letter queue.
  function_response_types = ["ReportBatchItemFailures"]

  depends_on = [aws_iam_role_policy_attachment.app]
}

moved {
  from = aws_lambda_event_source_mapping.queue[0]
  to   = aws_lambda_event_source_mapping.queue["queue"]
}

# These attached the same policies the app attachments now hold. Destroying
# them would detach those policies out from under the new attachments.
removed {
  from = aws_iam_role_policy_attachment.databases
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_iam_role_policy_attachment.table
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_iam_role_policy_attachment.bucket
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_iam_role_policy_attachment.queue
  lifecycle {
    destroy = false
  }
}
