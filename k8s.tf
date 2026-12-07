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

  # 16 vCPU / 64 GiB на узел: пулу taskworker нужно 24 × 2 CPU, на узлах
  # 8 vCPU / 32 GiB он не планируется.
  # Квота зоны A — 96 vCPU, 256 GiB и 340 GiB SSD. Три узла по 16 vCPU дают
  # 48 vCPU, диск узла — 50 GiB, чтобы Kafka + ClickHouse + Keeper
  # в этой же зоне уложились в квоту SSD (см. §11 README).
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
  # Узел того же профиля, что в A и D: 16 vCPU / 64 GiB.
  #
  # max = 2, а не 3: фактическая квота зоны E — 32 vCPU
  # (compute.instanceCores.count.ru-central1-e), три узла по 16 vCPU в неё не
  # помещаются. С max = 3 cluster autoscaler пытается создать третий узел,
  # получает quota exceeded и оставляет поды Pending, а
  # scripts/check-quotas.sh вообще не даёт начать apply. Пока квоту не
  # поднимут до 48, в E живут два узла; после поднятия вернуть max = 3, чтобы
  # зона могла принять поды отказавшей A или D.
  scale_policy {
    auto_scale {
      min     = 1
      max     = 2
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

# Traefik ставится как OCI-чарт из ghcr.io — оттуда же приходит image.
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
        # весь внешний доступ примерно на 80 с, пока под переезжает на живой
        # узел.
        replicas = 2
      }
      # 15 с вместо дефолтных 300: иначе под на мёртвом узле пять минут
      # считается живым. С externalTrafficPolicy Local трафик уже не идёт на
      # этот узел, но под должен переехать, чтобы зона снова участвовала.
      tolerations = [
        {
          key               = "node.kubernetes.io/not-ready"
          operator          = "Exists"
          effect            = "NoExecute"
          tolerationSeconds = 15
        },
        {
          key               = "node.kubernetes.io/unreachable"
          operator          = "Exists"
          effect            = "NoExecute"
          tolerationSeconds = 15
        },
      ]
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
          # Local, а не Cluster: TCP-проверка NLB тогда отвечает сам Traefik,
          # а не kube-proxy на любом узле. Узел без пода Traefik выпадает из
          # балансировки, и трафик не ходит через мёртвую зону «транзитом».
          externalTrafficPolicy = "Local"
        }
        # Параметры проверки заданы явно: дефолты CCM не видны в манифесте,
        # а бюджет обнаружения отказа зоны считается как
        # interval × unhealthy-threshold = 2 × 3 = 6 с (см. README §10).
        #
        # interval 2s — компромисс: узел выпадает из балансировки за секунды,
        # а не за десятки секунд, но проверок остаётся немного — по одной на
        # узел раз в 2 с. Скорость обнаружения задаёт именно интервал, пороги
        # только умножают его.
        # timeout 1s — меньше интервала, иначе проверки накладываются друг на
        # друга; при этом запас огромный: TCP-хендшейк до пода Traefik на том
        # же узле занимает миллисекунды.
        # unhealthy 3 — 3 × 2 = 6 с до вывода узла: одна потерянная проверка
        # (пауза GC, мигание сети) не должна выкидывать живой узел, а 6 с
        # укладываются в бюджет, который меряет scripts/test-zone-failure.sh.
        # healthy 2 — 2 × 2 = 4 с до возврата: ёмкость после рестарта пода или
        # узла возвращается быстрее, чем узел выводится. Порог 2, а не 1, чтобы
        # не вернуть узел по одной случайно удачной проверке.
        annotations = {
          "yandex.cloud/load-balancer-healthcheck-interval"            = "2s"
          "yandex.cloud/load-balancer-healthcheck-timeout"             = "1s"
          "yandex.cloud/load-balancer-healthcheck-unhealthy-threshold" = "3"
          "yandex.cloud/load-balancer-healthcheck-healthy-threshold"   = "2"
        }
      }
      # JSON-логи доступа: те же поля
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

output "vmselect_url" {
  description = "URL vmselect (VMCluster, сформирован через sslip.io из публичного IP балансировщика Traefik). Prometheus API доступен под /select/0/prometheus"
  value       = "http://vmselect.${local.ingress_public_ip}.sslip.io"
}
