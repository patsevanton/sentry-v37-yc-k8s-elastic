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

  # 8 vCPU / 32 GiB на узел: при 4 vCPU / 20 GiB requests на узлах упирались
  # в 91–98 %, и поды HPA (relay, консьюмеры, snuba) висели в Pending.
  # Узлы preemptible: стенд живёт часами, а не сутками, и перезапуск
  # допустим; для постоянной нагрузки это надо менять.
  scale_policy {
    auto_scale {
      min     = 1
      max     = 2
      initial = 1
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
      memory = 32
      cores  = 8
    }

    boot_disk {
      type = "network-ssd"
      size = 65
    }

    scheduling_policy {
      preemptible = true
    }
  }
}

resource "yandex_kubernetes_node_group" "k8s_node_group_d" {
  description = "Node group for the Managed Service for Kubernetes cluster in zone D"
  name        = "k8s-node-group-d"
  cluster_id  = yandex_kubernetes_cluster.sentry.id
  version     = "1.35"

  scale_policy {
    auto_scale {
      min     = 1
      max     = 2
      initial = 1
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
      memory = 32
      cores  = 8
    }

    boot_disk {
      type = "network-ssd"
      size = 65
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
  # Квота зоны — 8 vCPU, поэтому при 8 vCPU на узел здесь максимум один
  # узел: масштабирование идёт за счёт A и D.
  scale_policy {
    auto_scale {
      min     = 1
      max     = 1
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
      memory = 32
      cores  = 8
    }

    boot_disk {
      type = "network-ssd"
      size = 65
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

# Upstream-чарт вместо OCI из cr.yandex: cr.yandex периодически недоступен
# (TCP timeout), из-за чего Terraform не может скачать чарт. Образы чарта
# лежат в registry.k8s.io, который из кластера доступен.
resource "helm_release" "ingress_nginx" {
  name             = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = "4.15.1"
  namespace        = "ingress-nginx"
  create_namespace = true

  depends_on = [
    yandex_kubernetes_cluster.sentry,
    yandex_kubernetes_node_group.k8s_node_group_a,
    yandex_kubernetes_node_group.k8s_node_group_d,
    yandex_kubernetes_node_group.k8s_node_group_e
  ]

  values = [
    yamlencode({
      controller = {
        # Две реплики в разных зонах: с одной репликой отказ её зоны роняет
        # весь внешний доступ (на тесте отказа зоны Sentry был недоступен
        # ~80 с, пока под не переехал на живой узел).
        replicaCount = 2
        topologySpreadConstraints = [
          {
            maxSkew           = 1
            topologyKey       = "topology.kubernetes.io/zone"
            whenUnsatisfiable = "DoNotSchedule"
            labelSelector = {
              matchLabels = {
                "app.kubernetes.io/name"      = "ingress-nginx"
                "app.kubernetes.io/instance"  = "ingress-nginx"
                "app.kubernetes.io/component" = "controller"
              }
            }
          }
        ]
        service = {
          loadBalancerIP = local.ingress_public_ip
        }
        config = {
          "log-format-escape-json" = "true"
          "log-format-upstream" = trimspace(<<-EOT
            {"ts":"$time_iso8601","http":{"request_id":"$req_id","method":"$request_method","status_code":$status,"url":"$host$request_uri","host":"$host","uri":"$request_uri","request_time":$request_time,"user_agent":"$http_user_agent","protocol":"$server_protocol","trace_session_id":"$http_trace_session_id","server_protocol":"$server_protocol","content_type":"$sent_http_content_type","bytes_sent":"$bytes_sent"},"nginx":{"x-forward-for":"$proxy_add_x_forwarded_for","remote_addr":"$proxy_protocol_addr","http_referrer":"$http_referer"}}
          EOT
          )
        }
      }
    })
  ]
}

output "k8s_cluster_credentials_command" {
  value = "yc managed-kubernetes cluster get-credentials --id ${yandex_kubernetes_cluster.sentry.id} --external --force"
}

output "ingress_public_ip" {
  description = "External ingress-nginx IP"
  value       = local.ingress_public_ip
}

output "sentry_url" {
  description = "URL Sentry (сформирован через sslip.io из публичного IP балансировщика ingress-nginx)"
  value       = "http://sentry.${local.ingress_public_ip}.sslip.io"
}

output "grafana_url" {
  description = "URL Grafana (сформирован через sslip.io из публичного IP балансировщика ingress-nginx)"
  value       = "http://grafana.${local.ingress_public_ip}.sslip.io"
}

output "vmsingle_url" {
  description = "URL VMSingle (сформирован через sslip.io из публичного IP балансировщика ingress-nginx)"
  value       = "http://vmsingle.${local.ingress_public_ip}.sslip.io"
}
