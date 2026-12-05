resource "random_password" "managed_redis_password" {
  length  = 24
  special = false
}

resource "yandex_mdb_redis_cluster" "managed" {
  folder_id   = local.folder_id
  name        = var.managed_redis_name
  description = "Managed Redis for Sentry"
  environment = "PRODUCTION"
  network_id  = local.network_id

  # Чарт Sentry подключается к Redis без TLS (externalRedis.ssl: false),
  # поэтому кластер слушает обычный порт 6379.
  tls_enabled = false

  config {
    version  = "9.1-valkey"
    password = local.managed_redis_password_effective

    # Redis держит кэш project config и буфер событий перед Kafka. При
    # переполнении вытесняем старые ключи, а не отказываем в записи: принятые
    # события уже лежат в Kafka, теряется только неотданный буфер.
    # Провайдер 0.258 принимает только верхний регистр enum, иначе
    # `Error while expanding config ... must be one of ALLKEYS_LRU`.
    maxmemory_policy = "ALLKEYS_LRU"

    backup_window_start {
      hours   = 3
      minutes = 0
    }
  }

  # Персистентность не нужна. В Redis только кэш и буфер, данные Sentry — в
  # PostgreSQL, ClickHouse и S3, а после рестарта теряется лишь то, что не
  # успело уехать в Kafka. Без AOF меньше нагрузка на диски.
  persistence_mode = "OFF"

  # hm3-c4-m16: 4 vCPU и 16 GiB на хост. Пресет hm3-c2-m8 (8 GiB) — это
  # потолок буфера событий примерно на 300 событий/с; профиль 600+ событий/с
  # упирается в него раньше, чем в ingest-consumer и ClickHouse.
  resources {
    resource_preset_id = "hm3-c4-m16"
    disk_type_id       = "network-ssd"
    disk_size          = 32
  }

  # Один шард, три хоста в A, D и E: мастер и две реплики. Потеря одной зоны
  # оставляет два хоста, failover делает managed-сервис.
  dynamic "host" {
    for_each = toset(local.managed_redis_zones)
    content {
      zone      = host.value
      subnet_id = local.managed_redis_zone_subnet_ids[host.value]
    }
  }

  deletion_protection = false
}

locals {
  managed_redis_password_effective = var.managed_redis_password != "" ? var.managed_redis_password : random_password.managed_redis_password.result

  managed_redis_zones = [
    local.subnet_a_zone,
    local.subnet_d_zone,
    local.subnet_e_zone,
  ]

  managed_redis_zone_subnet_ids = {
    (local.subnet_a_zone) = local.subnet_a_id
    (local.subnet_d_zone) = local.subnet_d_id
    (local.subnet_e_zone) = local.subnet_e_id
  }

  # Особый FQDN текущего мастера. host[0].fqdn после failover может оказаться
  # репликой, и Sentry получит READONLY на запись.
  managed_redis_host = "c-${yandex_mdb_redis_cluster.managed.id}.rw.mdb.yandexcloud.net"
}

output "managed_redis_cluster_id" {
  value = yandex_mdb_redis_cluster.managed.id
}

output "managed_redis_host" {
  value = local.managed_redis_host
}

output "managed_redis_port" {
  value = 6379
}

output "managed_redis_password" {
  value     = local.managed_redis_password_effective
  sensitive = true
}
