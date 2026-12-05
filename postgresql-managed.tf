resource "random_password" "managed_pg_user_password" {
  length  = 24
  special = false
}

resource "yandex_mdb_postgresql_cluster" "managed" {
  folder_id   = local.folder_id
  name        = "sentry-pg-managed"
  description = "Managed PostgreSQL for Sentry"
  environment = "PRODUCTION"
  network_id  = local.network_id

  config {
    version = "17"

    # s2.small (4 vCPU / 16 GiB) вместо s2.micro: на профиле 600+ событий/с
    # web, snuba и cleanup одновременно держат соединения и агрегаты, и
    # двухъядерного хоста не хватало на пиках.
    resources {
      resource_preset_id = "s2.small"
      disk_type_id       = "network-ssd"
      disk_size          = 32
    }

    pooler_config {
      pooling_mode = "TRANSACTION"
    }
  }

  # Один мастер и две реплики в A, D и E: потеря одной зоны оставляет два
  # хоста, и managed-сервис переводит мастер на уцелевший.
  dynamic "host" {
    for_each = toset(local.managed_pg_zones)
    content {
      zone      = host.value
      name      = "sentry-pg-${host.value}"
      subnet_id = local.managed_pg_zone_subnet_ids[host.value]
    }
  }

  deletion_protection = false
}

resource "yandex_mdb_postgresql_user" "sentry" {
  cluster_id = yandex_mdb_postgresql_cluster.managed.id
  name       = var.managed_pg_user
  password   = local.managed_pg_user_password_effective
  conn_limit = 200
}

resource "yandex_mdb_postgresql_database" "sentry" {
  cluster_id = yandex_mdb_postgresql_cluster.managed.id
  name       = var.managed_pg_database
  owner      = yandex_mdb_postgresql_user.sentry.name
  lc_collate = "en_US.UTF-8"
  lc_type    = "en_US.UTF-8"

  # Sentry/Django создаёт это расширение в миграциях, но в Managed PostgreSQL
  # расширениями нельзя управлять через SQL — только через API кластера.
  extension {
    name = "btree_gist"
  }

  depends_on = [yandex_mdb_postgresql_user.sentry]
}

locals {
  managed_pg_user_password_effective = var.managed_pg_user_password != "" ? var.managed_pg_user_password : random_password.managed_pg_user_password.result

  managed_pg_zones = [
    local.subnet_a_zone,
    local.subnet_d_zone,
    local.subnet_e_zone,
  ]

  managed_pg_zone_subnet_ids = {
    (local.subnet_a_zone) = local.subnet_a_id
    (local.subnet_d_zone) = local.subnet_d_id
    (local.subnet_e_zone) = local.subnet_e_id
  }

  # Особый FQDN текущего мастера. host[0].fqdn не годится: после failover
  # этот хост может стать репликой, и запись через его FQDN сломается.
  managed_pg_host = "c-${yandex_mdb_postgresql_cluster.managed.id}.rw.mdb.yandexcloud.net"
}

output "managed_pg_cluster_id" {
  value = yandex_mdb_postgresql_cluster.managed.id
}

output "managed_pg_host" {
  value = local.managed_pg_host
}

output "managed_pg_user" {
  value = var.managed_pg_user
}

output "managed_pg_password" {
  value     = local.managed_pg_user_password_effective
  sensitive = true
}

output "managed_pg_database" {
  value = var.managed_pg_database
}

output "managed_pg_port" {
  value = 6432
}
