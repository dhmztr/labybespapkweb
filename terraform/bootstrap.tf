variable "dynv6_token" {
  type        = string
  sensitive   = true
  description = "Token HTTP API z panelu dynv6.com"
}

# 1. Automatyczna aktualizacja rekordu CNAME dla app.unter.dynv6.net
resource "terraform_data" "dynv6_cname" {
  triggers_replace = [aws_lb.main.dns_name]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    environment = {
      DYNV6_TOKEN = var.dynv6_token
      ALB_DNS     = "${aws_lb.main.dns_name}."
    }
    command = <<-EOT
      set -euo pipefail
      ZONE_ID=$(curl -sf -H "Authorization: Bearer $${DYNV6_TOKEN}" \
        "https://dynv6.com/api/v2/zones" | jq -r '.[] | select(.name=="unter.dynv6.net") | .id')

      RECORD_ID=$(curl -sf -H "Authorization: Bearer $${DYNV6_TOKEN}" \
        "https://dynv6.com/api/v2/zones/$${ZONE_ID}/records" | jq -r '.[] | select(.name=="app" and .type=="CNAME") | .id')

      PAYLOAD=$(jq -n --arg data "$${ALB_DNS}" '{name: "app", type: "CNAME", data: $data}')

      if [ -n "$${RECORD_ID}" ]; then
        curl -sf -X PATCH "https://dynv6.com/api/v2/zones/$${ZONE_ID}/records/$${RECORD_ID}" \
          -H "Authorization: Bearer $${DYNV6_TOKEN}" \
          -H "Content-Type: application/json" \
          -d "$${PAYLOAD}" >/dev/null
      else
        curl -sf -X POST "https://dynv6.com/api/v2/zones/$${ZONE_ID}/records" \
          -H "Authorization: Bearer $${DYNV6_TOKEN}" \
          -H "Content-Type: application/json" \
          -d "$${PAYLOAD}" >/dev/null
      fi
      echo "Zaktualizowano CNAME app.unter.dynv6.net -> $${ALB_DNS}"
    EOT
  }
}

# 2. Automatyczne zbudowanie i wypchniecie obrazu Dockera do nowego ECR
resource "terraform_data" "ecr_push" {
  triggers_replace = [aws_ecr_repository.app.id]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      aws ecr get-login-password --region ${var.aws_region} | \
        docker login --username AWS --password-stdin "${split("/", aws_ecr_repository.app.repository_url)[0]}"
      docker build -t "${aws_ecr_repository.app.repository_url}:latest" "${path.module}/.."
      docker push "${aws_ecr_repository.app.repository_url}:latest"
    EOT
  }
}

# 3. Definicja i jednorazowe uruchomienie migracji SQL na nowej instancji RDS
resource "aws_ecs_task_definition" "migrate" {
  family                   = "${var.project_name}-migrate"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_execution.arn

  container_definitions = jsonencode([
    {
      name      = "migrate"
      image     = "postgres:16-alpine"
      essential = true
      command   = ["sh", "-c", "echo \"$SQL_B64\" | base64 -d | psql -v ON_ERROR_STOP=1"]
      environment = [
        { name = "PGHOST", value = aws_db_instance.postgres.address },
        { name = "PGPORT", value = "5432" },
        { name = "PGDATABASE", value = aws_db_instance.postgres.db_name },
        { name = "PGSSLMODE", value = "require" },
        { name = "SQL_B64", value = base64encode(join("\n", [for f in sort(fileset("${path.module}/../migrations", "*.sql")) : file("${path.module}/../migrations/${f}")])) }
      ]
      secrets = [
        { name = "PGUSER", valueFrom = "${aws_secretsmanager_secret.db.arn}:username::" },
        { name = "PGPASSWORD", valueFrom = "${aws_secretsmanager_secret.db.arn}:password::" }
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.app.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "migrate"
        }
      }
    }
  ])
}

resource "terraform_data" "db_migrate" {
  triggers_replace = [aws_db_instance.postgres.id]

  depends_on = [
    aws_ecs_cluster.main,
    aws_ecs_task_definition.migrate,
    aws_secretsmanager_secret_version.db,
    aws_iam_role_policy_attachment.ecs_execution_default,
    aws_iam_role_policy.ecs_secrets,
  ]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      TASK_ARN=$(aws ecs run-task \
        --region ${var.aws_region} \
        --cluster "${aws_ecs_cluster.main.name}" \
        --task-definition "${aws_ecs_task_definition.migrate.arn}" \
        --launch-type FARGATE \
        --network-configuration "awsvpcConfiguration={subnets=[${aws_subnet.app_a.id},${aws_subnet.app_b.id}],securityGroups=[${aws_security_group.app.id}],assignPublicIp=ENABLED}" \
        --query 'tasks[0].taskArn' --output text)

      aws ecs wait tasks-stopped \
        --region ${var.aws_region} \
        --cluster "${aws_ecs_cluster.main.name}" \
        --tasks "$${TASK_ARN}"

      EXIT_CODE=$(aws ecs describe-tasks \
        --region ${var.aws_region} \
        --cluster "${aws_ecs_cluster.main.name}" \
        --tasks "$${TASK_ARN}" \
        --query 'tasks[0].containers[0].exitCode' --output text)

      test "$${EXIT_CODE}" = "0"
    EOT
  }
}
