resource "yandex_iam_service_account" "sa_k8s_editor" {
  folder_id = local.folder_id
  name      = "sa-k8s-editor"
}

resource "yandex_resourcemanager_folder_iam_member" "sa_k8s_editor_permissions" {
  folder_id = local.folder_id
  role      = "editor"
  member    = "serviceAccount:${yandex_iam_service_account.sa_k8s_editor.id}"
}

resource "time_sleep" "wait_sa" {
  create_duration = "20s"
  depends_on = [
    yandex_iam_service_account.sa_k8s_editor,
    yandex_resourcemanager_folder_iam_member.sa_k8s_editor_permissions
  ]
}

resource "yandex_kubernetes_cluster" "sentry" {
  name       = "sentry"
  folder_id  = local.folder_id
  network_id = local.network_id

  master {
    version = "1.35"
    zonal {
      zone      = local.subnet_a_zone
      subnet_id = local.subnet_a_id
    }
    public_ip = true
  }

  service_account_id      = yandex_iam_service_account.sa_k8s_editor.id
  node_service_account_id = yandex_iam_service_account.sa_k8s_editor.id
  release_channel         = "STABLE"
  depends_on              = [time_sleep.wait_sa]
}

resource "yandex_kubernetes_node_group" "k8s_node_group_a" {
  description = "Node group for the Managed Service for Kubernetes cluster in zone A"
  name        = "k8s-node-group-a"
  cluster_id  = yandex_kubernetes_cluster.sentry.id
  version     = "1.35"

  # 16 vCPU / 64 GiB на узел: профиль 800 событий/с упирался в CPU узлов
  # 8 vCPU / 32 GiB, а пул taskworker не мог вырасти (24 × 2 CPU некуда
  # планировать).
  # Квота зоны A — 96 vCPU, 256 GiB и 340 GiB SSD. Три узла по 16 vCPU дают
  # 48 vCPU, диск узла уменьшен до 50 GiB, чтобы Kafka + ClickHouse + Keeper
  # в этой же зоне уложились в квоту SSD (см. §12 README).
  scale_policy {
    auto_scale {
      min     = 1
      max     = 3
      initial = 2
    }
  }

  allocation_policy {
    location { zone = local.subnet_a_zone }
  }

  instance_template {
    platform_id = "standard-v2"

    network_interface {
      nat = false
      subnet_ids = [
        local.subnet_a_id
      ]
    }

    resources {
      memory = 64
      cores  = 16
    }

    boot_disk {
      type = "network-ssd"
      size = 50
    }

    scheduling_policy {
      # Preemptible-узел Instance Groups перезапускает через 22–24 часа
      # после запуска.
      preemptible = true
    }
  }
}

resource "yandex_kubernetes_node_group" "k8s_node_group_d" {
  description = "Node group for the Managed Service for Kubernetes cluster in zone D"
  name        = "k8s-node-group-d"
  cluster_id  = yandex_kubernetes_cluster.sentry.id
  version     = "1.35"

  # Квота зоны D — 96 vCPU, 256 GiB и 340 GiB SSD, как и в A.
  scale_policy {
    auto_scale {
      min     = 1
      max     = 3
      initial = 2
    }
  }

  allocation_policy {
    location { zone = local.subnet_d_zone }
  }

  instance_template {
    platform_id = "standard-v2"

    network_interface {
      nat = false
      subnet_ids = [
        local.subnet_d_id
      ]
    }

    resources {
      memory = 64
      cores  = 16
    }

    boot_disk {
      type = "network-ssd"
      size = 50
    }

    scheduling_policy {
      preemptible = true
    }
  }
}

resource "yandex_kubernetes_node_group" "k8s_node_group_e" {
  description = "Node group for the Managed Service for Kubernetes cluster in zone E"
  name        = "k8s-node-group-e"
  cluster_id  = yandex_kubernetes_cluster.sentry.id
  version     = "1.35"

  # Все узлы стенда используют network-ssd (HDD в зоне E не выделяют).
  # Узел того же профиля, что в A и D: при 8 vCPU / 32 GiB зона E была
  # структурным перекосом — на ней живут брокер Kafka, реплика ClickHouse,
  # Keeper и часть консьюмеров. Autoscale тоже 1–3, как в A и D; старт с
  # одного узла, второй и третий добавляет cluster autoscaler под повисшие
  # поды. Под это нужны квоты зоны E: 48 vCPU, 192 GiB RAM и ~400 GiB SSD
  # (три узла по 50 GiB плюс тома Kafka, ClickHouse и Keeper).
  scale_policy {
    auto_scale {
      min     = 1
      max     = 3
      initial = 1
    }
  }

  allocation_policy {
    location { zone = local.subnet_e_zone }
  }

  instance_template {
    platform_id = "standard-v2"

    network_interface {
      nat = false
      subnet_ids = [
        local.subnet_e_id
      ]
    }

    resources {
      memory = 64
      cores  = 16
    }

    boot_disk {
      type = "network-ssd"
      size = 50
    }

    scheduling_policy {
      preemptible = true
    }
  }
}

provider "helm" {
  kubernetes = {
    host                   = yandex_kubernetes_cluster.sentry.master[0].external_v4_endpoint
    cluster_ca_certificate = yandex_kubernetes_cluster.sentry.master[0].cluster_ca_certificate
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      args        = ["k8s", "create-token"]
      command     = "yc"
    }
  }
}

# Traefik вместо ingress-nginx: проект ingress-nginx заархивирован (март 2026),
# новых релизов и исправлений в нём больше не будет. Чарт ставится как OCI из
# ghcr.io — оттуда же приходит образ, поэтому Terraform не зависит от cr.yandex
# (он периодически недоступен по TCP, и чарт из него не скачивается).
resource "helm_release" "traefik" {
  name             = "traefik"
  chart            = "oci://ghcr.io/traefik/helm/traefik"
  version          = "43.1.0"
  namespace        = "traefik"
  create_namespace = true

  depends_on = [
    yandex_kubernetes_cluster.sentry,
    yandex_kubernetes_node_group.k8s_node_group_a,
    yandex_kubernetes_node_group.k8s_node_group_d,
    yandex_kubernetes_node_group.k8s_node_group_e
  ]

  values = [
    yamlencode({
      image = {
        registry   = "ghcr.io"
        repository = "traefik/traefik"
      }
      deployment = {
        # Две реплики в разных зонах: с одной репликой отказ её зоны роняет
        # весь внешний доступ (на ingress-nginx это давало простой ~80 с, пока
        # под не переезжал на живой узел).
        replicas = 2
      }
      topologySpreadConstraints = [
        {
          maxSkew           = 1
          topologyKey       = "topology.kubernetes.io/zone"
          whenUnsatisfiable = "DoNotSchedule"
          labelSelector = {
            matchLabels = {
              "app.kubernetes.io/name" = "traefik"
            }
          }
        }
      ]
      # При drain не вытеснять обе реплики сразу.
      podDisruptionBudget = {
        enabled      = true
        minAvailable = 1
      }
      service = {
        spec = {
          type           = "LoadBalancer"
          loadBalancerIP = local.ingress_public_ip
        }
      }
      # JSON-логи доступа вместо nginx log-format-upstream: те же поля
      # (метод, статус, путь, время, User-Agent, X-Forwarded-For, Referer).
      accessLog = {
        enabled = true
        format  = "json"
        fields = {
          headers = {
            defaultMode = "drop"
            names = {
              "User-Agent"       = "keep"
              "X-Forwarded-For"  = "keep"
              "X-Real-Ip"        = "keep"
              "Referer"          = "keep"
              "Trace-Session-Id" = "keep"
            }
          }
        }
      }
    })
  ]
}

output "k8s_cluster_credentials_command" {
  value = "yc managed-kubernetes cluster get-credentials --id ${yandex_kubernetes_cluster.sentry.id} --external --force"
}

output "ingress_public_ip" {
  description = "External Traefik IP"
  value       = local.ingress_public_ip
}

output "sentry_url" {
  description = "URL Sentry (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://sentry.${local.ingress_public_ip}.sslip.io"
}

output "grafana_url" {
  description = "URL Grafana (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://grafana.${local.ingress_public_ip}.sslip.io"
}

output "vmsingle_url" {
  description = "URL VMSingle (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://vmsingle.${local.ingress_public_ip}.sslip.io"
}
