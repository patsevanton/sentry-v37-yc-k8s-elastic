# Sentry v37.1.1 в Yandex Cloud на Kubernetes

> **Контекстный уровень: Level 1 (Project Details).**
> Перед любым изменением кода или инфраструктуры используй эту карту для навигации.
> Не запускай grep по всему репозиторию вслепую — ориентируйся по разделам ниже.

## Project Map / Карта проекта

| Компонент | Технология | Где управляется | Namespace |
|-----------|-----------|-----------------|-----------|
| Sentry App | Helm chart `sentry/sentry` v37.1.1 | `values_sentry.yaml.tpl`, `terraform/templatefile.tf` | `sentry` |
| PostgreSQL | Yandex Managed PostgreSQL | `terraform/postgresql-managed.tf` | — (внешний) |
| Redis | Yandex Managed Service for Valkey 9.1 (3 хоста, A/D/F) | `terraform/redis-managed.tf` | — (внешний) |
| ClickHouse | Altinity clickhouse-operator (1 shard × 3 replicas + Keeper) | `k8s/clickhouse/` | `clickhouse` |
| Kafka | Strimzi 1.4.0 (KRaft: 3 контроллера + 3 брокера) | `k8s/strimzi/`, Helm `strimzi/strimzi-kafka-operator` | `kafka` (оператор — `strimzi`) |
| Object Storage (S3) | Yandex Object Storage: `sentry-filestore-*` (артефакты) и `sentry-nodestore-*` (сырые события) | `terraform/s3.tf` | — (внешний) |
| Autoscaling | KEDA v2.21.1 | Helm `kedacore/keda` | `keda` |
| Monitoring | VictoriaMetrics K8s Stack v0.100.2 | `vmks-values.yaml.tftpl`, `k8s/` | `vmks` |
| Ingress / DNS | Terraform managed | `terraform/ip-dns.tf`, Terraform outputs | — |
| Infra (VPC, K8S) | Terraform | `terraform/*.tf` | — |

## Architecture

- **Infrastructure as Code**: Terraform (Yandex Cloud provider)
- **Orchestration**: Kubernetes (Yandex Managed Kubernetes)
- **Application**: Sentry v37.1.1 через Helm-чарт `sentry/sentry`
- **Database**: Yandex Managed PostgreSQL (Terraform, `terraform/postgresql-managed.tf`)
- **Cache/Buffer**: Yandex Managed Service for Valkey (Terraform, `terraform/redis-managed.tf`)
- **Analytics DB**: ClickHouse (Altinity clickhouse-operator, k8s, namespace `clickhouse`)
- **Message Broker**: Kafka (Strimzi в k8s, namespace `kafka`; для чарта Sentry — внешняя Kafka)
- **Nodestore**: S3 (Yandex Object Storage, плагин `getsentry/sentry-nodestore-s3`; чарт 37, `nodestore.backend: s3`)
- **Object Storage**: S3 (Yandex Object Storage): filestore для артефактов и nodestore для сырых событий
- **Autoscaling**: KEDA (по Kafka lag)
- **Monitoring**: VictoriaMetrics K8s Stack (VMCluster: vmstorage/vmselect/vminsert, VMAgent, Grafana)
- **DNS/IP**: Terraform managed (`terraform/ip-dns.tf`)

## Key Files / Ключевые файлы

| Файл | Назначение | Когда менять |
|------|-----------|--------------|
| `values_sentry.yaml.tpl` | Шаблон Helm values для Sentry | При изменении конфигурации Sentry, БД, Kafka, ClickHouse, S3 |
| `terraform/templatefile.tf` | Генерация `values_sentry.yaml` из шаблона | При добавлении новых переменных в шаблон |
| `values_sentry.yaml` | Сгенерированный Helm values | **НЕ редактировать вручную** — только через Terraform |
| `vmks-values.yaml.tftpl` | Шаблон Helm values для VictoriaMetrics K8s Stack (генерируется через Terraform) | При изменении мониторинга |
| `vmks-values.yaml` | Сгенерированный Helm values для VictoriaMetrics | **НЕ редактировать вручную** — только через Terraform |
| `terraform/ip-dns.tf` | DNS-записи и IP ingress | При изменении сетевой доступности |
| `terraform/redis-managed.tf` | Yandex Managed Valkey: кластер, пароль, Secret `managed-redis-credentials` | При изменении Redis, пресета или топологии |
| `terraform/*.tf` (остальные) | Terraform-ресурсы (VPC, K8S, MDB, S3) | При изменении инфраструктуры |
| `k8s/` | Kubernetes-манифесты (мониторинг, exporters, Chaos Mesh, ClickHouse, Kafka); DNS-записей здесь нет — они в `terraform/ip-dns.tf` | При изменении объектов вне Helm |
| `k8s/clickhouse/` | ClickHouseInstallation CRD для clickhouse-operator | При изменении конфигурации ClickHouse |
| `k8s/strimzi/` | Kafka: `KafkaNodePool`/`Kafka`/`KafkaUser`, PDB, JMX-метрики, VMPodScrape | При изменении конфигурации Kafka |
| `k8s/keda-*.yaml` | ScaledObject'ы: ingest-consumer, snuba-консьюмеры, пул `sentry-taskworker-ingest` | При изменении порогов лага или границ реплик |
| `k8s/chaos/` | Chaos Mesh-эксперименты и DaemonSet изоляции зоны `zone-isolate-daemonset.yaml` (`DROP_TIMEOUT` рендерит `scripts/test-zone-failure.sh`) | При изменении сценариев fault injection |
| `k8s/secret-yc-monitoring-api-key.yaml.tpl`, `k8s/managed-pg-credentials.yaml.tpl`, `k8s/managed-redis-credentials.yaml.tpl` | Шаблоны Secret'ов; готовые `*.yaml` генерирует Terraform при `apply` (в `.gitignore`, в репозитории их нет) | При изменении состава Secret'ов |
| `dashboard/` | Дашборды Grafana: `sentry-issues-events-overview.json` на экспортёре и `sentry-issues-events-via-datasource.json` на плагине `grafana-sentry-datasource` | При обновлении визуализаций; импортируется в Grafana после установки VMKS |
| `demo/` | Демо-клиенты (Python, Node.js) | При изменении примеров интеграции |
| `scripts/` | Вспомогательные скрипты | При изменении служебных скриптов |
| `scripts/test-zone-failure.sh` | Тест отказа зоны: остановка узла, замеры восстановления, отчёт в `artifacts/zone-failure-*` | При изменении проверок отказоустойчивости или состава зон |
| `scripts/audit-kafka-topics.sh` | Аудит топиков Kafka: RF >= 3, ISR >= 2, нет under-replicated партиций | При изменении проверок Kafka |
| `scripts/bootstrap-perf-projects.sh` | Создание проектов `perf-N` и выдача DSN (используется `test-nodestore-perf.sh --projects`) | При изменении нагрузочного теста |
| `scripts/bootstrap-sentry-projects.sh` | Создание проектов `demo-python`/`demo-node` и Secret'ов с DSN (вызывается `deploy-demo.sh`) | При изменении демо-клиентов |
| `scripts/update_kafka_dashboard.py` | Дописывает панели Kafka в JSON дашборда; путь передаётся аргументом или `KAFKA_DASHBOARD_JSON` | При изменении панелей Kafka |
| `scripts/deploy-demo.sh` | Установка демо-клиентов (`DEMO_NAMESPACE_*` подставляются в манифесты через `envsubst`) | При изменении демо-клиентов |
| `scripts/test-nodestore-perf.sh` | Нагрузочный тест S3 nodestore (прямой S3 + события через Sentry), отчёт в `artifacts/nodestore-perf-*` | При изменении проверок производительности nodestore |
| `k8s/nodestore-perf/` | ConfigMap со скриптами и Job'ы нагрузочного теста | При изменении сценария нагрузки |
| `scripts/validate-manifests.sh`, `.yamllint`, `.github/workflows/checks.yml` | Проверка манифестов без кластера: kubeconform по схемам Kubernetes и CRD + yamllint | При изменении манифестов, набора CRD или правил линтера |
| `docs/manifest-checks.md` | Та же проверка для читателя: что ловит kubeconform, ограничения, утилиты | При изменении `scripts/validate-manifests.sh` |

## Key Commands

- `terraform -chdir=terraform init` — инициализация Terraform
- `./scripts/validate-manifests.sh` — проверка `k8s/` и `demo/` через kubeconform и yamllint (кластер не нужен)
- `terraform -chdir=terraform plan` — план изменений инфраструктуры
- `terraform -chdir=terraform apply` — применение инфраструктуры
- `terraform -chdir=terraform output -raw ingress_public_ip` — получить внешний IP ingress
- `terraform -chdir=terraform output -raw monitoring_api_key` — получить API-ключ мониторинга (sensitive)
- `kubectl apply -f k8s/secret-yc-monitoring-api-key.yaml` — применить K8S Secret с bearer-токеном мониторинга; файл генерирует Terraform из `k8s/secret-yc-monitoring-api-key.yaml.tpl` при `apply` (в репозитории его нет, он в `.gitignore`)
- `helm upgrade --install strimzi-cluster-operator strimzi/strimzi-kafka-operator --version 1.4.0 -n strimzi --set watchAnyNamespace=true --wait --timeout=10m` — установка оператора Strimzi
- `kubectl -n kafka get kafka kafka-cluster` — проверка кластера Kafka (READY=True, KRaft)
- `kubectl -n kafka get pods` — проверка подов Kafka
- `kubectl apply -f k8s/strimzi/kafka.yaml -f k8s/strimzi/kafka-user.yaml -f k8s/strimzi/kafka-pdb.yaml` — применить Kafka, пользователя и PDB
- `kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml` — применить VMPodScrape для метрик Kafka
- `kubectl apply -f k8s/keda-ingest-consumer-events.yaml` — автоскейлинг ingest-consumer-events по Kafka lag
- `kubectl apply -f k8s/keda-snuba-consumers.yaml` — автоскейлинг snuba-консьюмеров по лагу
- `kubectl apply -f k8s/keda-taskworker.yaml` — автоскейлинг пула `sentry-taskworker-ingest` по лагу топика `taskworker-ingest` (у пула `ingest` HPA чарта выключен в `values_sentry.yaml.tpl`)
- `helm upgrade --install sentry sentry/sentry --version 37.1.1 -n sentry -f values_sentry.yaml --timeout=7200s --create-namespace` — установка/обновление Sentry
- `kubectl apply -f k8s/priority-class.yaml` — PriorityClass `vmks-critical` (до helm-релиза VictoriaMetrics)
- `helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack --version 0.100.2 -n vmks -f vmks-values.yaml --wait --timeout=15m` — установка VictoriaMetrics
- `helm upgrade --install keda kedacore/keda --version 2.21.1 -n keda --wait --timeout=10m` — установка KEDA
- `kubectl -n sentry get pods` — проверка подов Sentry
- `kubectl -n sentry get jobs` — проверка Job'ов Sentry
- `kubectl -n sentry logs deployment/sentry-web --tail=20` — логи web
- `kubectl -n sentry exec -it deploy/sentry-web -- sentry upgrade` — инициализация/миграции Sentry
- `kubectl -n clickhouse get clickhouseinstallation` — проверка ClickHouse кластера
- `kubectl -n clickhouse get pods` — проверка подов ClickHouse
- `./scripts/deploy-demo.sh` — установка демо-клиентов (проекты и DSN в Sentry, Deployment/Service в namespace из `DEMO_NAMESPACE_PYTHON`/`DEMO_NAMESPACE_NODE`, по умолчанию `demo-python` и `demo-nodejs`)
- `./scripts/test-zone-failure.sh --zone ru-central1-a` — тест отказа зоны: остановка узла зоны и замер восстановления (только на одноразовом стенде)
- `./scripts/test-zone-failure.sh --zone ru-central1-d --method drop --yes` — то же через `iptables DROP` на всех узлах зоны (DaemonSet `k8s/chaos/zone-isolate-daemonset.yaml`, изоляция снимается таймером)
- `kubectl get nodes -L topology.kubernetes.io/zone` — проверка раскладки узлов по зонам
- `kubectl -n sentry get configmap sentry-sentry -o jsonpath='{.data.sentry\.conf\.py}' | grep -A5 SENTRY_NODESTORE` — проверка, что nodestore работает на S3
- `./scripts/test-nodestore-perf.sh --rps 20 --duration 300 --yes` — нагрузочный тест nodestore (только на одноразовом стенде)
- `./scripts/audit-kafka-topics.sh` — проверить RF/ISR топиков Kafka
- `python3 scripts/update_kafka_dashboard.py path/to/yc-managed-kafka-overview.json` — дописать панели Kafka в JSON дашборда (второй аргумент/`-o` — куда писать)


## CRITICAL RULES — ОБЯЗАТЕЛЬНО

- NEVER удалять или переписывать существующие Terraform-ресурсы без явного запроса
- NEVER удалять файлы без подтверждения
- NEVER коммитить секреты, токены, пароли (.env, credentials, terraform.tfstate)
- NEVER запрашивать IAM-токен Яндекс.Облака (YC IAM token) у пользователя — это чувствительный секрет с коротким сроком жизни
- ALWAYS проверять `terraform -chdir=terraform plan` перед `terraform -chdir=terraform apply`
- ALWAYS делать git checkpoint перед крупными изменениями инфраструктуры
- Одна задача за раз. НЕ делать несколько изменений одновременно
- Если не уверен — СПРОСИ, не угадывай
- При изменении `values_sentry.yaml.tpl` помни: файл генерируется через `terraform/templatefile.tf` — проверяй шаблоны переменных
- ClickHouse работает в k8s через clickhouse-operator — проверяй CRD ClickHouseInstallation при изменениях
- При изменении namespace для clickhouse-operator проверяй, что `ClickHouseOperatorConfiguration` содержит нужные watched namespaces до запуска operator'а (operator не подхватывает изменения динамически — нужен рестарт пода)
- Демо-клиенты устанавливаются только скриптом `./scripts/deploy-demo.sh` и только по явному запросу пользователя: скрипт сам создаёт проекты в Sentry, выпускает DSN, кладёт их в Secret'ы и применяет Deployment/Service. Не деплой их вручную и не подставляй DSN руками

## Working Style / Стиль работы

- Сначала ПЛАН, потом код
- Маленькие дифы: один файл → проверка → следующий файл
- Terraform-файлы: проверяй зависимости между ресурсами перед изменением
- Helm values: сверяйся с `values_sentry.yaml.tpl` и документацией чарта
- Kubernetes манифесты: проверяй namespace и зависимости (порядок установки важен)

## Navigation Guide / Навигация для агента

Перед тем как читать исходный код или запускать поиск:

1. **Определи область изменения** по таблице из раздела **Project Map** выше.
2. **Найди конкретный файл** в разделе **Key Files** — это сократит поиск с десятков файлов до 1-2.
3. **Проверь CRITICAL RULES** — особенно если работаешь с Terraform или шаблонами.
4. **Используй git checkpoint** перед крупными изменениями.
5. Если задача требует изменений в нескольких компонентах — разбей на шаги и согласовывай каждый.

## File Structure

- `terraform/*.tf` — Terraform-конфигурация инфраструктуры
- `values_sentry.yaml.tpl` — шаблон Helm values для Sentry (генерируется через Terraform)
- `values_sentry.yaml` — сгенерированный файл (НЕ редактировать вручную)
- `k8s/` — Kubernetes-манифесты (мониторинг, exporters, chaos, ClickHouse, Kafka); DNS — в `terraform/ip-dns.tf`
- `demo/` — демо-клиенты Sentry (Python, Node.js)
- `dashboard/` — дашборды Grafana
- `scripts/` — вспомогательные скрипты
- `docs/` — дополнительная документация

## Порядок зависимостей при развёртывании

1. Terraform apply (VPC, K8S, PostgreSQL, S3, DNS)
2. ClickHouse Operator + ClickHouse Keeper + ClickHouseInstallation CRD
3. Prometheus Operator CRD
4. `k8s/priority-class.yaml` (PriorityClass `vmks-critical`) — до helm-релиза VictoriaMetrics
5. VictoriaMetrics K8s Stack (VMCluster)
6. KEDA
7. Оператор Strimzi + Kafka (`k8s/strimzi/`), Secret `kafka-credentials` в namespace `sentry`
8. Helm-репозиторий Sentry + namespace
9. `helm upgrade --install sentry` (с values из Terraform)
10. Мониторинг (Prometheus exporter, VMServiceScrape, VMPodScrape для Kafka)
11. `k8s/keda-ingest-consumer-events.yaml` — автоскейлинг консьюмера
12. `k8s/keda-taskworker.yaml` — автоскейлинг пула `sentry-taskworker-ingest` по лагу
13. Импорт дашборда `dashboard/sentry-issues-events-overview.json` в Grafana
14. Источник данных Sentry (плагин `grafana-sentry-datasource` ставится чартом VMKS) и импорт `dashboard/sentry-issues-events-via-datasource.json`
15. Демо-клиенты (`./scripts/deploy-demo.sh`)

## Зоны доступности стенда

Факты о размещении — зоны, квоты, профили нод, размеры дисков и томов —
живут только здесь. README их не повторяет: он статья для читателя, а не
справочник для агента.

- Узлы кластера — в `ru-central1-a`, `ru-central1-d`, `ru-central1-f`
  (`k8s-node-group-a/d/f` в `terraform/k8s.tf`), по одной node group на зону. Зона
  `ru-central1-b` не работает; `ru-central1-e` не используется.
- Узел: 16 vCPU, 64 GiB RAM, boot-диск `network-ssd` 50 GiB, `preemptible`.
  Autoscale: A — 3–4 (старт 4), D — 3–4 (старт 4), F — 2–2.
- Квоты зон в `ru-cloud` (проверено 31.12.2026): A и D — 96 vCPU, 320 GiB
  RAM, 640 GiB SSD; F — `compute.instanceCores.count.ru-central1-f` = 32 vCPU,
  256 GiB RAM, 512 GiB SSD. Отсюда `max = 4` в A и D (4 × 16 = 64 vCPU,
  4 × 64 = 256 GiB, 200 GiB boot + 175 GiB томов = 375 GiB SSD) и `max = 2` в
  F (2 × 16 = 32 vCPU — квота выбирается целиком). Запросы на 36, 48 и
  64 vCPU для F (`atdo2d09ep8ued05c006`, `atdv8vjoi5ldnbf8nbkq`,
  `atdor7jp2o2jnshgc0fb` от 2026-12-17) и повторный запрос на 64 vCPU
  (`atd8vkcd6efefqjds4os` от 31.12.2026) отклонены quota-manager: «В
  настоящий момент квота не может быть выделена». После увеличения квоты —
  `max = 4` в `k8s-node-group-f`, четыре узла для F в
  `scripts/check-quotas.sh` и правка этого раздела.
- Квоты managed-баз (уровень облака): `mdb.clusters.count` — 16 (нужно 2),
  `mdb.cpu.count` — 32 (нужно 24), `mdb.memory.size` — 128 GiB (нужно 96),
  `mdb.ssd.size` — 4 TiB (нужно 192 GiB). 24 vCPU — это Managed PostgreSQL
  `s2.small` (3 × 4 vCPU) плюс Valkey `hm3-c4-m16` (3 × 4 vCPU), запас 8;
  ниже 24 `terraform -chdir=terraform apply` падает на создании Valkey после Kubernetes и
  PostgreSQL. Расчёт — `scripts/check-quotas.sh`, запускать до `apply`.
- Тома на зону, все `network-ssd`: брокер Kafka 100 GiB, контроллер Kafka
  10 GiB, реплика ClickHouse 40 GiB, Keeper 10 GiB, vmstorage 10 GiB,
  vmselect 1 GiB, Alertmanager 1 GiB, Grafana 1 GiB, taskbroker и
  symbolicator Sentry по 1 GiB — итого 175 GiB сверх boot-дисков узлов
  (эта же цифра в `ZONE_VOLUMES_GIB` в `scripts/check-quotas.sh`).
- Managed PostgreSQL — `s2.small` (4 vCPU / 16 GiB, диск 32 GiB SSD), три
  хоста в A, D и F: мастер и две реплики.
- Managed Valkey 9.1 — `hm3-c4-m16` (4 vCPU / 16 GiB на хост, диск 32 GiB
  SSD), три хоста в A, D и F, persistence off, `ALLKEYS_LRU`.
- Поды ClickHouse, Keeper и Kafka разведены по зонам 1/1/1 жёстким
  `topologySpreadConstraints` (`DoNotSchedule`), см. §10 README и
  `scripts/test-zone-failure.sh`. Тем же способом разложены vmstorage (3 →
  1/1/1), vmselect (3 → 1/1/1), vminsert (2 → 1/1/0), vmagent и
  kube-state-metrics (по 2 в разных зонах). Цена жёсткого spread — под
  потерянной зоны ждёт её возврата; у vmstorage (10 GiB) и vmselect (1 GiB)
  PVC зональный. PDB есть у vmstorage/vmselect (`minAvailable: 2`), у
  vminsert/vmagent/vmalert/alertmanager/kube-state-metrics (`minAvailable: 1`);
  у Grafana и node-exporter PDB нет.
- Kafka живёт в кластере (Strimzi) и занимает SSD-тома в пулах A/D/F.
  Хранение ограничено (`log.retention.hours=24`, `log.retention.bytes=512 MiB`
  на партицию): демо-клиенты шлют события круглосуточно, и с дефолтными
  7 днями тома брокеров переполняются; сейчас диск брокера — 100 GiB.

## References / Полезные ссылки

- Документация Strimzi 1.4.0: https://strimzi.io/docs/operators/1.4.0/deploying
- Метрики Kafka Exporter: https://github.com/danielqsj/kafka_exporter#metrics
- Спецификация метрик Yandex Managed Kubernetes: https://github.com/yandex-cloud/docs/blob/master/ru/_includes/monitoring/metrics-ref/managed-kubernetes.md
