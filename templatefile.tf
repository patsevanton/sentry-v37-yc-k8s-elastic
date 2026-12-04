resource "local_file" "write_sentry_config" {
  content         = local.sentry_config
  filename        = "values_sentry.yaml"
  file_permission = "0644"
}

locals {
  sentry_admin_password = "admin"

  external_clickhouse_effective = {
    host                   = "clickhouse-sentry-clickhouse.clickhouse.svc.cluster.local"
    tcpPort                = 9000
    httpPort               = 8123
    username               = "default"
    password               = ""
    database               = "default"
    singleNode             = false
    clusterName            = "sentry-cluster"
    distributedClusterName = "sentry-cluster"
    secure                 = false
  }

  kafka_credentials_secret_name = "kafka-credentials"

  # Kafka — Strimzi в том же кластере (k8s/strimzi/kafka.yaml), внешний
  # managed-кластер больше не используется. Sentry подключается по внутреннему
  # listener'у sasl:9092 (SASL_PLAINTEXT + SCRAM-SHA-512), bootstrap-сервис
  # создаёт оператор Strimzi. Логин и пароль берутся из Secret
  # kafka-credentials (в него переносится Secret, который создаёт User Operator).
  external_kafka_effective = {
    cluster = [{
      host = "kafka-cluster-kafka-bootstrap.kafka.svc.cluster.local"
      port = 9092
    }]
    sasl = {
      mechanism = "SCRAM-SHA-512"
    }
    security = {
      protocol = "SASL_PLAINTEXT"
    }
    provisioning = {
      enabled           = var.external_kafka_provisioning_enabled
      replicationFactor = 3
      # Партиции — потолок параллелизма консьюмеров: KEDA не поднимет больше
      # подов, чем партиций, лишние только перебалансируют группу. Замер на
      # стенде (16 КиБ события): один процесс консьюмера обрабатывает
      # ~20–28 событий/с, то есть 24 партиции × 2 процесса/под — это ~1000
      # событий/с по консьюмерам. На прогоне 800 событий/с relay принял
      # 693 события/с, а потолок оказался не здесь: очередь встала в
      # taskworker-ingest, где четыре пода обрабатывают ~85 событий/с (см.
      # README, §12). Меняя число партиций, правьте maxReplicaCount в
      # k8s/keda-ingest-consumer-events.yaml.
      numPartitions = 24
    }
  }

  sentry_config = templatefile("${path.module}/values_sentry.yaml.tpl", {
    sentry_admin_password         = local.sentry_admin_password
    user_email                    = "admin@sentry.local"
    ingress_public_ip             = local.ingress_public_ip
    system_url                    = "http://sentry.${local.ingress_public_ip}.sslip.io"
    ingress_hostname              = "sentry.${local.ingress_public_ip}.sslip.io"
    kafka_credentials_secret_name = local.kafka_credentials_secret_name

    filestore = {
      s3 = {
        accessKey  = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.access_key
        secretKey  = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.secret_key
        bucketName = yandex_storage_bucket.sentry_filestore.bucket
      }
    }

    nodestore = {
      s3 = {
        accessKeyId     = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.access_key
        secretAccessKey = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.secret_key
        bucketName      = yandex_storage_bucket.sentry_nodestore.bucket
      }
    }

    sentry_cleanup_days = var.sentry_cleanup_days

    postgresql_enabled = false

    # Redis — внешний Yandex Managed Valkey (redis-managed.tf). Сабчарт Redis
    # в namespace sentry больше не ставится.
    redis_enabled          = false
    external_redis_enabled = true
    external_redis = {
      host = local.managed_redis_host
      port = 6379
      ssl  = false
    }

    external_postgresql_enabled = true
    external_postgresql = {
      host     = local.managed_pg_host
      port     = 6432
      username = var.managed_pg_user
      password = local.managed_pg_user_password_effective
      database = var.managed_pg_database
      sslmode  = "require"
    }
    kafka_enabled  = var.sentry_incluster_kafka_enabled
    external_kafka = local.external_kafka_effective

    external_clickhouse                  = local.external_clickhouse_effective
    sentry_hooks_active_deadline_seconds = 7200
  })

  managed_pg_credentials_config = templatefile("${path.module}/k8s/managed-pg-credentials.yaml.tpl", {
    secret_name = "managed-pg-credentials"
    password    = local.managed_pg_user_password_effective
  })

  managed_redis_credentials_config = templatefile("${path.module}/k8s/managed-redis-credentials.yaml.tpl", {
    secret_name = "managed-redis-credentials"
    password    = local.managed_redis_password_effective
  })
}

resource "local_file" "write_managed_pg_credentials" {
  content         = local.managed_pg_credentials_config
  filename        = "${path.module}/k8s/managed-pg-credentials.yaml"
  file_permission = "0600"
}

resource "local_file" "write_managed_redis_credentials" {
  content         = local.managed_redis_credentials_config
  filename        = "${path.module}/k8s/managed-redis-credentials.yaml"
  file_permission = "0600"
}

