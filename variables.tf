variable "folder_id" {
  description = "Yandex Cloud folder ID (optional; defaults to client config)"
  type        = string
  default     = ""
}


variable "sentry_cleanup_days" {
  description = "Sentry data retention in days (cleanup job); the nodestore bucket expires objects one day later"
  type        = number
  default     = 90
}

variable "sentry_incluster_kafka_enabled" {
  description = "Use in-chart Kafka instead of external Strimzi Kafka"
  type        = bool
  default     = false
}


variable "external_kafka_provisioning_enabled" {
  description = "Enable Sentry Helm externalKafka topic provisioning job"
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Yandex Managed PostgreSQL
# ---------------------------------------------------------------------------

variable "managed_pg_user" {
  description = "Managed PostgreSQL username for Sentry"
  type        = string
  default     = "sentry"
}

variable "managed_pg_user_password" {
  description = "Managed PostgreSQL password for Sentry (if empty, Terraform generates random)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "managed_pg_database" {
  description = "Managed PostgreSQL database name for Sentry"
  type        = string
  default     = "sentry"
}

# ---------------------------------------------------------------------------
# Yandex Managed Redis
# ---------------------------------------------------------------------------

variable "managed_redis_name" {
  description = "Managed Redis cluster name"
  type        = string
  default     = "sentry-redis-managed"
}

variable "managed_redis_user" {
  description = "Managed Redis username for Sentry"
  type        = string
  default     = "sentry"
}

variable "managed_redis_password" {
  description = "Managed Redis password for Sentry (if empty, Terraform generates random)"
  type        = string
  default     = ""
  sensitive   = true
}
