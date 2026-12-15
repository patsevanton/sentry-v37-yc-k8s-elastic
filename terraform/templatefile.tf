resource "local_file" "write_sentry_config" {
  content         = local.sentry_config
  filename        = "${path.module}/../values_sentry.yaml"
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

  # Kafka — Strimzi в том же кластере (k8s/strimzi/kafka.yaml). Sentry
  # подключается по внутреннему listener'у sasl:9092 (SASL_PLAINTEXT +
  # SCRAM-SHA-512), bootstrap-сервис создаёт оператор Strimzi. Логин и пароль
  # берутся из Secret kafka-credentials (в него переносится Secret, который
  # создаёт User Operator).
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
      # подов, чем партиций, лишние только перебалансируют группу. Поэтому
      # число партиций задаётся не «на всякий случай» одно на все топики:
      # каждая партиция — это сегменты, индексы и файловые дескрипторы на трёх
      # брокерах, а log.retention.bytes считается на партицию. Дефолт — 6,
      # большее значение только там, где его требует масштабирование
      # консьюмеров.
      numPartitions = 6
      topicOverrides = {
        # Замер на стенде (16 КиБ события): один процесс консьюмера
        # обрабатывает ~20–28 событий/с, то есть 48 партиций × 2 процесса/под —
        # это ~2000 событий/с по консьюмерам. Профиль 800 событий/с показал,
        # что потолок был не здесь: очередь встала в taskworker-ingest
        # (см. README, §11). Меняя число партиций, правьте maxReplicaCount в
        # k8s/keda-ingest-consumer-events.yaml: maxReplicaCount =
        # numPartitions / concurrency (сейчас 48 / 2 = 24).
        "ingest-events" = { partitions = 48 }

        # Snuba-консьюмеры читают `events` и `transactions` по одному процессу
        # на под, KEDA поднимает до 12 подов (k8s/keda-snuba-consumers.yaml).
        # У `events` запас ×2 на рост реплик, у `transactions` — ровно по
        # числу подов.
        "events"       = { partitions = 24 }
        "transactions" = { partitions = 12 }

        # Commit log должен совпадать по числу партиций с исходным топиком:
        # post-process-forwarder синхронизирует его через
        # --synchronize-commit-log-topic, но лучше объявить явно.
        "snuba-commit-log"              = { partitions = 24 }
        "snuba-transactions-commit-log" = { partitions = 12 }

        # Обратная сторона: топики, которые читает один консьюмер и которые не
        # участвуют в масштабировании. Шесть партиций им не нужны — это лишние
        # сегменты и файловые дескрипторы на всех брокерах. Две партиции —
        # запас на перезапуск и второй под, у DLQ и `cdc` хватает одной.
        # Сохранность от этого не страдает: копий по-прежнему
        # replicationFactor = 3, число партиций влияет только на параллелизм.
        #
        # Уменьшать партиции у уже созданного топика нельзя: Kafka не умеет
        # урезать партиции, а topicctl apply на таком расхождении падает с
        # ErrFewerPartitions — специально, чтобы не пересоздавать топик с
        # потерей данных. Значения ниже действуют на новом стенде; на уже
        # собранном у топика останется прежнее число партиций, и это ожидаемо.
        "outcomes"                             = { partitions = 2 }
        "outcomes-dlq"                         = { partitions = 1 }
        "outcomes-billing"                     = { partitions = 2 }
        "outcomes-billing-dlq"                 = { partitions = 1 }
        "cdc"                                  = { partitions = 1 }
        "snuba-queries"                        = { partitions = 2 }
        "scheduled-subscriptions-events"       = { partitions = 1 }
        "scheduled-subscriptions-transactions" = { partitions = 1 }
        "scheduled-subscriptions-metrics"      = { partitions = 1 }
        "events-subscription-results"          = { partitions = 2 }
        "transactions-subscription-results"    = { partitions = 2 }
        "metrics-subscription-results"         = { partitions = 1 }
        "generic-metrics-subscription-results" = { partitions = 1 }
        "group-attributes"                     = { partitions = 2 }
        "ingest-attachments"                   = { partitions = 2 }
        "ingest-attachments-dlq"               = { partitions = 1 }
      }
    }
  }

  sentry_config = templatefile("${path.module}/../values_sentry.yaml.tpl", {
    sentry_admin_password         = local.sentry_admin_password
    user_email                    = "admin@sentry.local"
    ingress_public_ip             = local.ingress_public_ip
    system_url                    = "http://sentry.${local.ingress_public_ip}.sslip.io"
    ingress_hostname              = "sentry.${local.ingress_public_ip}.sslip.io"
    kafka_credentials_secret_name = local.kafka_credentials_secret_name
    relay_kafka_compression       = var.relay_kafka_compression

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

    # Redis — внешний Yandex Managed Valkey (redis-managed.tf).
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

  managed_pg_credentials_config = templatefile("${path.module}/../k8s/managed-pg-credentials.yaml.tpl", {
    secret_name = "managed-pg-credentials"
    password    = local.managed_pg_user_password_effective
  })

  managed_redis_credentials_config = templatefile("${path.module}/../k8s/managed-redis-credentials.yaml.tpl", {
    secret_name = "managed-redis-credentials"
    password    = local.managed_redis_password_effective
  })
}

resource "local_file" "write_managed_pg_credentials" {
  content         = local.managed_pg_credentials_config
  filename        = "${path.module}/../k8s/managed-pg-credentials.yaml"
  file_permission = "0600"
}

resource "local_file" "write_managed_redis_credentials" {
  content         = local.managed_redis_credentials_config
  filename        = "${path.module}/../k8s/managed-redis-credentials.yaml"
  file_permission = "0600"
}

