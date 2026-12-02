resource "yandex_iam_service_account" "sa_s3_sentry" {
  folder_id   = local.folder_id
  name        = "sa-s3-sentry"
  description = "Service account for Sentry S3 filestore"
}

resource "yandex_resourcemanager_folder_iam_member" "sa_s3_sentry_storage_editor" {
  folder_id = local.folder_id
  role      = "storage.editor"
  member    = "serviceAccount:${yandex_iam_service_account.sa_s3_sentry.id}"
}

resource "yandex_iam_service_account_static_access_key" "sa_s3_sentry_key" {
  service_account_id = yandex_iam_service_account.sa_s3_sentry.id
  description        = "Static access key for Sentry filestore in Object Storage"
}

resource "yandex_storage_bucket" "sentry_filestore" {
  access_key    = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.access_key
  secret_key    = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.secret_key
  bucket        = "sentry-filestore-${local.folder_id}"
  force_destroy = true
  depends_on    = [yandex_resourcemanager_folder_iam_member.sa_s3_sentry_storage_editor]
}

output "sentry_s3_access_key" {
  value     = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.access_key
  sensitive = true
}

output "sentry_s3_secret_key" {
  value     = yandex_iam_service_account_static_access_key.sa_s3_sentry_key.secret_key
  sensitive = true
}

output "sentry_s3_bucket_name" {
  value = yandex_storage_bucket.sentry_filestore.bucket
}

# --- Nodestore -----------------------------------------------------------------
#
# Хранилище сырых событий (nodestore). Отдельный бакет и отдельный сервисный
# аккаунт: nodestore пишется на каждый инжест, поэтому его ключ не должен
# совпадать с ключом filestore.
#
# Срок жизни объектов задаёт lifecycle-правило, а не Sentry: у плагина
# sentry-nodestore-s3 `cleanup()` — no-op, если не включён `delete_through`.
# Правило на день длиннее `cleanup --days`, чтобы Sentry успел удалить строки
# событий из PostgreSQL и детали ещё существующих событий не начали отдавать
# 500.

resource "yandex_iam_service_account" "sa_s3_nodestore" {
  folder_id   = local.folder_id
  name        = "sa-s3-nodestore"
  description = "Service account for Sentry S3 nodestore"
}

resource "yandex_resourcemanager_folder_iam_member" "sa_s3_nodestore_storage_editor" {
  folder_id = local.folder_id
  role      = "storage.editor"
  member    = "serviceAccount:${yandex_iam_service_account.sa_s3_nodestore.id}"
}

resource "yandex_iam_service_account_static_access_key" "sa_s3_nodestore_key" {
  service_account_id = yandex_iam_service_account.sa_s3_nodestore.id
  description        = "Static access key for Sentry nodestore in Object Storage"
}

resource "yandex_storage_bucket" "sentry_nodestore" {
  access_key    = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.access_key
  secret_key    = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.secret_key
  bucket        = "sentry-nodestore-${local.folder_id}"
  force_destroy = true
  depends_on    = [yandex_resourcemanager_folder_iam_member.sa_s3_nodestore_storage_editor]

  # Плагин раскладывает ключи как nodestore/<id[:2]>/<id[2:6]>/<id[6:]>.
  # Фильтр по префиксу оставлен на случай, если бакет когда-нибудь переиспользуют.
  lifecycle_rule {
    id      = "expire-nodestore"
    enabled = true

    filter {
      prefix = "nodestore/"
    }

    expiration {
      days = var.sentry_cleanup_days + 1
    }
  }
}

output "sentry_nodestore_s3_access_key" {
  value     = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.access_key
  sensitive = true
}

output "sentry_nodestore_s3_secret_key" {
  value     = yandex_iam_service_account_static_access_key.sa_s3_nodestore_key.secret_key
  sensitive = true
}

output "sentry_nodestore_s3_bucket_name" {
  value = yandex_storage_bucket.sentry_nodestore.bucket
}
