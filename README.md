# Развёртывание Sentry v37.0.0 в Yandex Cloud на Kubernetes

## Цели статьи

Статья описывает процесс развёртывания Sentry v37.0.0 в Yandex Cloud на кластере Kubernetes. Будет развёрнуто:

- Инфраструктура через Terraform (K8S, PostgreSQL, Object Storage, VPC).
- ClickHouse через [Altinity clickhouse-operator](https://github.com/Altinity/clickhouse-operator) в Kubernetes (кластер 1 shard × 3 replicas + ClickHouse Keeper).
- Kafka через [Strimzi](https://strimzi.io/) в Kubernetes (KRaft: 3 контроллера + 3 брокера, `replication.factor=3`).
- ~~Elasticsearch 9.x через ECK Operator для nodestore~~ (перенесено в `backup/`, не используется — nodestore хранится в S3, см. §4.2.1).
- Sentry в Kubernetes через Helm-чарт.
- S3 filestore (Yandex Object Storage) для артефактов Sentry (debug-символы, source maps).
- KEDA — автоскейлинг воркеров Sentry по накоплению сообщений в Kafka-очередях.
- VictoriaMetrics K8s Stack (VMSingle, VMAgent, Grafana, vmalert, node-exporter, kube-state-metrics).
- Мониторинг Sentry через Prometheus exporter.
- Мониторинг Strimzi Kafka в Grafana (JMX Prometheus Exporter и Kafka Exporter через VMPodScrape).
- Демо-клиенты Sentry (Python/FastAPI, Node.js/Express).

## Применение через Terraform (корень репозитория)

Инфраструктура применяется одним root Terraform-стеком из корня репозитория (`*.tf` в root).

**Зоны доступности.** Узлы кластера создаются в `ru-central1-a`, `ru-central1-d` и `ru-central1-e` (по одной node group на зону). Поды ClickHouse, Keeper и Kafka разведены по зонам жёстким `topologySpreadConstraints` (по одному на зону), проверка потери зоны — в [§11](#11-отказ-зоны-тест-устойчивости).

Как размещены ресурсы стенда:

- Node group в A, D и E — 16 vCPU, 64 GiB RAM, диск узла `network-ssd` 50 GiB. Профиль одинаковый во всех трёх зонах: Kafka, ClickHouse и Keeper разведены по одной реплике на зону, поэтому каждая зона несёт один брокер, одну реплику ClickHouse и один Keeper. Autoscale 1–3 узла в каждой зоне: старт 2 в A и D, 1 в E, дальше узлы добавляет cluster autoscaler под повисшие поды. Узлы preemptible. Квоты A/D — 96 vCPU и 256 GiB; под три узла в E нужны 48 vCPU, 192 GiB RAM и около 400 GiB SSD (узлы плюс тома Kafka, ClickHouse и Keeper). Хосты Managed PostgreSQL и Valkey добавляют по 4 vCPU, 16 GiB RAM и 32 GiB SSD в каждой зоне: в E выходит 56 vCPU, 224 GiB RAM и около 465 GiB SSD, поэтому квоту E надо поднять до применения.
- Все диски стенда — SSD: узлы кластера, тома ClickHouse, Keeper и Kafka, тома Sentry (taskbroker, symbolicator) и Grafana, а также диски Managed PostgreSQL и Valkey. Для томов класс задан явно (`yc-network-ssd` в манифестах `k8s/`, `values_sentry.yaml.tpl` и `vmks-values.yaml.tftpl`): дефолтный в YC — `yc-network-hdd`, и без явного класса поды встают в `Pending` при исчерпании квоты на HDD.
- Managed PostgreSQL — `s2.small` (4 vCPU / 16 GiB), три хоста в A, D и E: мастер и две реплики.
- Managed Valkey — `hm3-c4-m16` (4 vCPU / 16 GiB на хост), три хоста в A, D и E: мастер и две реплики.
- Object Storage — два бакета: `sentry-filestore-*` для артефактов и `sentry-nodestore-*` для сырых событий (lifecycle на 91 день).

**Расширения PostgreSQL.** При миграциях Sentry создаёт расширение `btree_gist`, но в Managed PostgreSQL расширениями нельзя управлять командами SQL — они подключаются через API кластера. Поэтому у базы `sentry` в [postgresql-managed.tf](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/postgresql-managed.tf) объявлен блок:

```hcl
extension {
  name = "btree_gist"
}
```

Без него post-install hook `sentry-db-init` (`sentry upgrade`) падает с `permission denied to create extension "btree_gist"` и установка Sentry не завершается.

Подготовка:

```bash
export YC_TOKEN=$(yc iam create-token)
export YC_CLOUD_ID=$(yc config get cloud-id)
export YC_FOLDER_ID="<ваш-folder-id>"
```

Применение инфраструктуры:

```bash
terraform init
terraform apply
```

### 0. ClickHouse (Altinity clickhouse-operator)

ClickHouse для Sentry/Snuba развёрнут в Kubernetes через [Altinity clickhouse-operator](https://github.com/Altinity/clickhouse-operator). Кластер: **1 shard × 3 replicas**, namespace `clickhouse`. Координация репликации через **ClickHouse Keeper** (3 узла, тот же namespace).

**Преимущества перед Managed ClickHouse:**
- `system.clusters` отдаёт порт 9000 (no TLS) — Snuba работает без `secure=true`;
- DNS-хостнеймы резолвятся внутри кластера;
- Полный контроль над версией ClickHouse, конфигурацией и ресурсами;
- Clickhouse-operator обычно дешевле;

**0.1. Установка clickhouse-operator**

Operator устанавливается вручную. Helm-values задаются в файле [clickhouse-operator-values.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/clickhouse-operator-values.yaml) (operator смотрит только namespace `clickhouse`).

```bash
helm repo add clickhouse-operator https://helm.altinity.com
helm repo update
helm upgrade --install clickhouse-operator clickhouse-operator/altinity-clickhouse-operator \
  --version 0.27.4 \
  --namespace clickhouse-operator \
  --create-namespace \
  -f clickhouse-operator-values.yaml \
  --wait
```

Проверка:

```bash
kubectl -n clickhouse-operator get pods
kubectl get crd | grep clickhouse
```


**0.2. ClickHouse Keeper (координация репликации)**

ClickHouse с `replicasCount > 1` требует ZooKeeper-совместимый координатор для репликации данных. В этом проекте используется [ClickHouse Keeper](https://clickhouse.com/docs/guides/sre/keeper/clickhouse-keeper).


```bash
kubectl create namespace clickhouse
kubectl apply -f k8s/clickhouse/clickhouse-keeper-installation.yaml
```

Дождитесь готовности всех 3 подов Keeper:

```bash
kubectl -n clickhouse get pods -l clickhouse-keeper.altinity.com/chk=clickhouse-keeper
```

**0.3. Кластер ClickHouse**

```bash
kubectl apply -f k8s/clickhouse/clickhouse-installation.yaml
```

Проверка готовности:

```bash
kubectl -n clickhouse get clickhouseinstallation sentry-clickhouse
```

Убедитесь, что в STATUS отображается `Completed` и что поды Running.

**0.4. Endpoint для Sentry (Snuba)**

Кластер доступен из namespace `sentry` по адресу load-balancer сервиса:
- **TCP**: `clickhouse-sentry-clickhouse.clickhouse.svc.cluster.local:9000`
- **HTTP**: `clickhouse-sentry-clickhouse.clickhouse.svc.cluster.local:8123`

В `system.clusters` имя кластера — `sentry-cluster`, порт `9000`. Значения `clusterName` и `distributedClusterName` в `values_sentry.yaml` должны совпадать с этим именем.

Пользователь `default` используется без пароля (`networks/ip: 0.0.0.0/0`).

### 1. ~~Elasticsearch (nodestore) и оператор ECK~~ (не используется)

> **Статус:** компоненты перенесены в `backup/`. Nodestore хранится в S3 (Yandex Object Storage), см. §4.2.1. Историческая инструкция, манифесты и Dockerfile сохранены в `backup/elasticsearch-sections.md`, `backup/elasticsearch.yaml`, `backup/Dockerfile.sentry-nodestore`, `backup/Dockerfile.snuba-nodestore`.

### 2. Prometheus Operator CRD

VictoriaMetrics Operator по умолчанию включает конвертацию Prometheus-совместимых CRD (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe`, `ScrapeConfig`, `AlertmanagerConfig` из `monitoring.coreos.com`). Если эти CRD не установлены в кластере, VictoriaMetrics operator падает при старте с ошибкой:

```
if kind is a CRD, it should be installed before calling Start
```

Установите **только CRD** (без самого Prometheus Operator):

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus-operator-crds prometheus-community/prometheus-operator-crds --version 33.0.2
```

Проверка:

```bash
kubectl get crd | grep monitoring.coreos.com
```

### 3. VictoriaMetrics K8s Stack

Стек [VictoriaMetrics K8s Stack](https://docs.victoriametrics.com/helm/victoria-metrics-k8s-stack/) поднимает оператор VictoriaMetrics, **VMSingle**, **VMAgent**, **Grafana**, **vmalert**, Alertmanager, **node-exporter** и **kube-state-metrics**.

Нужен уже установленный **Traefik** с классом `traefik` или Gateway API.

Terraform ставит Traefik сам (`helm_release.traefik` в `k8s.tf`) из OCI-чарта `oci://ghcr.io/traefik/helm/traefik` версии **43.1.0**. `ingress-nginx` больше не используется: проект заархивирован (март 2026) и новых релизов не выпускает. OCI-чарт Yandex Marketplace из `cr.yandex` тоже не используется: `cr.yandex` периодически недоступен (TCP timeout), из-за чего `terraform plan` не может скачать чарт даже при живом кластере. У Traefik и чарт, и образ лежат в `ghcr.io`, который из кластера доступен.

Контроллер ставится в **двух репликах** с жёстким `topologySpreadConstraints` по зоне (`DoNotSchedule`, `maxSkew: 1`). С одной репликой отказ её зоны роняет весь внешний доступ к Sentry и Grafana: на тесте отказа зоны (§11) адрес не отвечал ~80 с, пока под не переехал на живой узел. PDB (`minAvailable: 1`) не даёт вытеснить обе реплики при `drain`.

```bash
kubectl create namespace vmks
helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --version 0.99.1 \
  -n vmks \
  -f vmks-values.yaml \
  --wait --timeout=15m
```

> `vmks-values.yaml` генерируется Terraform из шаблона `vmks-values.yaml.tftpl` (IP подставляется автоматически). Перед запуском `helm` выполните `terraform apply` — файл появится в корне репозитория.

**Пароль Grafana.**

```bash
kubectl -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d && echo
```

Логин по умолчанию — `admin` (его можно прочитать из ключа `admin-user` того же Secret).

Веб-интерфейс Grafana доступен по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik (получите IP командой `terraform output -raw ingress_public_ip`):

```bash
echo "http://grafana.$(terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

### 4. KEDA (автоскейлинг по Kafka lag)

Для автоскейлинга консьюмеров Sentry по накоплению сообщений в Kafka-очередях установите [KEDA](https://keda.sh/) в отдельный namespace.

```bash
helm repo add kedacore https://kedacore.github.io/charts
helm repo update
kubectl create namespace keda
helm upgrade --install keda kedacore/keda \
  --version 2.21.1 \
  -n keda \
  --wait --timeout=10m
```

Проверка:

```bash
kubectl -n keda get pods
kubectl get crd | grep "keda.sh"
```

Манифест с `ScaledObject` лежит в [k8s/keda-ingest-consumer-events.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/keda-ingest-consumer-events.yaml): скейлит `sentry-ingest-consumer-events` по `kafka_consumergroup_lag` группы `ingest-consumer` на топике `ingest-events` (метрику отдаёт Kafka Exporter Strimzi, читается из VMSingle) и по CPU. Для snuba-консьюмеров есть отдельный [k8s/keda-snuba-consumers.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/keda-snuba-consumers.yaml) — скейлит группы `snuba-consumers` и `transactions_group` по лагу. Третий манифест, [k8s/keda-taskworker.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/keda-taskworker.yaml), поднимает пул `sentry-taskworker-ingest` по лагу топика `taskworker-ingest`. Применяются после установки Sentry (§6) и мониторинга (§3, §7.1):

```bash
kubectl apply -f k8s/keda-ingest-consumer-events.yaml
kubectl apply -f k8s/keda-snuba-consumers.yaml
kubectl apply -f k8s/keda-taskworker.yaml
kubectl -n sentry get scaledobject
kubectl -n sentry get hpa keda-hpa-ingest-consumer-events
```

### 4.2. S3 filestore (Yandex Object Storage)

Для хранения артефактов (debug-символы, source maps, blob-ы загрузок) в `values_sentry.yaml` должен быть указан S3-бэкенд:

```yaml
filestore:
  backend: s3
```

По умолчанию чарт Sentry хранит артефакты на локальной ФС (`/var/lib/sentry/files`) с PVC в режиме **RWO** (ReadWriteOnce). RWO-том доступен только одному поду (обычно `sentry-web`); taskworker-ы при сборке (`assemble`) debug-файлов не находят blob-ы → `FileNotFoundError` / `internal server error` в UI. S3-бэкенд доступен всем подам одновременно и решает эту проблему.

### 4.2.1. S3 nodestore (Yandex Object Storage)

Nodestore — это сырые события, которые Sentry читает при открытии issue. До переезда в S3 он лежал в Elasticsearch (`backup/`), теперь — в отдельном бакете Object Storage.

Terraform (`s3.tf`) создаёт:

- сервисный аккаунт `sa-s3-nodestore` с `storage.editor` и статическим ключом;
- бакет `sentry-nodestore-<folder-id>`;
- lifecycle-правило `expire-nodestore` на префикс `nodestore/` со сроком `var.sentry_cleanup_days + 1`.

В `values_sentry.yaml` чарт 37 рендерит бэкенд из блока `nodestore`:

```yaml
nodestore:
  backend: s3
  installViaInitContainer: true
  s3:
    bucketName: sentry-nodestore-<folder-id>
    bucketPath: nodestore
    endpointUrl: https://storage.yandexcloud.net
    regionName: ru-central1
    compression: "True"
```

`installViaInitContainer` ставит `getsentry/sentry-nodestore-s3` в поды при старте. Это официальный код Sentry (тот же пакет, что в `getsentry/self-hosted`), но без коммерческой поддержки: README плагина прямо это оговаривает. Пакет ставится из ветки `main`, поэтому после пересборки пода версия может измениться. Для продакшена надёжнее `installViaInitContainer: false` и свой образ Sentry с пином на commit/тег: init-контейнер тянет пакет с GitHub при каждом старте пода.

`object_sharding` чарт через values не передаёт. Он включён в `config.sentryConfPy`: плагин раскладывает ключи как `nodestore/<id[:2]>/<id[2:6]>/<id[6:]>`. Без шардинга 100M+ объектов оказываются в плоском пространстве имён — листинг бакета и консоль становятся нерабочими, а поменять раскладку можно только перезаписью всех объектов.

**Удаление по возрасту делает lifecycle, а не Sentry.** У плагина `cleanup()` — no-op, пока не включён `delete_through`; `delete_through` чистит PostgreSQL, а не бакет. Поэтому срок хранения задаётся правилом бакета. Оно на день длиннее `sentry.cleanup.days`: Sentry успевает удалить строки событий из PostgreSQL, и детали ещё существующих событий не начинают отдавать 500. Lifecycle применяется асинхронно (в течение суток), фактический ретеншн — `days + 1…2`.

`SENTRY_NODESTORE = "sentry_nodestore_s3.S3PassthroughDjangoNodeStorage"` пишется в `sentry.conf.py`; проверить после установки:

```bash
kubectl -n sentry get configmap sentry-sentry -o jsonpath='{.data.sentry\.conf\.py}' | grep -A5 SENTRY_NODESTORE
```

**Cleanup.** Отдельный CronJob чарта (`sentry.cleanup`) чистит PostgreSQL, файлы и nodestore. В шаблоне подняты `activeDeadlineSeconds: 7200`, `concurrencyPolicy: Forbid` и `days` = `var.sentry_cleanup_days`: с дефолтными 100 секундами job убивается по `DeadlineExceeded` ещё до полезной работы.

**Миграции из Elasticsearch нет.** `read_through`/`write_through` у плагина работают только с Django/PostgreSQL, а не с ES. После переключения старые события остаются в ES и Sentry их не увидит. Варианты: держать ES read-only на время ретеншена рядом с S3, сделать разовый backfill stored-поля `data` из ES в бакет или принять потерю доступа к старым событиям.




### 4.3. Kafka на Strimzi

Yandex Managed Kafka больше не используется: Kafka живёт в том же кластере через [Strimzi](https://strimzi.io/). Манифесты — в [k8s/strimzi/](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/tree/main/k8s/strimzi):

| Файл | Что создаёт |
|------|-------------|
| `kafka.yaml` | `KafkaNodePool` controller (3 реплики, 10 GiB) и broker (3 реплики, 100 GiB), `Kafka` в режиме KRaft: listener `sasl:9092` (SASL_PLAINTEXT + SCRAM-SHA-512), `replication.factor=3`, `min.insync.replicas=2`, ограниченное хранение (`log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию), Kafka Exporter |
| `kafka-user.yaml` | `KafkaUser` `sentry` (SCRAM-SHA-512, ACL на все топики/группы) |
| `kafka-pdb.yaml` | PodDisruptionBudget `minAvailable: 2` для брокеров и контроллеров |
| `kafka-metrics-configmap.yaml` | Конфиг JMX Prometheus Exporter для брокеров |
| `vmscrape-kafka.yaml` | VMPodScrape: JMX-метрики брокеров/контроллеров, Kafka Exporter, метрики оператора |

1. Установите оператор (namespace `strimzi`):

```bash
helm repo add strimzi https://strimzi.io/charts/
helm repo update
kubectl create namespace strimzi
helm upgrade --install strimzi-cluster-operator strimzi/strimzi-kafka-operator \
  --version 1.3.1 \
  -n strimzi \
  --set watchAnyNamespace=true \
  --wait --timeout=10m
```

2. Создайте namespace и примените манифесты:

```bash
kubectl create namespace kafka
kubectl apply -f k8s/strimzi/kafka-metrics-configmap.yaml
kubectl apply -f k8s/strimzi/kafka.yaml
kubectl apply -f k8s/strimzi/kafka-user.yaml
kubectl apply -f k8s/strimzi/kafka-pdb.yaml
```

3. Дождитесь готовности кластера:

```bash
kubectl -n kafka get kafka kafka-cluster -w
kubectl -n kafka get pods
```

В колонке `READY` должно быть `True`, `METADATA STATE` — `KRaft`. Тома Kafka создаются в `yc-network-ssd`.

> **Хранение в Kafka ограничено.** Топики не хранятся неделю (дефолт Kafka): в `kafka.yaml` заданы `log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию и сегмент 128 MiB. Kafka — транзитный буфер перед ClickHouse, а демо-клиенты шлют события круглосуточно: без этих лимитов тома брокеров переполнялись за ~17 часов, брокеры падали с `No space left on device`, и вместе с ними ложился весь ingest Sentry.

4. Метрики Kafka в VictoriaMetrics (после §3):

```bash
kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml
kubectl -n vmks get vmpodscrape
```

### 5. Kafka credentials (Secret для внешнего Kafka)

Чарт Sentry ожидает Secret `kafka-credentials` в namespace `sentry`: в `values_sentry.yaml` задано `externalKafka.sasl.existingSecret: "kafka-credentials"`. Secret должен существовать **до** `helm upgrade --install sentry`, иначе Job `sentry-kafka-provisioning` упадёт с `secret "kafka-credentials" not found`.

Пароль генерирует User Operator Strimzi и кладёт в Secret `kafka/sentry` (ключ `password`). Ключа `username` в этом Secret нет начиная со Strimzi 1.x — имя пользователя совпадает с именем `KafkaUser` (`sentry`). Соберите Secret в namespace `sentry` с ключами, которых ждёт `externalKafka.sasl.existingSecretKeys`:

```bash
kubectl create namespace sentry
kafka_password=$(kubectl -n kafka get secret sentry -o jsonpath='{.data.password}' | base64 -d)
kubectl -n sentry create secret generic kafka-credentials \
  --from-literal=mechanism='SCRAM-SHA-512' \
  --from-literal=username='sentry' \
  --from-literal=password="${kafka_password}"
```

Ключи Secret соответствуют секции `externalKafka.sasl.existingSecretKeys` в values:
- `mechanism` — механизм SASL (`SCRAM-SHA-512`)
- `username` — имя пользователя Kafka (`sentry`)
- `password` — пароль Kafka

Bootstrap-адрес, который Sentry получает из `values_sentry.yaml`: `kafka-cluster-kafka-bootstrap.kafka.svc.cluster.local:9092`.

### 5.1. PostgreSQL credentials (Secret для Managed PostgreSQL)

```bash
kubectl create namespace sentry
kubectl apply -f k8s/managed-pg-credentials.yaml
```

### 5.2. Redis credentials (Secret для Managed Valkey)

Redis — внешний Yandex Managed Valkey (`redis-managed.tf`), сабчарт Redis в кластере выключен. Чарт читает пароль из Secret `managed-redis-credentials`, ключ `redis-password` (`externalRedis.existingSecretKey` в values). Файл Secret генерирует Terraform:

```bash
kubectl apply -f k8s/managed-redis-credentials.yaml
```

Секрет нужен **до** `helm upgrade --install sentry`, иначе поды упадут на отсутствующем Secret.

### 6. Установка Sentry

**Порядок зависимостей.** Redis — внешний Yandex Managed Valkey (`externalRedis`, §5.2), PostgreSQL — внешний Yandex Managed PostgreSQL (`externalPostgresql`), а **ClickHouse работает в k8s через clickhouse-operator** (namespace `clickhouse`, `externalClickhouse` в [values_sentry.yaml.tpl](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/values_sentry.yaml.tpl)). Kafka по умолчанию внешняя по отношению к чарту — это Strimzi в namespace `kafka` (§4.3); встроенный Kafka включается переменной `sentry_incluster_kafka_enabled`. Сначала выполните **§0** (ClickHouse Operator + Keeper + ClickHouseInstallation), **§2–§3** (Prometheus CRD + VictoriaMetrics), **§4** (KEDA), **§4.3** (Strimzi Kafka), **§5** (Kafka credentials из Secret'а User Operator'а), **§5.1** (PostgreSQL credentials), **§5.2** (Redis credentials), затем команду ниже.

Установка с `values_sentry.yaml` (генерируется из [values_sentry.yaml.tpl](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/values_sentry.yaml.tpl) через `terraform apply`): в файле заданы параметры ClickHouse из k8s-сервиса.

```bash
kubectl create namespace sentry
helm repo add sentry https://sentry-kubernetes.github.io/charts
helm repo update
helm upgrade --install sentry sentry/sentry --version 37.0.0 -n sentry \
  -f values_sentry.yaml --timeout=7200s --create-namespace
```

**Устанавливается долго:** первый `helm upgrade --install` часто занимает 20–40 минут.

После установки зайдите в Sentry в браузере по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik (получите IP командой `terraform output -raw ingress_public_ip`):

```bash
echo "http://sentry.$(terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

**Relay** и **taskbroker** отдельно не настраиваются.

#### Обновление чарта до 37.0.0

В 37.0.0 два ломающих изменения:

- **Redis переехал с `bitnamilegacy/redis` на официальный образ** `docker.io/redis` ([PR #2336](https://github.com/sentry-kubernetes/charts/pull/2336)). Если Redis остаётся в кластере (`redis_enabled = true`), сабчарт `bitnamicharts/redis` 17.11.3 продолжает работать: старт-скрипты, `redis.conf` и health-пробы чарт рендерит сам, поэтому каталог данных (`/data`), формат AOF и PVC не меняются. После обновления master поднимается на существующем AOF без потери буфера.
- **Удалён `sentry.taskBroker.hooks.skipMigrateJob`** — замены-алиаса нет, вместо него `hooks.taskbrokerMigrate.enabled=false`. На стенде этот ключ не задан, менять values не пришлось.

Остальные манифесты не изменились: `helm template` для 36.2.0 и 37.0.0 с values на момент обновления отличается только версией чарта в лейблах и образом Redis.

```bash
helm upgrade --install sentry sentry/sentry --version 37.0.0 -n sentry \
  -f values_sentry.yaml --timeout=3600s --wait
```

После обновления проверьте, что все поды `Running`, а события доходят: `sentry-taskbroker-*` перезапускаются на новом образе. Если Redis ещё в кластере (`redis_enabled = true`), его master `sentry-sentry-redis-master-0` поднимается на существующем PVC; на Managed Valkey подов Redis в кластере нет.

#### Обновление чарта до 36.2.0

В 36.2.0 у каждого postgres-брокера taskbroker может быть своя база: ключ `sentry.taskBroker.brokers[].store.postgres` перекрывает общие настройки из `sentry.taskBroker.store.postgres`. Hook миграций теперь рендерит Job и ConfigMap на каждую базу — `sentry-taskbroker-migrate-<broker>` вместо одного `sentry-taskbroker-migrate` ([PR #2333](https://github.com/sentry-kubernetes/charts/pull/2333)).

На стенде taskbroker работает на SQLite: в `sentry.taskBroker` заданы только ресурсы, postgres-брокеров нет. Поэтому обновление на 36.2.0 не меняет манифесты, кроме версии чарта и сабчарта memcached (0.14.11 → 0.14.14).

Перевести taskbroker на PostgreSQL в текущей конфигурации нельзя: чарт требует прямое подключение к primary и не допускает PgBouncer в transaction-режиме, а Managed PostgreSQL отдаёт подключения через порт 6432 с `pooling_mode = "TRANSACTION"` ([postgresql-managed.tf](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/postgresql-managed.tf)). Для перехода понадобится прямой доступ к primary и поднятый `max_connections`: каждая реплика открывает 128 соединений, migrate Job — ещё 64.

#### Автоскейлинг ingest-consumer-events (KEDA ScaledObject)

После установки Sentry, KEDA (§4) и скрейпов Kafka (§7.1) примените манифест [k8s/keda-ingest-consumer-events.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/keda-ingest-consumer-events.yaml) — `ScaledObject` для `sentry-ingest-consumer-events` с триггером по Kafka lag:

```bash
kubectl apply -f k8s/keda-ingest-consumer-events.yaml
```

- **minReplicaCount:** 1, **maxReplicaCount:** 24 (48 партиций ÷ 2 процесса на под)
- **Триггер Kafka:** `kafka_consumergroup_lag{consumergroup="ingest-consumer", topic="ingest-events"}` — метрику отдаёт Kafka Exporter Strimzi, читается из VMSingle (§7.1). Порог `5000`, activation-порог `500`
- **Второй триггер:** CPU, 80% utilization
- **pollingInterval:** 30 сек, **cooldownPeriod:** 300 сек

Snuba-консьюмеры (`snuba-consumers` и `transactions_group`) скейлятся по лагу отдельным манифестом — после scrub-задач они следующие в конвейере и упираются в ClickHouse:

```bash
kubectl apply -f k8s/keda-snuba-consumers.yaml
```

Пул `sentry-taskworker-ingest` — последнее звено перед nodestore — скейлится третьим манифестом по лагу топика `taskworker-ingest`:

```bash
kubectl apply -f k8s/keda-taskworker.yaml
```

- **scaleTargetRef:** `sentry-taskworker-ingest`, **minReplicaCount:** 1, **maxReplicaCount:** 30
- **Триггер Kafka:** `kafka_consumergroup_lag{consumergroup="taskworker-ingest", topic="taskworker-ingest"}`, порог `5000` (столько событий бэклога на под), activation-порог `500`
- **Второй триггер:** CPU, 80% utilization
- В `values_sentry.yaml.tpl` у этого пула выключен HPA чарта (`taskWorker.workers[ingest].autoscaling.enabled: false`): HPA и KEDA на одном Deployment перетягивают `replicas`

Ключевой момент: воркер не читает Kafka сам, задачи ему отдаёт `sentry-taskbroker-ingest` по gRPC, поэтому партиции топика здесь ни при чём — параллелизм задаётся числом подов. Если лаг растёт, а поды не появляются, смотрите троттлинг брокера: `container_cpu_cfs_throttled_periods_total` на `sentry-taskbroker-ingest`.

Проверка:

```bash
kubectl -n sentry get scaledobject ingest-consumer-events
kubectl -n sentry get hpa keda-hpa-ingest-consumer-events
kubectl -n sentry get scaledobject taskworker-ingest
kubectl -n sentry get hpa keda-hpa-taskworker-ingest
```

> Триггер по группе `taskworker-ingest` в ScaledObject для ingest-consumer не ставится: это следующее звено конвейера. С Sentry 36 топик читает `sentry-taskbroker-ingest` (consumer group `taskworker-ingest`), а воркерам задачи уходят по gRPC, поэтому по этой группе скейлится отдельный ScaledObject — [k8s/keda-taskworker.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/keda-taskworker.yaml) (§4).

### 7. Мониторинг Sentry (Prometheus exporter)

После установки Sentry (**§6**) и VictoriaMetrics K8s Stack (**§3**) поднимите [sentry-prometheus-exporter](https://github.com/italux/sentry-prometheus-exporter) ([манифест](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/sentry-prometheus-exporter.yaml)): метрики на порту **9790**, путь `/metrics/`.

> Токен можно выпустить и без UI — прямо в базе Sentry через `sentry shell` (так же делает [scripts/deploy-demo.sh](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/scripts/deploy-demo.sh)); UI-шаг ниже нужен, если хочется видеть интеграцию в списке.
>
> ```bash
> kubectl -n sentry exec deploy/sentry-web -- sentry shell -c "
> from sentry.models import User, ApiToken
> u = User.objects.filter(is_superuser=True).order_by('id').first()
> t = ApiToken.objects.create(user=u, name='prometheus-exporter',
>     scope_list=['org:read','project:read','project:releases','event:read','member:read'])
> print('TOKEN=' + t.token)
> "
> ```

1. Либо выпустите токен в UI Sentry: **Settings → Developer Settings → Custom Integrations → Create New Integration** (тип **Internal Integration**). В **Permissions** задайте **Read** для Organization, Project, Issue & Event; для Release выберите **Admin** (только так токен получит `project:releases`). Скопируйте токен после сохранения. Подробнее: [Internal Integration](https://docs.sentry.io/product/integrations/integration-platform/internal-integration/), [как создать auth token](https://docs.sentry.io/api/guides/create-auth-token/).

2. Создайте Secret и примените манифесты:

```bash
kubectl -n sentry create secret generic sentry-auth-token --from-literal=token='SENTRY_AUTH_TOKEN'
kubectl apply -f k8s/sentry-prometheus-exporter.yaml
kubectl apply -f k8s/vmscrape-sentry-prometheus-exporter.yaml
```

> **Скоупы экспортёра — только чтение, и демо-скрипту они не подходят.** [scripts/deploy-demo.sh](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/scripts/deploy-demo.sh) (§9) создаёт проекты и DSN, ему нужны `org:write` и `project:write`. Скрипт проверяет `access` токена и, если прав на запись нет, выпускает отдельный токен в Secret `sentry-demo-token`; `sentry-auth-token` остаётся read-only для экспортёра.

3. Импортируйте дашборд [dashboard/sentry-issues-events-overview.json](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/dashboard/sentry-issues-events-overview.json) в Grafana (`Dashboards → New → Import`).

4. Проверьте, что exporter работает корректно:

```bash
# 1. Под Running, без рестартов
kubectl -n sentry get pods -l app=sentry-prometheus-exporter

# 2. Нет ошибок DNS в логах (должны быть "projects loaded from API: N")
kubectl -n sentry logs -l app=sentry-prometheus-exporter --tail=20

# 3. VMServiceScrape в статусе operational
kubectl -n vmks get vmservicescrape sentry-prometheus-exporter

# 4. Метрики доступны (первый запрос идёт в API Sentry: секунды на нескольких
#    проектах, минуты — если проектов десятки, см. примечание ниже)
kubectl -n sentry port-forward svc/sentry-prometheus-exporter 9790:9790 &
curl -s --max-time 90 http://localhost:9790/metrics/ | grep -E 'sentry_open_issue_events|sentry_events_total|sentry_issues_bucket'
kill %1

# 5. Метрики видны в VMSingle
LB_IP=$(terraform output -raw ingress_public_ip)
curl -s "http://vmsingle.${LB_IP}.sslip.io/api/v1/query?query=sentry_open_issue_events" | python3 -m json.tool
```

> **Стоимость сбора метрик растёт с числом проектов.** Экспортёр делает по
> запросу в API Sentry на каждый проект, окружение и окно issue (1h, 24h, 14d),
> плюс отдельный запрос `current-release` на **каждый** открытый issue. На
> стенде после нагрузочного теста (`perf-1`…`perf-N`, по 100 открытых issue на
> проект) сбор занимает минуты: экспортёр упирается в `scrapeTimeout` (120s) и
> Grafana показывает `No data`, а при старом лимите памяти 256Mi —
> перезапускается с `OOMKilled`.
>
> Лечится ограничением списка проектов через ConfigMap (ключ необязательный:
> без ConfigMap экспортёр обходит все проекты организации):
>
> ```bash
> kubectl -n sentry create configmap sentry-exporter-config \
>   --from-literal=projects='demo-python,demo-nodejs' \
>   --dry-run=client -o yaml | kubectl apply -f -
> kubectl -n sentry rollout restart deploy/sentry-prometheus-exporter
> ```
>
> В манифесте уже подняты лимиты (1 vCPU / 1Gi), а gunicorn запускается одним
> воркером с одним потоком (`--workers 1 --threads 1 --timeout 900`): каждый
> воркер собирает метрики сам, и несколько воркеров означают несколько
> параллельных обходов API.

### 7.1. Мониторинг Strimzi Kafka в Grafana

Метрики Kafka снимаются прямо с подов Strimzi, без Yandex Monitoring:

- **JMX Prometheus Exporter** (`:9404`, конфиг [k8s/strimzi/kafka-metrics-configmap.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/strimzi/kafka-metrics-configmap.yaml)) — брокеры и контроллеры;
- **Kafka Exporter** (`:9404`, `kafkaExporter` в [k8s/strimzi/kafka.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/strimzi/kafka.yaml)) — лаг и offsets консьюмер-групп;
- **Cluster Operator** — состояние кластера.

Скрейпы описаны в [k8s/strimzi/vmscrape-kafka.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/strimzi/vmscrape-kafka.yaml). Снимаем по подам (`VMPodScrape`), а не по сервисам: JMX-порт `9404` есть у подов, но сервис `*-brokers` его не публикует.

1. Примените скрейпы (namespace `vmks`, где работает VMAgent):

```bash
kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml
kubectl -n vmks get vmpodscrape
```

2. Проверьте, что метрики доходят:

```bash
curl -s "http://vmsingle-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8428/api/v1/query?query=kafka_consumergroup_lag" | jq '.data.result | length'
```

Ожидаемые метрики: `kafka_server_*` (JMX), `kafka_consumergroup_lag` и `kafka_topic_partition_current_offset` (Kafka Exporter), `strimzi_*` (оператор).

3. Дашборд для Managed Kafka из Yandex Monitoring больше не нужен и удалён. Для лага достаточно запроса `sum by (consumergroup) (kafka_consumergroup_lag)` в Grafana; готовый дашборд Sentry — `dashboard/sentry-issues-events-overview.json`.

> Сервисный аккаунт `monitoring-viewer-sa` и API-ключ остались в Terraform ([monitoring.tf](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/monitoring.tf), [docs/yc-monitoring-auth.md](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/docs/yc-monitoring-auth.md)) — их можно переиспользовать для метрик других managed-сервисов Yandex Cloud.

### 7.2. Мониторинг ClickHouse Operator в Grafana

После установки clickhouse-operator (**§0.1**) и VictoriaMetrics K8s Stack (**§3**) подключите scrape метрик operator'а.

Operator expose-ит Prometheus-метрики на порту **8888**. Манифест [k8s/vmscrape-clickhouse-operator.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/vmscrape-clickhouse-operator.yaml) создаёт `VMServiceScrape` в namespace `vmks` (где работает `VMAgent` из §3).

```bash
kubectl apply -f k8s/vmscrape-clickhouse-operator.yaml
```

Проверка:

```bash
kubectl -n vmks get vmservicescrape clickhouse-operator
```

Импортируйте дашборд ClickHouse Operator в Grafana (`Dashboards -> New -> Import`, загрузите JSON-файл, datasource — Prometheus/VictoriaMetrics). JSON-файл дашборда: [Altinity_ClickHouse_Operator_dashboard.json](https://github.com/Altinity/clickhouse-operator/blob/main/grafana-dashboard/Altinity_ClickHouse_Operator_dashboard.json) — показывает состояние оператора: количество CR, reconcile latency, количество managed ClickHouseInstallation.

### 7.3. Метрики самого ClickHouse

Встроенный Prometheus-endpoint ClickHouse включён в `k8s/clickhouse/clickhouse-installation.yaml` (`spec.configuration.settings`, порт **9363**). Отдельный Service [k8s/clickhouse-prometheus-service.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/clickhouse-prometheus-service.yaml) публикует этот порт: оператор Altinity не добавляет 9363 в свои headless-сервисы, а `VMServiceScrape` ищет порт по имени.

```bash
kubectl apply -f k8s/clickhouse-prometheus-service.yaml
kubectl apply -f k8s/vmscrape-clickhouse-server.yaml
```

Проверка — в VictoriaMetrics должны появиться метрики со всех трёх реплик:

```bash
curl -s "http://vmsingle.${LB_IP}.sslip.io/api/v1/label/__name__/values" \
  | python3 -c 'import json,sys; print([n for n in json.load(sys.stdin)["data"] if n.startswith("ClickHouse")][:5])'
```

### 8. Доступ к Sentry

Sentry доступен через [Traefik](https://traefik.io/) по адресу, сформированному через sslip.io из публичного IP балансировщика. Получите IP и сформируйте URL:

```bash
LB_IP=$(terraform output -raw ingress_public_ip)
echo "http://sentry.${LB_IP}.sslip.io"
```

> Sentry публикуется не стандартным `Ingress`, а `IngressRoute` (`traefikIngressRoute.enabled` в `values_sentry.yaml`): ingest (`/api/<project>/…`, `/api/store`, `/api/0/relays`) должен уходить в `relay`, остальное — в `web`, а в `Ingress` регэкспы не выразить. Grafana и VMSingle остаются обычными `Ingress` с классом `traefik`.

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Собственная DNS-зона не нужна: имя `sentry.<IP>.sslip.io` автоматически резолвится в IP балансировщика Traefik.

Убедитесь, что `LoadBalancer` Traefik получил внешний IP, совпадающий с `terraform output -raw ingress_public_ip`:

```bash
kubectl -n traefik get svc traefik
```

### 9. Демо-клиенты Sentry

Два HTTP-сервиса (Python / FastAPI и Node.js / Express) с одинаковыми маршрутами для проверки self-hosted Sentry: исключения, сообщения, транзакции, breadcrumbs, контекст.

> 📋 Полная сводка возможностей Sentry и их реализации в проекте — в [docs/sentry-capabilities.md](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/docs/sentry-capabilities.md). Там же — рекомендуемый порядок внедрения новых фич.

#### Маршруты


| Путь                          | Описание                                                        |
| ----------------------------- | --------------------------------------------------------------- |
| `GET /health`                 | Проверка готовности (без DSN)                                   |
| `GET /demo/exception`         | Необработанное исключение                                       |
| `GET /demo/capture-exception` | Необработанное исключение (другой текст, как `/demo/exception`) |
| `GET /demo/message`           | `capture_message` (info + warning)                              |
| `GET /demo/transaction`       | Spans / performance                                             |
| `GET /demo/breadcrumb`        | Breadcrumb, затем ошибка                                        |
| `GET /demo/context`           | Теги, user, context + message                                   |


Без `SENTRY_DSN` маршруты `/demo/*` отвечают **503**; `/health` всегда **200**.

#### DSN

DSN создаётся автоматически: `scripts/deploy-demo.sh` заводит проекты `demo-python` и `demo-node` в Sentry, выпускает для них ключи и кладёт DSN в Secret'ы `sentry-dsn-python` (namespace `demo-python`) и `sentry-dsn-node` (namespace `demo-nodejs`). Образы демо-клиентов уже собраны в ghcr.io (`.github/workflows/docker.yml`), публичных registry-креденшелов не требуется.

Если нужно указать свои проекты вручную: **Settings → Client Keys**, DSN должен указывать на **доступный из кластера** хост Sentry.

#### Запуск в Kubernetes

Одна команда из корня репозитория:

```bash
./scripts/deploy-demo.sh
```

Скрипт берёт `SENTRY_URL` из `terraform output -raw sentry_url`, находит или создаёт API-токен Sentry (Secret `sentry/sentry-demo-token`), создаёт проекты и DSN, применяет Deployment и Service демо-клиентов, ждёт rollout и проверяет, что issues появились.

Переменные: `SENTRY_URL`, `SENTRY_ORG` (по умолчанию `sentry`), `SENTRY_TEAM` (`sentry`), `DEMO_NAMESPACE_PYTHON`, `DEMO_NAMESPACE_NODE`.

Ручной вариант (если нужно только обновить DSN):

```bash
SENTRY_HOST="sentry.$(terraform output -raw ingress_public_ip).sslip.io"
kubectl apply -f demo/demo-nodejs/namespace.yaml -f demo/demo-python/namespace.yaml
kubectl create secret generic sentry-dsn-node -n demo-nodejs \
  --from-literal=dsn="http://YOUR_SENTRY_DSN_NODE@${SENTRY_HOST}/PROJECT_ID"
kubectl create secret generic sentry-dsn-python -n demo-python \
  --from-literal=dsn="http://YOUR_SENTRY_DSN_PYTHON@${SENTRY_HOST}/PROJECT_ID"
kubectl apply -f demo/demo-nodejs/deployment-node.yaml -f demo/demo-nodejs/service.yaml
kubectl apply -f demo/demo-python/deployment-python.yaml -f demo/demo-python/service.yaml
```

Переменная `DEMO_AUTO_EXCEPTION_INTERVAL_SEC` в манифестах demo (и при локальном запуске) задаёт интервал автоматической отправки исключений в Sentry; `0` отключает. По умолчанию 5 реплик × 1 событие в секунду на клиент — это готовый поток для проверки KEDA и ingest. Откройте проект в Sentry и убедитесь, что появились issues и (при включённом performance) транзакции.

### 10. Chaos Mesh (Fault Injection для тестирования устойчивости)

[Chaos Mesh](https://chaos-mesh.org/) — платформа для fault injection в Kubernetes, позволяет тестировать устойчивость Sentry к сбоям: убивать поды, задерживать/терять сетевые пакеты, нагружать CPU/память, сбои дисков и т.д.

**Установка:**

# Версия чарта Chaos Mesh
```bash
helm repo add chaos-mesh https://charts.chaos-mesh.org
helm repo update
kubectl create namespace chaos-mesh
helm upgrade --install chaos-mesh chaos-mesh/chaos-mesh \
  --version 2.8.9 \
  -n chaos-mesh \
  --set chaosDaemon.runtime=containerd \
  --set chaosDaemon.socketPath=/run/containerd/containerd.sock \
  --set dashboard.securityMode=false \
  --wait --timeout=10m
```

Проверка:

```bash
kubectl -n chaos-mesh get pods
```

**Портал Chaos Mesh (Dashboard):**

```bash
kubectl -n chaos-mesh port-forward svc/chaos-dashboard 2333:2333 &
# Откройте http://localhost:2333
```

**Примеры экспериментов:**

- [k8s/chaos/kill-sentry-web.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-web.yaml) — убийство пода `sentry-web` каждые 5 минут (`Schedule` + `PodChaos`)
- [k8s/chaos/delay-clickhouse.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/delay-clickhouse.yaml) — задержка сети 200ms из namespace `sentry` в ClickHouse на 5 минут (`NetworkChaos`)
- [k8s/chaos/kill-kafka-broker.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/kill-kafka-broker.yaml) — убийство одного брокера Strimzi каждые 10 минут (`Schedule` + `PodChaos`); кластер держит `replication.factor=3`, `min.insync.replicas=2` и PDB `minAvailable: 2`, потери данных нет
- [k8s/chaos/kill-redis-master.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/kill-redis-master.yaml) — убийство master Redis каждые 10 минут (`Schedule` + `PodChaos`); сценарий для in-cluster Redis (`redis_enabled = true`), на Managed Valkey подов Redis в кластере нет
- [k8s/chaos/kill-sentry-relay.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-relay.yaml) — убийство одного пода `sentry-relay` каждые 5 минут (`Schedule` + `PodChaos`); relay — точка приёма событий от SDK
- [k8s/chaos/partition-sentry-postgres.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/partition-sentry-postgres.yaml) — разрыв сети из namespace `sentry` к хостам Managed PostgreSQL на 5 минут (`NetworkChaos` + `externalTargets`); хосты уникальны для стенда, их надо заменить
- [k8s/chaos/stress-snuba-api.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/chaos/stress-snuba-api.yaml) — CPU-нагрузка 80 % на одном поде `snuba-api` 5 минут (`StressChaos`); под остаётся `Ready`, деградация только по времени ответа

> В Chaos Mesh 2.8 у `PodChaos` больше нет поля `spec.scheduler`: периодичность задаётся через `Schedule`, у `NetworkChaos` с `target` обязателен `spec.target.mode`.

Применение:

```bash
kubectl apply -f k8s/chaos/kill-sentry-web.yaml
kubectl apply -f k8s/chaos/delay-clickhouse.yaml
```

Остановка эксперимента:

```bash
kubectl -n chaos-mesh delete schedule kill-sentry-web
kubectl -n chaos-mesh delete networkchaos delay-clickhouse
```

**Что показали одиночные прогоны (02.12.2026).** Каждый эксперимент запускался один раз на 60–90 секунд, чтобы проверить, что он действительно срабатывает; потом удалялся.

| Эксперимент | Что видели |
|---|---|
| `PodChaos` kill Redis master (только in-cluster Redis) | Sentry отвечал `200` всё время, но relay ~70 секунд писал `failed to communicate with redis`. Под переехал на другой узел, а PVC (`ReadWriteOnce`) не мог отцепиться: `Multi-Attach error`, `AttachVolume.Attach succeeded` только через 50 с. События, которые в это окно лежали в буфере Redis, потеряны вместе с AOF-хвостом. На Managed Valkey подов Redis в кластере нет, эксперимент к текущему стенду не применяется. |
| `PodChaos` kill `sentry-relay` | Под убит, новый создан за ~20 секунд, Sentry и ingest не заметили: реплик relay несколько, трафик обслуживали остальные. |
| `NetworkChaos` partition к PostgreSQL | Во время 45-секундного разрыва первая проба дала `000`, следующая сразу `200`; в логах `sentry-web` и `snuba-api` ошибок соединения нет — переживают за счёт пула и ретраев. |
| `StressChaos` на `snuba-api` | Под упёрся в свой лимит: cgroup потреблял 0.50 ядра из `limits.cpu: 500m`, throttling 4.4 с из 10 с. Sentry отвечал `200`, ingest не встал. |

`TimeChaos` в набор не вошёл: на этом стенде он рапортует `AllInjected`, но часы внутри контейнера не сдвигаются (метки времени в логах `sentry-web` совпадают с хостом). Проверка с ним была бы ложноположительной — сначала надо разобраться с time-неймспейсами на узлах.

Проверять `kubectl -n chaos-mesh get podchaos,networkchaos,stresschaos,timechaos,schedule` после прогона: `Schedule` остаётся и стреляет снова, разовые объекты надо удалять.

### 11. Отказ зоны: тест устойчивости

Стенд занимает три зоны (`ru-central1-a`, `ru-central1-d`, `ru-central1-e`), по одной node group в каждой. Отказ зоны проверяется остановкой узла. Это не `drain`: поды не вытесняются, а теряют узел вместе с зоной. Сценарий разрушительный — запускайте его только на одноразовом стенде.

**Раскладка по зонам.** Чтобы потеря зоны не уносила кворум, поды разведены жёстким `topologySpreadConstraints` по `topology.kubernetes.io/zone` (`whenUnsatisfiable: DoNotSchedule`, `maxSkew: 1`):

| Компонент | Манифест | Что даёт 1/1/1 |
|---|---|---|
| ClickHouse | [k8s/clickhouse/clickhouse-installation.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/clickhouse/clickhouse-installation.yaml) | три реплики одного шарда в трёх зонах, потеря зоны оставляет две |
| ClickHouse Keeper | [k8s/clickhouse/clickhouse-keeper-installation.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/clickhouse/clickhouse-keeper-installation.yaml) | кворум 2 из 3 переживает потерю зоны, а не остаётся с одним голосом |
| Kafka (брокеры и контроллеры) | [k8s/strimzi/kafka.yaml](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/k8s/strimzi/kafka.yaml) | по одному брокеру и контроллеру на зону; `min.insync.replicas=2` продолжает выполняться |

Ограничение жёсткое намеренно: на мягком `ScheduleAnyway` планировщик может собрать две реплики в одной зоне, и тогда отказ именно этой зоны роняет кворум. Раскладка действует при планировании — уже запущенные поды не переезжают. Применение манифестов меняет StatefulSet, и операторы перекатывают поды по одному; после переката проверьте `kubectl get pods -o wide`, что поды действительно разложены по зонам.

**Как запускать.** Проверку выполняет [scripts/test-zone-failure.sh](https://github.com/patsevanton/sentry-v29-yc-k8s-elastic/blob/main/scripts/test-zone-failure.sh):

```bash
# интерактивно: покажет узел и спросит подтверждение
./scripts/test-zone-failure.sh --zone ru-central1-a

# без вопросов, для автоматизации
./scripts/test-zone-failure.sh --zone ru-central1-e --yes

# снять замер отказа и не ждать возврата узла
./scripts/test-zone-failure.sh --zone ru-central1-d --no-restore --yes
```

| Флаг | По умолчанию | Что задаёт |
|---|---|---|
| `--zone` | — (обязателен) | зона, узел которой останавливается |
| `--node` | единственный узел зоны | конкретный узел, если в зоне их несколько |
| `--wait-timeout` | `1800` | сколько секунд ждать восстановления |
| `--poll-interval` | `10` | шаг опроса состояния |
| `--no-restore` | выключен | не ждать возврата узла, выйти после замера отказа |
| `--artifacts-dir` | `artifacts` | куда писать отчёты |
| `--yes` | выключен | не спрашивать подтверждение |

Скрипт делает шесть шагов: проверяет раскладку 1/1/1 (и предупреждает, если поды собраны в одной зоне), снимает состояние компонентов, останавливает ВМ узла (`yc compute instance stop --id`), уводит мастер PostgreSQL и Valkey из отключаемой зоны, ждёт `NotReady` и замеряет недоступность Sentry по HTTP, число живых реплик ClickHouse, кворум Keeper и готовых брокеров Kafka, ждёт возврата узла (managed node group пересоздаёт ВМ; если она осталась `STOPPED`, скрипт запустит её сам), пишет отчёт.

Мастер managed-БД не падает вместе с узлом: хост базы — отдельная ВМ, и похостовой остановки в API нет. Поэтому скрипт после остановки узла принудительно переводит мастер в живую зону: `yc managed-postgresql cluster start-failover --host <реплика>` и `yc managed-redis cluster start-failover --failover-type switch-from-hostnames`. Если мастер уже вне отключаемой зоны, шаг пропускается.

Отчёт складывается в `artifacts/zone-failure-<время>/`:

- `report.md` — тайминги (когда узел стал `NotReady`, когда пропал и вернулся Sentry, когда поды зоны снова `Running`), состояние компонентов до и после;
- `report.json` — те же данные для сравнения прогонов;
- `snapshot.log` — сырые снимки раскладки, реплик ClickHouse, Kafka, PostgreSQL и Valkey.

**Что считать нормой.**

| Компонент | Что происходит при отказе зоны | Норма |
|---|---|---|
| ClickHouse (1 shard × 3 реплики) | под в отказавшей зоне пропадает, две живые реплики продолжают принимать запись и чтение | `system.clusters` показывает 2 живых хоста; в окне отказа возможны ошибки на переключении реплики, дальше запросы идут |
| ClickHouse Keeper | остаются два голоса из трёх | `SELECT count() FROM system.zookeeper WHERE path = '/'` отвечает |
| Kafka | в зоне теряются один брокер и один контроллер, остаются 2 + 2 | запись с `acks=all` не останавливается, `under-replicated partitions` больше нуля в окне отказа и возвращается к нулю после |
| Managed PostgreSQL | три хоста в A, D и E (мастер и две реплики); при потере зоны остаются два хоста, managed-сервис переводит мастера | Sentry переподключается через особый FQDN мастера `c-<id>.rw.mdb.yandexcloud.net`; скрипт дополнительно уводит мастера из отказавшей зоны, потому что хост базы — отдельная ВМ |
| Sentry | поды отказавшей зоны перезапускаются на живых узлах, `web` и `relay` масштабируются HPA | UI и ingest отвечают после возврата узла; в окне отказа возможны 5xx и таймауты, клиенты их ретраят |
| Redis | Yandex Managed Valkey: мастер и две реплики в A, D и E, failover переключает сервис, особый FQDN мастера не меняется | Sentry переподключается сам; при failover теряется неотданный буфер (persistence off), принятые события уже в Kafka |
| Traefik | две реплики контроллера в разных зонах (`DoNotSchedule`), балансировщик внешний | адрес Sentry резолвится и отвечает всё время, пока жива хотя бы одна зона с репликой |
| Наблюдаемость | метрики с отказавшей зоны пропадают | Grafana и VMSingle на живых узлах отвечают |

Провалом считаются: потеря кворума Keeper, остановка записи в Kafka, поды остановленного узла, оставшиеся `Pending` после `Ready` узла (кроме зонального PVC — он возвращается только со своей зоной), и Sentry, не восстановившийся за `--wait-timeout`. Восстановление подов считается по конкретному узлу, а не по зоне: часть подов после отказа переезжает в другую зону, и «подов в зоне стало как было» не выполняется уже никогда.

**Ограничения.**

- PVC ClickHouse, Keeper и Kafka зональные (`yc-network-ssd`). Под возвращается только в свою зону, поэтому до возврата узла он остаётся `Pending`. Это ожидаемое поведение, а не зависший rollout.
- Узлы preemptible, autoscale 1–3 в каждой зоне. После отказа свободной ёмкости в двух живых зонах меньше, и часть подов без PVC может остаться `Pending`, пока группа узлов не добавит узел.
- Поды Sentry (snuba, taskworker, ingest-consumer) не разведены по зонам: у чарта нет `topologySpreadConstraints`. Отказ зоны для них — это перезапуск на живых узлах, а не мгновенное переключение.
- Принудительный failover мастера PostgreSQL и Valkey — односторонний: после прогона мастер остаётся в живой зоне и обратно скрипт его не возвращает. Это осознанно: возвращать мастер в только что отказавшую зону незачем.
- Жёсткая раскладка применяется только при планировании и не двигает существующие поды. Если ClickHouse, Keeper или Kafka уже стоят не 1/1/1, их PVC привязаны к своим зонам, и после применения манифестов под, которому не хватило зоны, останется `Pending`. На чистой установке раскладка сразу даёт 1/1/1; на работающем стенде поды с зональными PVC нужно пересоздавать осознанно: реплика ClickHouse догоняет данные сама, а Keeper — только пока жив кворум двух других подов.
- Это тест потери зоны, а не планового обслуживания. Для `drain` проверяются PDB: у Kafka `minAvailable: 2`, у ClickHouse и Keeper PDB операторы не создают.

Ручной сценарий, если скрипт недоступен:

```bash
# раскладка и узел зоны
kubectl get nodes -L topology.kubernetes.io/zone
kubectl get node <node> -o jsonpath='{.spec.providerID}'   # yandex://<instance-id>

# отказ
yc compute instance stop --id <instance-id>
kubectl get nodes -w

# состояние во время отказа
kubectl -n clickhouse get pods -o wide
kubectl -n clickhouse exec <под> -c clickhouse -- \
  clickhouse-client --query "SELECT count() FROM system.clusters WHERE cluster='sentry-cluster' AND errors_count=0"
kubectl -n kafka get pods -o wide
kubectl -n kafka get kafka kafka-cluster -o jsonpath='{.status.conditions}'
yc managed-postgresql hosts list --cluster-name sentry-pg-managed
yc managed-postgresql cluster start-failover --cluster-name sentry-pg-managed --host <реплика>
yc managed-redis hosts list --cluster-name sentry-redis-managed
yc managed-redis cluster start-failover --cluster-name sentry-redis-managed \
  --failover-type switch-from-hostnames --hostnames <хост в отказавшей зоне>
curl -s -o /dev/null -w '%{http_code}\n' "$(terraform output -raw sentry_url)/"
```

**Замеры на стенде (02.12.2026, зона `ru-central1-e`).** Стенд 3 зоны A/D/E, K8s 1.35.1, Sentry 37.0.0. Остановлена ВМ `bg0eb2ck5lum417bvrv4` (узел `cl1lk296ndg7escd3f5j-erov`); в зоне на момент старта было 21 под.

| Событие | С, от остановки |
|---|---|
| ВМ остановлена | 65 |
| Узел `NotReady` | 65 |
| Sentry не отвечает | 65 |
| Реплик ClickHouse меньше 3 | — |
| Готовых брокеров Kafka меньше двух | — |
| Узел `Ready` снова | 147 |
| Sentry отвечает | 147 |
| Under-replicated partitions = 0 | 201 |
| Поды зоны `Running` | 733 |
| Полное восстановление | 779 |

| Показатель | До | После |
|---|---|---|
| Живых реплик ClickHouse | 3 | 3 |
| Кворум Keeper | ok | ok |
| Брокеров Kafka Ready | 3 | 3 |
| Контроллеров Kafka Ready | 3 | 3 |
| Under-replicated partitions | 0 | 0 |
| Подов зоны `Running` | 21 | 21 |
| Sentry HTTP | — | 302 |
| PostgreSQL | MASTER A + REPLICA D | MASTER A + REPLICA D |

Что показал прогон:

- **Кворум не терялся ни в одном компоненте.** Keeper отвечал на `system.zookeeper` всё время, Kafka на двух брокерах держала `min.insync.replicas=2` и вернула `under-replicated partitions` к нулю за 3 минуты, ClickHouse продолжал отдавать запросы с двух реплик. Реплика ClickHouse в зоне E перезапустилась (`RESTARTS 1`), но в таблицу это не попало: прогон шёл на старой версии счётчика, который смотрел `system.clusters.errors_count`, а он обновляется только после неудачных соединений. Скрипт теперь считает готовые поды ClickHouse и такую просадку увидит.
- **Внешний доступ пропал на ~80 с.** Причина — единственная реплика ingress-контроллера (тогда ещё `ingress-nginx`): контроллер жил именно в зоне E, и после остановки узла Sentry не отвечал, пока под не переехал на живой узел (балансировщик в это время отдавал ошибку или таймаут). Это не дефект Sentry и не потеря данных. Исправлено: `helm_release.traefik` ставит две реплики с жёстким разведением по зонам (`k8s.tf`). Потеря реплики проверена удалением пода (адрес отвечал `200` без перерыва) и остановкой узла с одной из реплик — см. контрольный прогон ниже.
- **Дольше всего возвращался под ClickHouse с зональным PVC (733 с).** Остальные поды зоны поднялись раньше; `730` из `779` секунд — это отсоединение и присоединение `yc-network-ssd` к пересозданному узлу, а не деградация Sentry.
- **Managed PostgreSQL не переключался:** в зоне E хостов нет, стенд это пережил без изменений в базе.
- **Узел вернула node group.** `restore_action` в отчёте — `none`: ВМ пересоздана managed node group (`auto repair`), вручную `yc compute instance start` не понадобился.

Отчёты этого прогона лежат в `artifacts/zone-failure-20261202T110357Z/` (каталог в `.gitignore`).

**Контрольный прогон после исправления (02.12.2026, зона `ru-central1-d`).** Остановлен узел `cl11j66f8cnm3s0k6nq9-okol`, на котором стояла одна из двух реплик ingress-контроллера (тогда ещё `ingress-nginx`).

| Событие | С, от остановки |
|---|---|
| ВМ остановлена | 51 |
| Узел `NotReady` | 51 |
| Узел `Ready` снова | 142 |
| Under-replicated partitions = 0 | 51 |
| Поды остановленного узла снова `Running` | 51 |
| Полное восстановление | 191 |

- **Sentry не пропал.** В момент удаления пода реплики одна проба вернула ошибку, следующая сразу ответила `302` — простой уложился в один интервал опроса (10 с) вместо 82 с на первом прогоне. Запросы обслуживала вторая реплика из другой зоны.
- ClickHouse, Keeper и Kafka не деградировали: реплик 3, кворум `ok`, `under-replicated partitions` остались нулём, брокеров 3.
- Managed PostgreSQL не затронут: его хосты — ВМ под управлением сервиса, а не узлы кластера; обе реплики после прогона `ALIVE` (`MASTER` в A, `REPLICA` в D).
- Подов в зоне D стало 42 вместо 44: после отказа часть подов переехала в другие зоны, а узел, добавленный автоскейлером под реплику ingress, позже свернулся. Поэтому критерий восстановления в скрипте и считается по подам узла.

Отчёты контрольного прогона — в `artifacts/zone-failure-20261202T115737Z/` (каталог в `.gitignore`).

### 12. Нагрузочный тест S3 nodestore

Скрипт `scripts/test-nodestore-perf.sh` проверяет, что S3 выдерживает профиль записи Sentry, и показывает, сколько объектов на событие реально пишет nodestore. Он не меняет конфигурацию Sentry: только применяет ConfigMap/Secret и Job'ы в namespace `sentry`. Нагрузку можно разложить на несколько шардов (`--shards`), включить плавный выход на целевую интенсивность (`--ramp`) и подмешать транзакции (`--transaction-ratio`), чтобы проверить не только ошибки, но и запись в ClickHouse.

```bash
# 20 событий/с, 5 минут, с прямым замером S3
./scripts/test-nodestore-perf.sh --yes

# 50 событий/с, 10 минут, без S3-бенчмарка и без подсчёта бакета
./scripts/test-nodestore-perf.sh --rps 50 --duration 600 \
  --skip-s3bench --no-bucket-stat --yes

# Большой профиль: 300 событий/с четырьмя шардами, 15 минут,
# 10 % транзакций, ramp 2 минуты, 5000 объектов в прямом замере S3
./scripts/test-nodestore-perf.sh --rps 300 --duration 900 --shards 4 \
  --workers 8 --ramp 120 --transaction-ratio 0.1 \
  --s3-objects 5000 --s3-concurrency 32 --yes

# Профиль под высокую нагрузку: 1200 событий/с двенадцатью шардами,
# 30 минут, 15 % транзакций, ramp 5 минут, 24 проекта (по DSN на партицию),
# 30000 объектов в прямом замере S3.
./scripts/test-nodestore-perf.sh --rps 1200 --duration 1800 --shards 12 \
  --workers 16 --ramp 300 --transaction-ratio 0.15 --projects 24 \
  --s3-objects 30000 --s3-concurrency 96 --yes
```

Несколько DSN важнее, чем кажется. Sentry выбирает партицию топика `events`
по ключу проекта, поэтому весь поток одного проекта уходит в одну партицию:
48 партиций и 24 консьюмера не помогают, один брокер получает всю запись и
его лог не успевает чиститься по retention. `--projects N` создаёт проекты
`perf-1..perf-N` (скрипт `scripts/bootstrap-perf-projects.sh`) и раскладывает
потоки по их DSN; `--dsns a,b,c` передаёт готовый список.

Перед запуском скрипт проверяет, что в `sentry.conf.py` действительно `SENTRY_NODESTORE = "sentry_nodestore_s3...`", что есть ключи `NODESTORE_S3_*` и DSN (по умолчанию — Secret `demo-python/sentry-dsn-python`, создаётся `./scripts/deploy-demo.sh`). Если Sentry ещё на старом бэкенде, скрипт останавливается с подсказкой.

Что запускается:

| Job | Что делает |
|---|---|
| `nodestore-perf-s3bench-*` | PUT и GET объектов того же размера и с той же раскладкой ключей, что у плагина (`nodestore/xx/xxxx/...`), с zstd. Даёт латентность Object Storage без Sentry |
| `nodestore-perf-loadgen-*-s<N>` | По одному на шард: события и транзакции через Sentry SDK с заданным RPS; считает принятые, rate-limited, ошибки, латентность `capture_event` (p50/p95/p99/p99.9), прирост объектов и байт в бакете |

Отчёт — `artifacts/nodestore-perf-<UTC>/report.md` плюс `loadgen.json` (сводка по всем шардам), `shard-*.json`, `s3bench.json` и сырые логи в `raw/`. В отчёте: фактический темп, objects/event, Kafka lag группы `ingest-consumer` до и после. Положительный результат — события приняты без 429, объектов на событие около 1–10 (точное значение зависит от типа событий), лаг не растёт, p99 `capture_event` в пределах секунд.

Флаги: `--rps`, `--duration`, `--warmup`, `--settle`, `--workers`, `--event-bytes`, `--shards`, `--ramp`, `--transaction-ratio`, `--projects`, `--dsn`, `--dsns`, `--note`, `--s3-objects`, `--s3-concurrency`, `--skip-s3bench`, `--no-bucket-stat`, `--artifacts-dir`, `--keep`, `--yes`. `--note` пишет метку в `report.md` (например, какая компрессия включена) — удобно для A/B.

`--settle` (по умолчанию 60 с) — пауза после отправки перед подсчётом бакета и снятием Kafka lag: консьюмерам нужно время, чтобы дописать хвост событий в nodestore.

#### 12.1. Пропускная способность конвейера

Тест упирается не в S3, а в конвейер relay → Kafka → ingest-consumer. Пока
консьюмер не успевает, события копятся в топике `ingest-events`, а
`objects/event` в отчёте падает, потому что до nodestore они ещё не дошли.
Смотрите сначала на Kafka lag, потом на бакет.

Замеры на стенде (события 16 КиБ, транзакций 10–15 %). Первые три строки — на
узлах 4 vCPU / 20 GiB и in-cluster Redis из чарта; строки 12 и 24 партиций —
профиль §12.2 на Managed Valkey:

| Конфигурация | Устойчивая скорость | Что ломается |
|---|---|---|
| 3 партиции, 3 пода × 1 процесс | ~85 событий/с | лаг растёт уже на 100 событиях/с |
| 3 партиции, 3 пода × 2 процесса | ~110 событий/с | при 150+ лаг растёт |
| 6 партиций, 3 пода × 4 процесса | ~160 событий/с | дальше упирается буфер relay в Redis |
| 12 партиций, 12 подов × 2 процесса, узлы 8 vCPU / 32 GiB | ~500–600 событий/с (расчёт) | если упрётся — ingest-consumer и шардирование ClickHouse |
| 24 партиции, 24 пода × 2 процесса, узлы 8 vCPU / 32 GiB (A/D 2–3), Valkey 16 GiB | ~690 событий/с принято relay, 0 ответов 429 | лаг вырос до 327 тыс: консьюмеры падали при ребалансе, брокеры ловили produce timeout |

Прогон 300 событий/с на дефолтной конфигурации (900 с, 4 шарда) дал:

- 264 события/с принято SDK, 0 ошибок и 0 ответов 429, p99 `capture_event`
  8 мс — ограничение было на стороне генератора, не relay;
- лаг `ingest-consumer` вырос с 0 до 114 524, objects/event 0.07 — события
  ещё лежали в Kafka;
- Redis (буфер событий) упёрся в лимит 2Gi и ушёл в `OOMKilled`, после чего
  консьюмеры падали на `connection refused`, а relay — на выборке
  project configs.

Прогон 800 событий/с на профиле из §12.2 (1200 с, 8 шардов по 16 потоков,
15 % транзакций) дал:

- 831 232 события из 960 000 (86.6 % плана) принято relay — 693 события/с,
  0 ошибок и 0 ответов 429, p99 `capture_event` 5 мс. Недобор был на стороне
  генератора (ошибка ramp, см. правила ниже), relay принял всё, что ему
  отправили, и Valkey это выдержал;
- лаг `ingest-consumer` вырос с 0 до 326 919 и на стенде не разошёлся:
  консьюмеры не успевали, а часть подов застряла на multiprocessing-пуле;
- 29 рестартов контейнеров за прогон, все с причиной `Error` (не `OOMKilled`):
  в логах `arroyo` — `KafkaError{code=_TIMED_OUT, ... Failed to get committed
  offsets}` в assignment callback, то есть под падал при ребалансе;
- на брокерах Kafka — `Timed out ProduceRequest in flight`, RSS брокера
  7.6 GiB при лимите 8 GiB;
- 85 тыс. объектов в бакете на 831 тыс. событий: до nodestore дошла только
  десятая часть. После прогона лаг `ingest-consumer` разошёлся до нуля, а
  очередь осталась в `taskworker-ingest`: пул ingest-воркеров (4 пода,
  `taskWorker.autoscaling.maxReplicas: 4`) обрабатывает ~85 событий/с и
  упирается в CPU, поэтому nodestore получает ~85 тыс. объектов за прогон.

Контрольный прогон после исправлений — 500 событий/с, 180 с, ramp 30 с, 8 шардов:

- 83 032 события из 90 000 (92 %; недобор — это окно ramp), 461 событие/с;
- 0 ошибок, 0 ответов 429, p99 `capture_event` 1.2 мс;
- лаг `ingest-consumer` 0 до и 0 после, ни одного рестарта контейнера, все
  поды в Running;
- objects/event 0.60: генератор обогнал пул `taskworker-ingest`, и очередь
  встала именно там.

Отсюда правила:

- Один процесс консьюмера обрабатывает ~20–28 событий/с (упирается в CPU и
  S3-запись на событие), поэтому ёмкость ≈ `партиции × процессы/под × 25`.
- Потолок стенда — не relay и не ingest-consumer, а пул `sentry-taskworker-ingest`:
  под на 2 CPU обрабатывает ~20 событий/с, четыре пода дают ~85 событий/с.
  Пока этот пул меньше потока, события копятся в `taskworker-ingest`, а не в
  `ingest-events`, и `objects/event` в отчёте падает. Теперь реплики этого
  пула считает KEDA по лагу топика (`k8s/keda-taskworker.yaml`, до 30 подов),
  а не HPA чарта по CPU: `taskWorker.workers[ingest].autoscaling.enabled:
  false`. Замер ~20 событий/с на под снят при четырёх подах и мог быть
  ограничен сверху диспетчером `sentry-taskbroker-ingest` (500m CPU, SQLite,
  один писатель) — поэтому лимит брокера поднят до 1 CPU, и при разборе
  нового потолка первым делом смотрите его троттлинг.
- Партиции — жёсткий потолок параллелизма, а не только числа подов. Один
  под с `--processes 2` — это одно членство в группе: партиции, попавшие
  членству, делятся между двумя процессами пода. Поэтому подов нужно вдвое
  меньше числа партиций: `maxReplicaCount` в `k8s/keda-ingest-consumer-events.yaml`
  держите равным `numPartitions / concurrency` (сейчас 48 / 2 = 24). При 48
  подах каждый под получал одну партицию, второй процесс простаивал, а группа
  вдвое чаще ребалансировалась и держала вдвое больше соединений с брокерами.
- Партиции не лечат пул воркеров задач: `numPartitions` в `templatefile.tf`
  — одно значение на все топики чарта (`ingest-events`, `events`,
  `transactions`, `taskworker-*`, outcomes и остальные), так что рост до 48
  умножает сегменты, индексы и файловые дескрипторы на трёх брокерах, а
  `sentry-taskworker-ingest` Kafka не читает вовсе. Его параллелизм —
  число подов, а не партиций.
- Поднимать группу нужно одним шагом: постепенный scale-up HPA (по 4 пода)
  даёт пять-шесть ревизий группы подряд, и на каждой arroyo успевает словить
  таймаут коммита офсетов. Политика scale-up в `k8s/keda-ingest-consumer-events.yaml`
  снимает ограничение по шагу, но число подов всё равно считает HPA по лагу:
  при пороге 5000 лаг 327 тыс. даёт максимум, лаг 15 тыс. — три пода. Если
  нужен быстрый выход на максимум при небольшом лаге, уменьшайте порог.
- Генератор должен выходить на темп постепенно, но без потери окна замера:
  потоки вступают по очереди внутри `--ramp`. Интервал считается как
  `WORKERS / RPS_PER_SHARD`, а момент вступления потока — как
  `RAMP × worker_id / WORKERS`. Формула вида
  `WORKERS / (RPS × elapsed/RAMP)` давала на старте знаменатель почти ноль:
  первый `sleep` уходил на минуты, и прогон 600 событий/с с ramp 30 с
  отправил 9 событий/с вместо 62 за 300 с. Заниженные «фактические темпы»
  в отчётах — это недодача генератора, а не потолок стенда; смотрите на
  долю от плана.
- Диски брокеров считайте по объёму топиков, а не «на глазок»: тема с 24
  партициями при `log.retention.bytes=512Mi` занимает до 4 GiB на брокере
  (8 партиций × 512 MiB), а в пайплайне полтора десятка тем. На прогоне
  600 событий/с том 20 GiB заполнился за час (19.4 GiB), после чего брокеры
  ушли в `CrashLoopBackOff` с `No space left on device` в
  `FileQuorumStateStore`, а продюсеры — в `Timed out ProduceRequest`. В
  `k8s/strimzi/kafka.yaml` под это заложено 100 GiB на брокера.
- `--processes` задаётся значением `sentry.ingestConsumerEvents.concurrency`
  в `values_sentry.yaml.tpl`; одновременно поднимайте лимит CPU пода —
  на 500m консьюмер не успевает и падает по liveness.
- Redis больше не в кластере: кэш и буфер событий живут в Yandex Managed
  Valkey (`redis-managed.tf`). Буфер растёт, пока relay не отдаёт события в
  Kafka быстрее, чем их приносит SDK. `maxmemory-policy: allkeys-lru` и
  персистентность `OFF` заданы на кластере: при переполнении вытесняются
  старые ключи, теряется только неотданный буфер, а принятые события уже в
  Kafka. Managed-сервис не уходит в `OOMKilled`, но память ограничена
  пресетом: `hm3-c4-m16` — это 16 GiB RAM на хост, рабочий профиль для
  600–800 событий/с; выше — следующий пресет или больше шардов.

#### 12.2. Профиль под высокие нагрузки

Профиль 1200 поднят над предыдущим профилем 800 событий/с: узлы крупнее
(16 vCPU / 64 GiB во всех зонах), партиций вдвое больше (48), пул
ingest-воркеров вырос с 12 до 30 подов, брокеры Kafka получили больше CPU
и диск 100 GiB.

Бюджет дисков пришлось пересчитать: квота `network-ssd` — около 340 GiB в
зонах A и D и 256 GiB в E, а на зону приходятся ещё Kafka (100 GiB), ClickHouse
(40 GiB), Keeper (10 GiB) и контроллер Kafka (10 GiB). Поэтому диск узла
уменьшен с 65 до 50 GiB: три узла (с запасом на autoscale) укладываются
в квоту вместе с томами. В E при трёх узлах выходит 150 GiB дисков узлов
плюс 160 GiB томов, то есть ~310 GiB — квоту зоны E нужно поднять примерно
до 400 GiB, иначе третий узел не создастся.

Что изменено относительно «лабораторного» профиля:

| Узел | Профиль 800 | Профиль 1200 |
|---|---|---|
| Node group | 8 vCPU / 32 GiB, 1–3 узла в A/D и 1 в E, диск 65 GiB | 16 vCPU / 64 GiB во всех зонах, autoscale 1–3 в каждой (старт 2 в A/D, 1 в E), диск 50 GiB |
| Kafka | 24 партиции, брокер 2 CPU / 4 GiB (лимит 4 / 12 GiB), том 64 GiB, контроллеры 500m / 1 GiB (лимит 2 / 3 GiB) | 48 партиций, брокер requests 2 CPU / 8 GiB (лимит 8 / 20 GiB), том 100 GiB, контроллеры 1 CPU / 2 GiB (лимит 2 / 4 GiB) |
| ingest-consumer | до 24 подов × 2 процесса, 300m / 2 CPU | до 24 подов × 2 процесса, 300m / 2 CPU (48 партиций / 2) |
| relay | HPA до 8 | HPA до 12 |
| taskWorker | `ingest` — до 12 реплик по лагу (KEDA), requests 300m, лимит 2 CPU / 3 GiB | `ingest` — до 30 реплик по лагу (KEDA), requests 500m, лимит 3 CPU / 4 GiB |
| snuba consumers | 1–8 реплик по лагу (KEDA) | 1–12 реплик по лагу (KEDA) |
| Redis | Yandex Managed Valkey 9.1, `hm3-c4-m16`, 3 хоста в A, D и E, persistence off, `ALLKEYS_LRU` | без изменений |
| PostgreSQL | Managed PostgreSQL `s2.small` (4 vCPU / 16 GiB), 3 хоста в A, D и E | без изменений |
| ClickHouse | requests 2 CPU / 8 GiB, limits 4 / 12 GiB, том 30 GiB | requests 2 CPU / 8 GiB, limits 8 / 24 GiB, том 40 GiB |

Автоскейлинг распределён по типу нагрузки:

- **Kafka lag (KEDA):** `ingest-consumer-events` (топик `ingest-events`),
  `sentry-taskworker-ingest` (топик `taskworker-ingest`) и snuba-консьюмеры
  (`snuba-consumers`, `transactions_group`).
- **CPU (HPA):** relay, web и пулы воркеров задач `default`, `long`,
  `products`. У пула `ingest` HPA выключен: его реплики считает KEDA по лагу,
  потому что воркер задачи из Kafka не читает — их отдаёт taskbroker по gRPC,
  и лаг `ingest-events` про этот участок ничего не говорит.

#### 12.3. Результаты профиля 1200

Прогон 1200 событий/с: 1800 с, 12 шардов по 16 потоков, ramp 300 с, 15 %
транзакций, события 12 КиБ, отдельно прямой замер S3 (30 000 объектов,
concurrency 96).

| Метрика | Значение |
|---|---|
| Цель / факт | 1200 / **1106 событий/с** (92.2 % плана) |
| Принято relay | 1 991 340 из 2 160 000 |
| Ошибки отправки / ответы 429 | 0 / 0 |
| `capture_event` p50 / p99 / p99.9 | 0.77 / 3.7 / 11.91 мс |
| Kafka lag `ingest-consumer` | 26 → 627 460 |
| Рестарты контейнеров за прогон | 44 |
| Прирост бакета | +290 315 объектов, +2.28 ГБ |
| objects/event | 0.146 (≈ 7.8 КиБ на объект) |
| S3 PUT / GET | 323.6 / 396.2 ops/s, p99 663 / 434 мс, 0 ошибок |

Генератор отработал ровно: все 12 шардов дали одинаковые 165 945 событий
(92.18 события/с на шард), то есть недобор до 1200 — это общий предел
приёма relay, а не медленный шард. Relay принял всё, что ему отправили: 0
отказов и 0 ответов 429.

Дальше конвейер не разошёлся:

- lag `ingest-consumer` вырос до 627 тыс. и за прогон не разошёлся;
- 27 контейнеров `ingest-consumer-events` упали с `Error(1)`:
  `sentry.ingest.consumer.processors.Retriable: KafkaError{code=_MSG_TIMED_OUT,val=-192,
  "Local: Message timed out"}`, поднятое из `arroyo run_task_with_multiprocessing.py`;
  ещё 5+5+4 рестарта — `post-process-forwarder-*`,
  `ingest-consumer-transactions`, 3 — `process-spans`;
- продюсеры писали `Timed out ProduceRequest in flight (after 1000ms)` в
  broker-0/broker-1, брокеры — `Unexpected Kafka request of type METADATA
  during SASL handshake`, а ISR топика `events-43` схлопывался до одного
  брокера (`NotEnoughReplicasException ... min.isr 2`).

Причина — не CPU брокеров (request-handler idle 96–97 %) и не сеть
(дропов и conntrack-переполнения нет), а **горячая партиция**: Sentry кладёт
событие в партицию топика `events` по ключу проекта, поэтому один DSN — это
одна партиция. Весь поток шёл в `events-43`: её лог на брокере-2 вырос до
13.6 ГиБ, `log.retention.bytes=512Mi` не успевал удалять сегменты, брокер
переставал успевать отдавать фетчи и реплицировать, ISR схлопывался, а
продюсеры получали таймауты. 48 партиций и 24 консьюмера при одном активном
проекте не дают ничего.

Что исправлено по итогам прогона:

- генератор умеет несколько DSN (`--projects N` создаёт проекты `perf-1..N`
  и раскладывает потоки по ним, `--dsns` — свой список): поток расходится по
  партициям, а не упирается в одну;
- брокеры: `num.network.threads` 3→12, `num.io.threads` 8→16,
  `num.replica.fetchers` 1→4, `queued.max.requests` 100→1000
  (`k8s/strimzi/kafka.yaml`);
- relay сжимает батчи в Kafka (`compression.type=lz4` по умолчанию,
  переключается переменной `relay_kafka_compression`; см. §12.5,
  `message.timeout.ms=60000`) — меньше байт на партицию и реже таймауты;
- `maxReplicaCount` у `ingest-consumer-events` приведён к
  `numPartitions / concurrency` = 24.

Отдельно про зону E. На прогоне 1200 узел `ru-central1-e` был 8 vCPU /
32 GiB, при этом на нём одновременно жили брокер Kafka, реплика
ClickHouse, Keeper и часть консьюмеров; к концу прогона он был на 81 %
памяти. Это структурный перекос: брокеры и ClickHouse разведены по зонам
1/1/1, а у зоны E ресурсов было вдвое меньше, чем у A/D. По итогам прогона
профиль в `k8s.tf` уравнен: **во всех трёх зонах узел 16 vCPU / 64 GiB,
диск 50 GiB и autoscale 1–3** (старт 2 в A/D, 1 в E). Под три узла в E
нужны квоты 48 vCPU, 192 GiB RAM и около 400 GiB SSD; пока они не подняты,
`terraform apply` в E не пройдёт.

Пометка: этот абзац и строку про квоты в разделе «Как размещены ресурсы
стенда» оставляем, только пока стенд упирается в квоты. Если квот хватает
без пересчёта, текст про квоты удалить.

#### 12.4. Контрольный прогон с несколькими проектами

После исправлений — 900 событий/с, 420 с, 12 шардов, 24 проекта (24 DSN),
ramp 120 с, 15 % транзакций.

| Метрика | Прогон 1200 (один проект) | Контрольный (24 проекта) |
|---|---|---|
| Факт | 1106 событий/с | 779 событий/с |
| Ошибки отправки / 429 | 0 / 0 | 0 / 0 |
| `capture_event` p99 | 3.7 мс | 0.8 мс |
| Kafka lag | 26 → 627 460 | 118 497 → 332 312 |
| `Timed out ProduceRequest` на брокерах | десятки в минуту | **0** |
| ISR `events-43` | схлопывался | только остатки прогона 1200 |
| Рестарты контейнеров | 44 (`_MSG_TIMED_OUT`) | 28 (`multiprocessing.TimeoutError`) |

Что подтвердилось:

- **Брокерная часть исправлена.** Ни одного `Timed out ProduceRequest` за
  прогон, ни одного `_MSG_TIMED_OUT` у продюсеров. `NotEnoughReplicas` и
  `Shrinking ISR` остались только на `events-43` — это 8 ГиБ данных первого
  прогона, которые retention дописывает/удаляет до сих пор; новый поток туда
  больше не идёт.
- **Поток разошёлся по партициям.** 24 проекта дали 24 DSN и разные партиции
  `events` вместо одной.
- relay принял 779 из 900 событий/с (86.5 % плана) с 0 отказов; недобор — это
  окно ramp и старт с холодной группы.

Что осталось и почему 1200/с не доходит до nodestore:

- ingest-consumer вычитывает ~270 событий/с, поэтому lag вырос на 214 тыс. за
  7 минут. Каждое событие — синхронный PUT в S3-nodestore, а его латентность
  на этом стенде 273 мс (p50, прямой замер: 323 PUT/s при concurrency 96).
  Поток записи упирается в произведение «число процессов × 1/латентность»:
  24 пода × 2 процесса / 0.273 с ≈ **176 событий/с**, с батчингом и
  повторами — около 270;
- 28 рестартов `ingest-consumer-events` с `multiprocessing.TimeoutError:
  Waited on process pool for 180 seconds giving up` — пул не успевает
  досдать результаты при ребалансе, а ребаланс запускает следующий рестарт.
  Это следствие той же медленной записи, а не Kafka;
- партиций 48, но это не помогает: полезных процессов ровно столько же,
  сколько подов × concurrency, и каждый ждёт S3. Партиции выше 48 не поднимут
  запись в nodestore.

Отсюда правило ёмкости для этого стенда: **событий/с ≈ поды × процессы /
латентность PUT**. Чтобы честно принять 1200 событий/с при 273 мс, нужно
около 330 одновременных записей: это 165 подов по 2 процесса или 8–16
процессов на под с памятью 4–6 ГиБ (процесс Sentry занимает ~400 МиБ). Ни то,
ни другое на трёх узлах не помещается, поэтому дальше — только снижать
латентность S3 (ближе бакет/эндпоинт, асинхронная запись, батчинг объектов)
или мерить relay-профиль отдельно от end-to-end.

Куда расти дальше, если измеренного потолка мало:

- **латентность nodestore — главный рычаг.** End-to-end поток считайте как
  `поды × процессы / латентность PUT`: при 273 мс на запись 48 процессов
  дают ~176 событий/с. Помогает не число партиций, а больше одновременных
  записей (процессы/поды с запасом памяти) или меньшая латентность S3;
- пул `sentry-taskworker-ingest` растёт сам по лагу топика
  `taskworker-ingest` (KEDA, до 30 подов) — это первый рычаг и он уже
  включён. Дальше упирается не в число подов, а в диспетчер
  `sentry-taskbroker-ingest`: он один, пишет в SQLite и раздаёт задачи по
  gRPC. Проверяйте его троттлинг (`container_cpu_cfs_throttled_periods_total`)
  раньше, чем поднимать `maxReplicaCount`;
- больше партиций `ingest-events` (и пропорционально `maxReplicaCount`):
  параллелизм консьюмера ограничен числом партиций, а не размером узлов;
- распределять поток по проектам: партиция топика `events` выбирается по
  ключу проекта, поэтому один высоконагруженный проект — это одна партиция и
  один брокер-лидер. Для реальной инсталляции с одним шумным проектом
  поможет собственный ключ партиционирования или разделение проекта на
  несколько, а не наращивание партиций;
- `log.retention` должен заведомо покрывать худший лаг: если retention
  удалит сегменты ниже закоммиченного офсета, консьюмер на `auto.offset.reset=error`
  падает с `Offset out of range` и уходит в `CrashLoopBackOff`. После
  аварии с горячей партицией `events-43` это и случилось; запас по retention
  (или алерт на лаг) дешевле ручного сброса офсетов;
- ClickHouse 2 шарда × 2 реплики: сейчас все вставки идут в один шард, а две
  реплики лишь дублируют запись;
- пресет Managed Valkey выше `hm3-c4-m16`, если упрётся буфер relay;
- отдельный пул непрерывных (не preemptible) узлов под Kafka и ClickHouse:
  перезапуск брокера по preemption даёт выборы лидера и всплеск лага.

Ограничения:

- События идут в реальный Sentry и остаются в бакете до lifecycle, поэтому тест лучше гонять на стенде.
- `--no-bucket-stat` отключает листинг бакета: на 100M+ объектов он занимает минуты. Без него objects/event не считается.
- Подсчёт бакета включает фоновый трафик демо-клиентов. Для чистого замера остановите их на время прогона или вычтите baseline.
- Job'ы ставят пакеты при старте (`python:3.12-slim` + `pip install`), им нужен исходящий интернет.

#### 12.5. Компрессия Kafka в relay: lz4 или zstd

Relay сжимает батчи перед записью в Kafka (`compression.type` в
`kafka_config`). Значение задаёт переменная `relay_kafka_compression`
(`variables.tf`, по умолчанию `lz4`), шаблон подставляет её в
`values_sentry.yaml.tpl`:

```bash
# попробовать zstd на стенде
TF_VAR_relay_kafka_compression=zstd terraform apply
```

Что известно про кодеки в этом стенде:

- Kafka 4.x поддерживает `gzip`, `snappy`, `lz4` и `zstd`; `zstd` появился
  в Kafka 2.1, так что ограничение — только клиенты;
- relay собирается с `rdkafka` и фичей `zstd` (видно в `relay-kafka`),
  консьюмеры (`arroyo` в ingest-consumer, `snuba`) работают через
  librdkafka — `zstd` понимают все участники пайплайна;
- топики Sentry создаются с `compression.type=producer`, поэтому брокер
  хранит батч как есть и не тратит CPU на перепаковку. Выигрыш кодека —
  это диск, сеть и трафик репликации (каждое событие пишется трижды при
  RF=3), а не CPU брокера.

Ожидаемый эффект при переходе `lz4` → `zstd`:

| | lz4 | zstd (level 3) |
|---|---|---|
| Плотность на JSON-событиях | ~3–4× | на 15–25 % плотнее |
| CPU на сжатие | самый дешёвый | в 2–4 раза дороже lz4 |
| CPU на распаковку | самый дешёвый | заметно дороже, но на 12 КиБ сообщении невелик |

Поэтому по умолчанию оставлен `lz4`: на профиле 1200 узким местом был не
объём байт, а горячая партиция, и relay CPU (2 CPU на под) — расходуемый
ресурс. **`lz4` — не доказанный оптимум, а дефолт по цене CPU.** Какой
кодек лучше именно на этом профиле, решает замер: у `zstd` выигрыш по
байтам и проигрыш по CPU, и что из этого сработает, зависит от того, куда
вы упрётесь — в диск брокеров или в CPU relay.

##### Как сравнить на стенде

1. Стенд должен быть чистым: бэклог в партициях от предыдущей нагрузки искажает
   размер логов. Один и тот же профиль нагрузки и один и тот же набор
   проектов в обоих прогонах.
2. Прогон с `lz4` (дефолт), с меткой в отчёте:

   ```bash
   ./scripts/test-nodestore-perf.sh --rps 900 --duration 420 --shards 12 \
     --dsns "$(paste -sd, perf-dsns.txt)" --skip-s3bench --no-bucket-stat \
     --note "compression=lz4" --yes
   ```

3. Между прогонами дождитесь нулевого лага (`ingest-consumer`, snuba):
   иначе размер партиций смешает остатки прошлого кодека с новым.
4. Переключите кодек и перезапустите relay — он читает `kafka_config`
   при старте:

   ```bash
   TF_VAR_relay_kafka_compression=zstd terraform apply
   kubectl -n sentry rollout restart deploy/sentry-relay
   kubectl -n sentry get configmap sentry-relay \
     -o jsonpath='{.data.config\.yml}' | grep -A1 compression
   ```

5. Повторите тот же прогон с `--note "compression=zstd"`.

6. Сравните:

   ```bash
   # байт в партициях топика events (JMX-метрика Strimzi, суммируется по партициям)
   curl -s 'http://vmsingle-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8428/api/v1/query' \
     --data-urlencode 'query=sum by (topic) (kafka_log_log_size{topic=~"events.*"})' | jq -r '.data.result[] | "\(.metric.topic) \(.value[1])"'

   # CPU и троттлинг relay
   curl -s 'http://vmsingle-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8428/api/v1/query' \
     --data-urlencode 'query=sum(rate(container_cpu_usage_seconds_total{pod=~"sentry-relay.*"}[5m]))' | jq -r '.data.result[0].value[1]'
   ```

   Плюс из `report.md`: фактический темп, ошибки/429, лаг до и после,
   рестарты контейнеров.

Что считать победой `zstd`: при том же фактическом темпе и нулевых ошибках
партиции занимают заметно меньше байт, а троттлинг relay и лаг консьюмеров
не выросли. Если relay начал троттлиться или лаг поехал — на этом профиле
оптимален `lz4`, и это тоже результат.

#### 12.6. Прогон 1800 на собранном с нуля стенде

Стенд пересобран с нуля (`terraform destroy` + `apply`) на `main`: Kubernetes
1.35, узлы в A/D/E по 16 vCPU / 64 GiB / 50 GiB SSD, Sentry 37.0.0, Kafka
Strimzi 1.3.1, ClickHouse 1 shard × 3 реплики. Профиль нагрузки выше
профиля 1200: **1800 событий/с, 1800 с, 20 шардов по 16 потоков, ramp 300 с,
36 проектов**, события 12 КиБ, 10 % транзакций, прямой замер S3 — 40 000
объектов при concurrency 128.

| Метрика | Значение |
|---|---|
| Цель / факт | 1800 / **1659 событий/с** (92.2 % плана) |
| Принято relay | 2 987 020 из 3 240 000 (из них 299 860 транзакций) |
| Ошибки отправки / ответы 429 | 0 / 0 |
| `capture_event` p50 / p99 / p99.9 | 0.52 / 2.31 / 6.98 мс |
| Kafka lag `ingest-consumer` после прогона | 928 938 |
| Рестарты контейнеров за прогон | **0** |
| Поды вне `Running` после теста | 0 |
| Прирост бакета | +197 654 объекта, +1.58 ГБ |
| S3 PUT / GET | 537.3 / 615.0 ops/s, p99 565 / 968 мс, 0 ошибок |

Что показал прогон:

- **Приём вырос почти в полтора раза без отказов.** Прошлый профиль 1200 дал
  1106 событий/с и 44 рестарта контейнеров; здесь 1659 событий/с, ноль
  рестартов, ноль `429` и ноль ошибок отправки. Шарды отработали ровно, так
  что недобор до 1800 — общий предел приёма relay, а не медленный шард.
- **Конвейер обработки отстаёт.** Лаг `ingest-consumer` к концу прогона
  929 тыс. событий; за следующие ~20 минут он разошёлся до 207 тыс. без
  вмешательства, то есть обработка догоняет, но с задержкой в десятки минут.
  `taskworker-ingest` накопил 2.4 млн — это уже пост-обработка, она самая
  медленная ступень.
- **objects/event 0.066 — артефакт замера, а не потеря событий.** Бакет
  сравнивается сразу после нагрузки, когда значительная часть событий ещё
  лежит в Kafka; на профилях 1200 и 800 выходило 0.07–0.15 при том же
  поведении. Транзакции в nodestore не пишутся.
