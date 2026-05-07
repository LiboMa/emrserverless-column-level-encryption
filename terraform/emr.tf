# ---------------- EMR Serverless Application ----------------
resource "aws_emrserverless_application" "this" {
  name          = "${var.project_name}-app"
  release_label = var.emr_release_label
  type          = "spark"

  # 不配置 network_configuration → Application 使用 EMR 托管的默认网络，直接走公网访问 KMS/S3
  # Demo 场景 Keep it simple；需要私网隔离时再加 VPC

  # 预热容量：减少冷启动时间（可选；Demo 场景可关掉以省钱）
  initial_capacity {
    initial_capacity_type = "DRIVER"
    initial_capacity_config {
      worker_count = 1
      worker_configuration {
        cpu    = "2 vCPU"
        memory = "4 GB"
      }
    }
  }

  initial_capacity {
    initial_capacity_type = "EXECUTOR"
    initial_capacity_config {
      worker_count = 2
      worker_configuration {
        cpu    = "2 vCPU"
        memory = "4 GB"
      }
    }
  }

  maximum_capacity {
    cpu    = "16 vCPU"
    memory = "32 GB"
  }

  auto_stop_configuration {
    enabled              = true
    idle_timeout_minutes = 15
  }

  tags = { Name = "${var.project_name}-app" }
}
