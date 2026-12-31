# Развёртывание Sentry v37.1.1 в Yandex Cloud на Kubernetes

## Цели статьи

Статья описывает процесс развёртывания Sentry v37.1.1 в Yandex Cloud на кластере Kubernetes. Будет развёрнуто:

- Инфраструктура через Terraform (K8S, PostgreSQL, Object Storage, VPC).
- ClickHouse через [Altinity clickhouse-operator](https://github.com/Altinity/clickhouse-operator) в Kubernetes (кластер 1 shard × 3 replicas + ClickHouse Keeper).
- Kafka через [Strimzi](https://strimzi.io/) в Kubernetes (KRaft: 3 контроллера + 3 брокера, `default.replication.factor=3`).
- Sentry в Kubernetes через Helm-чарт.
- S3 filestore (Yandex Object Storage) для артефактов Sentry (debug-символы, source maps).
- KEDA — автоскейлинг воркеров Sentry по накоплению сообщений в Kafka-очередях.
- VictoriaMetrics K8s Stack (VMCluster: vmstorage/vmselect/vminsert, VMAgent, Grafana, vmalert, node-exporter, kube-state-metrics).
- Мониторинг Sentry через Prometheus exporter.
- Второй дашборд Sentry на плагине `grafana-sentry-datasource` — запросы в API Sentry без обхода проектов.
- Мониторинг Strimzi Kafka в Grafana (JMX Prometheus Exporter и Kafka Exporter через VMPodScrape).
- Демо-клиенты Sentry (Python/FastAPI, Node.js/Express).

## Применение через Terraform (каталог `terraform`)

Инфраструктура применяется одним root Terraform-стеком в каталоге
[`terraform/`](terraform): там лежат все `*.tf`. Шаблоны values
(`values_sentry.yaml.tpl`, `vmks-values.yaml.tftpl`) остаются в корне, там же
появляются сгенерированные `values_sentry.yaml`, `vmks-values.yaml` и Secret'ы
в `k8s/` — по этим путям их читают `helm` и `kubectl`. Состояние лежит файлом
`terraform/terraform.tfstate` (`.gitignore`), `backend` не настроен.

Все команды `terraform` запускаются с `-chdir=terraform`.

Как разложены узлы, managed-базы и тома — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда»; проверка потери зоны — в [§10](#10-отказ-зоны-тест-устойчивости).

**Object Storage.** Два бакета: `sentry-filestore-*` для артефактов и `sentry-nodestore-*` для сырых событий (lifecycle-правило на 91 день есть только у nodestore-бакета, см. §3.2.1).

**Расширения PostgreSQL.** При миграциях Sentry создаёт расширение `btree_gist`, но в Managed PostgreSQL расширениями нельзя управлять командами SQL — они подключаются через API кластера. Поэтому у базы `sentry` в [postgresql-managed.tf](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/terraform/postgresql-managed.tf) объявлен блок:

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
terraform -chdir=terraform init
./scripts/check-quotas.sh   # падает до создания ресурсов, если квот не хватает
terraform -chdir=terraform apply
```

### 0. ClickHouse (Altinity clickhouse-operator)

ClickHouse для Sentry/Snuba развёрнут в Kubernetes через [Altinity clickhouse-operator](https://github.com/Altinity/clickhouse-operator). Кластер: **1 shard × 3 replicas**, namespace `clickhouse`. Координация репликации через **ClickHouse Keeper** (3 узла, тот же namespace).

**Преимущества перед Managed ClickHouse:**
- `system.clusters` отдаёт порт 9000 (no TLS) — Snuba работает без `secure=true`;
- DNS-хостнеймы резолвятся внутри кластера;
- Полный контроль над версией ClickHouse, конфигурацией и ресурсами;
- Clickhouse-operator обычно дешевле;

**0.1. Установка clickhouse-operator**

Operator устанавливается вручную. Helm-values задаются в файле [clickhouse-operator-values.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/clickhouse-operator-values.yaml): namespace'ы перечислены в `watchNamespaces` (чарт раскладывает его в `watch.namespaces.include`), `onKeeperResourceUpdate: reconcile` остаётся в `configs.files.config.yaml`.

Почему не `configs.files.config.yaml.watch.namespaces` списком: в чарте это таблица `{include, exclude}`, Helm на таком перекрытии пишет `cannot overwrite table with non table` и молча подменяет настройку целиком. В 0.28 оператор ожидает именно таблицу, поэтому список там уже не работает.

```bash
helm repo add clickhouse-operator https://helm.altinity.com
helm repo update
helm upgrade --install clickhouse-operator clickhouse-operator/altinity-clickhouse-operator \
  --version 0.28.0 \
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

### 1. Prometheus Operator CRD

VictoriaMetrics Operator по умолчанию включает конвертацию Prometheus-совместимых CRD (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe`, `ScrapeConfig`, `AlertmanagerConfig` из `monitoring.coreos.com`). Если эти CRD не установлены в кластере, VictoriaMetrics operator падает при старте с ошибкой:

```
if kind is a CRD, it should be installed before calling Start
```

Установите **только CRD** (без самого Prometheus Operator):

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus-operator-crds prometheus-community/prometheus-operator-crds --version 34.0.0
```

Проверка:

```bash
kubectl get crd | grep monitoring.coreos.com
```

### 2. VictoriaMetrics K8s Stack

Стек [VictoriaMetrics K8s Stack](https://docs.victoriametrics.com/helm/victoria-metrics-k8s-stack/) поднимает оператор VictoriaMetrics, **VMCluster** (vmstorage, vmselect, vminsert), **VMAgent**, **Grafana**, **vmalert**, Alertmanager, **node-exporter** и **kube-state-metrics**.

Хранилище метрик — `VMCluster`, а не `VMSingle`: `replicationFactor: 3` и три `vmstorage` по одной реплике на зону. Отказ зоны оставляет две копии каждой точки, чтение и запись продолжаются, Grafana и KEDA не теряют данные. Одиночный `VMSingle` в этой схеме — единая точка отказа: его под живёт в одной зоне, и вместе с ней пропадает вся история метрик. `vmselect` и `vminsert` тоже по три и два пода с `topologySpreadConstraints` по зоне, `vmagent` и `vmalert` — по две реплики (HA, не шардирование), поэтому `dedup.minScrapeInterval: 20s` задан и на `vmstorage`, и на `vmselect`. Жёсткий spread (`DoNotSchedule`, `maxSkew: 1`) задан у `vmstorage`, `vmselect`, `vminsert`, `vmagent` и `kube-state-metrics`; у `vmalert`, `alertmanager`, `Grafana`, `node-exporter` и оператора его нет. У `vmagent` и `kube-state-metrics` PVC нет, под пересоздаётся в живой зоне, и жёсткость не даёт планировщику собрать обе реплики в одной зоне. У `vmstorage` (10 GiB) и `vmselect` (1 GiB) PVC зональный, поэтому их поды потерянной зоны ждут возврата узлов; у `vminsert` PVC нет, но жёсткий spread всё равно держит его под в `Pending` до возврата зоны — осознанная плата за гарантию раскладки 1/1/1 вместо «двух реплик в одной зоне». `kube-state-metrics` работает в двух репликах без шардинга, поэтому в его `VMServiceScrape` добавлены `labeldrop` на `instance` (в `metricRelabelConfigs`) и на `pod` (в `relabelConfigs`, на уровне цели: `pod` — имя пода KSM, а у самих метрик `kube_*` лейбл `pod` — описываемый под, его терять нельзя). Ряды двух подов становятся идентичными, и `dedup.minScrapeInterval: 20s` схлопывает их в один, а `sum()`/`count()` по `kube_*` считают объекты один раз. Self-метрики KSM (`kube_state_metrics_*`, `process_*`, `http_request_*`) живут на порту 8081 и не скрейпятся, поэтому счётчики двух процессов не смешиваются. PDB есть у `vmstorage` и `vmselect` — `minAvailable: 2`, у `vminsert`, `vmagent`, `vmalert`, `alertmanager` и `kube-state-metrics` — `minAvailable: 1`; у `Grafana` и `node-exporter` PDB нет.

Все компоненты стека запускаются с `priorityClassName: vmks-critical` ([k8s/priority-class.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/priority-class.yaml)): мониторинг не должен вытесняться нагрузкой Sentry под memory pressure. Манифест применяется до helm-релиза.

Control-plane компоненты Yandex Managed K8s (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) живут вне кластера и недоступны для скрейпинга, поэтому в `vmks-values.yaml.tftpl` они отключены (`enabled: false`): чарт не создаёт для них scrape-job'ы и гасит группы defaultRules, завязанные на эти метрики (`kubernetes-system-*`, `kube-scheduler.rules`, `etcd`). Иначе `vmagent` держит пустой scrape-pool (`ScrapePoolHasNoTargets`), а `vmalert` — `RecordingRulesNoData`. У `vmalert` выставлен `evaluationInterval: 1m` вместо дефолтных `20s`, у `vmstorage` и `vmselect` поднят `search.maxConcurrentRequests` (с дефолтных `2` до `32`) и добавлены `search.maxQueueDuration` и `search.maxUniqueTimeseries`, а у `vmselect` ещё и `search.maxWorkersPerQuery`: без них массовая оценка правил и широкие панели Grafana получают 429 «couldn't start executing in 10s». Значения ниже, чем на стенде [performance-test-alerts-victoriametrics](https://github.com/patsevanton/performance-test-alerts-victoriametrics), потому что там 15 000 правил и 8Gi памяти, а здесь — дефолтные правила чарта, 2Gi у `vmstorage` и 1Gi у `vmselect`.

Публичный вход в метрики — `vmselect` (`vmselect.<IP>.sslip.io`). Prometheus API в кластерном режиме живёт под префиксом `/select/<tenant>/prometheus`, поэтому запросы идут на `http://vmselect.<IP>.sslip.io/select/0/prometheus/api/v1/query`.

Схема развёрнута и проверена: получается `VMCluster` с тремя `vmstorage` и тремя `vmselect`, по одному поду в каждой зоне, все скрейпы `VMServiceScrape`/`VMPodScrape` в состоянии `operational`, метрики Kafka и ClickHouse видны в `vmselect`. Поведение при отказе зоны проверяет `scripts/test-zone-failure.sh` (§10).

Проверка на стенде 14.12.2026: `vmstorage` и `vmselect` разложены по одному поду в A, D и E, `vminsert` — в D и A, событий `FailedScheduling` нет. `kube_*` без дублей: `count(kube_node_info)` = 8 при 8 узлах, `max(count by (node) (kube_node_info))` = 1, `max(count by (namespace, pod) (kube_pod_info))` = 1. Дедупликация работает: `avg(count_over_time(kube_node_info[1m]))` = 3, за 10 минут минимум 30 точек на серию, `count(count_over_time(kube_node_info[10m]) < 25)` = 0, `min_over_time(count(up{job="kube-state-metrics"} == 1)[10m:20s])` = 2. Память `kube-state-metrics` — около 25 MiB при лимите 128Mi, рестартов нет.

> **Обновление CRD оператора.** В чарте включён `crds.plain: true`, а Helm не обновляет каталог `crds/` при `helm upgrade`: новые виды CRD (например `vmestimators.operator.victoriametrics.com`, без которого оператор 0.76 падает с `VMEstimator is missing at Kubernetes CRDs`) приезжают только с установкой. Поэтому в `vmks-values.yaml.tftpl` включён штатный механизм чарта — `victoria-metrics-operator.crds.upgrade.enabled: true`: хук `pre-install,pre-upgrade` запускает Job `vmks-crds-upgrade-crds`, который распаковывает вшитый в чарт `crd.yaml.bz2` и применяет его через `kubectl apply --server-side`. Отдельный ручной шаг при обновлении не нужен.
>
> Вариант называется именно с префиксом сабчарта: в чарте `victoria-metrics-operator` тот же флаг называется `crds.upgrade.enabled`, но на стеке ключ без префикса Helm молча проигнорирует.
>
> **`forceConflicts: true` обязателен.** Одного `enabled: true` мало: CRD на стенде созданы Helm'ом из каталога `crds/` (field manager `helm`), а хук применяет их server-side apply от менеджера `kubectl`. Без `forceConflicts` на каждом уже существующем CRD выходит
>
> ```
> Apply failed with 1 conflict: conflict with "helm" using apiextensions.k8s.io/v1: .spec.versions
> ```
>
> Job `vmks-crds-upgrade-crds` падает с `BackoffLimitExceeded`, и `helm upgrade` откатывается на pre-upgrade hook — то есть обновление стека блокируется до ручного `kubectl apply`. Проверено на стенде 15.12.2026: без флага апгрейд 0.99.1 → 0.100.2 падает именно так; с флагом тот же апгрейд (и повторный 0.100.2 → 0.100.2 после удаления CRD) завершается `deployed`, а `vmestimators` создаёт хук (field manager `kubectl`), а не Helm.
>
> Если флаг всё-таки отключён, CRD применяются вручную до `helm upgrade`:
>
> ```bash
> helm pull oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
>   --version 0.100.2 -d /tmp/vmks
> tar xzf /tmp/vmks/victoria-metrics-k8s-stack-0.100.2.tgz -C /tmp/vmks
> kubectl apply --server-side -f \
>   /tmp/vmks/victoria-metrics-k8s-stack/charts/victoria-metrics-operator/charts/crds/crds/crd.yaml
> ```

Нужен уже установленный **Traefik** с классом `traefik` или Gateway API.

Terraform ставит Traefik сам (`helm_release.traefik` в `terraform/k8s.tf`) из OCI-чарта `oci://ghcr.io/traefik/helm/traefik` версии **43.3.0**: чарт и image лежат в `ghcr.io`, который доступен из кластера.

Контроллер ставится в **двух репликах** с жёстким `topologySpreadConstraints` по зоне (`DoNotSchedule`, `maxSkew: 1`). С одной репликой отказ её зоны роняет весь внешний доступ к Sentry и Grafana: на тесте отказа зоны (§10) адрес не отвечал ~80 с, пока под не переехал на живой узел. PDB (`minAvailable: 1`) не даёт вытеснить обе реплики при `drain`.

```bash
kubectl apply -f k8s/priority-class.yaml
kubectl create namespace vmks
helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --version 0.100.2 \
  -n vmks \
  -f vmks-values.yaml \
  --wait --timeout=15m
```

> `vmks-values.yaml` генерируется Terraform из шаблона `vmks-values.yaml.tftpl` (IP подставляется автоматически). Перед запуском `helm` выполните `terraform -chdir=terraform apply` — файл появится в корне репозитория.

**Пароль Grafana.**

```bash
kubectl -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d && echo
```

Логин по умолчанию — `admin` (его можно прочитать из ключа `admin-user` того же Secret).

Веб-интерфейс Grafana доступен по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik (получите IP командой `terraform -chdir=terraform output -raw ingress_public_ip`):

```bash
echo "http://grafana.$(terraform -chdir=terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

### 3. KEDA (автоскейлинг по Kafka lag)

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

Манифест с `ScaledObject` лежит в [k8s/keda-ingest-consumer-events.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/keda-ingest-consumer-events.yaml): скейлит `sentry-ingest-consumer-events` по `kafka_consumergroup_lag` группы `ingest-consumer` на топике `ingest-events` (метрику отдаёт Kafka Exporter Strimzi, читается из vmselect) и по CPU. Для snuba-консьюмеров есть отдельный [k8s/keda-snuba-consumers.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/keda-snuba-consumers.yaml) — скейлит группы `snuba-consumers` и `transactions_group` по лагу. Третий манифест, [k8s/keda-taskworker.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/keda-taskworker.yaml), поднимает пул `sentry-taskworker-ingest` по лагу топика `taskworker-ingest`. Применяются после установки Sentry (§5) и мониторинга (§2, §6.1):

```bash
kubectl apply -f k8s/keda-ingest-consumer-events.yaml
kubectl apply -f k8s/keda-snuba-consumers.yaml
kubectl apply -f k8s/keda-taskworker.yaml
kubectl -n sentry get scaledobject
kubectl -n sentry get hpa keda-hpa-ingest-consumer-events
```

### 3.2. S3 filestore (Yandex Object Storage)

Для хранения артефактов (debug-символы, source maps, blob-ы загрузок) в `values_sentry.yaml` должен быть указан S3-бэкенд:

```yaml
filestore:
  backend: s3
```

По умолчанию чарт Sentry хранит артефакты на локальной ФС (`/var/lib/sentry/files`) с PVC в режиме **RWO** (ReadWriteOnce). RWO-том доступен только одному поду (обычно `sentry-web`); taskworker-ы на шаге `assemble` debug-файлов не находят blob-ы → `FileNotFoundError` / `internal server error` в UI. S3-бэкенд доступен всем подам одновременно и решает эту проблему.

### 3.2.1. S3 nodestore (Yandex Object Storage)

Nodestore — это сырые события, которые Sentry читает при открытии issue. Он лежит в отдельном бакете Object Storage.

Terraform (`terraform/s3.tf`) создаёт:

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

`installViaInitContainer` ставит `getsentry/sentry-nodestore-s3` в поды при старте. Это официальный код Sentry (тот же пакет, что в `getsentry/self-hosted`), но без коммерческой поддержки: README плагина прямо это оговаривает. Пакет ставится из ветки `main`, поэтому после пересборки пода версия может измениться. Для продакшена надёжнее `installViaInitContainer: false` и свой image Sentry с пином на commit/тег: init-контейнер тянет пакет с GitHub при каждом старте пода.

`object_sharding` чарт через values не передаёт. Он включён в `config.sentryConfPy`: плагин раскладывает ключи как `nodestore/<id[:2]>/<id[2:6]>/<id[6:]>`. Без шардинга 100M+ объектов оказываются в плоском пространстве имён — листинг бакета и консоль становятся нерабочими, а поменять раскладку можно только перезаписью всех объектов.

**Удаление по возрасту делает lifecycle, а не Sentry.** У плагина `cleanup()` — no-op, пока не включён `delete_through`; `delete_through` чистит PostgreSQL, а не бакет. Поэтому срок хранения задаётся правилом бакета. Оно на день длиннее `sentry.cleanup.days`: Sentry успевает удалить строки событий из PostgreSQL, и детали ещё существующих событий не начинают отдавать 500. Lifecycle применяется асинхронно (в течение суток), фактический ретеншн — `days + 1…2`.

`SENTRY_NODESTORE = "sentry_nodestore_s3.S3PassthroughDjangoNodeStorage"` пишется в `sentry.conf.py`; проверить после установки:

```bash
kubectl -n sentry get configmap sentry-sentry -o jsonpath='{.data.sentry\.conf\.py}' | grep -A5 SENTRY_NODESTORE
```

**Cleanup.** Отдельный CronJob чарта (`sentry.cleanup`) чистит PostgreSQL, файлы и nodestore. В шаблоне заданы `activeDeadlineSeconds: 7200`, `concurrencyPolicy: Forbid` и `days` = `var.sentry_cleanup_days`: с дефолтными 100 секундами job убивается по `DeadlineExceeded` ещё до полезной работы.

### 3.3. Kafka на Strimzi

Kafka живёт в том же кластере через [Strimzi](https://strimzi.io/). Манифесты — в [k8s/strimzi/](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/tree/main/k8s/strimzi):

| Файл | Что создаёт |
|------|-------------|
| `kafka.yaml` | `KafkaNodePool` controller (3 реплики, 10 GiB) и broker (3 реплики, 100 GiB), `Kafka` в режиме KRaft: listener `sasl:9092` (SASL_PLAINTEXT + SCRAM-SHA-512), `default.replication.factor=3` (а также `offsets.topic.replication.factor=3` и `transaction.state.log.replication.factor=3`), `min.insync.replicas=2`, ограниченное хранение (`log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию), Kafka Exporter |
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
  --version 1.4.0 \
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

> **Реплики по зонам.** В `Kafka` задан `rack.topologyKey: topology.kubernetes.io/zone`, то есть `broker.rack`. Без него Kafka раскладывает реплики партиций случайно и может положить все три копии в одну зону: `default.replication.factor=3` при этом не защищает от отказа зоны. Раскладку и RF проверяет `scripts/audit-kafka-topics.sh` (RF=3, ISR>=2, under-replicated=0), запускать после установки и после изменения топиков.

> **Число партиций.** Дефолт задан явно (`num.partitions: 6`), чтобы новые топики не получали одну партицию. Партиции — это только потолок параллелизма консьюмеров, поэтому топики делятся на три группы: `ingest-events` — 48, `events` и `snuba-commit-log` — 24, `transactions` и `snuba-transactions-commit-log` — 12 (там упирается масштабирование, см. §12); топики с одним консьюмером (`outcomes`, `outcomes-billing`, `cdc`, `snuba-queries`, `scheduled-subscriptions-*`, `*-subscription-results`, `group-attributes`, `ingest-attachments`) — 1–2; остальное — дефолт 6. Всё это в `topicOverrides` в `terraform/templatefile.tf`.
>
> **Партиции уменьшать нельзя.** Kafka не умеет урезать число партиций, а `topicctl apply` (Job `sentry-kafka-provisioning`) на таком расхождении падает с `ErrFewerPartitions` — намеренно, чтобы не пересоздавать топик и не терять данные. Поэтому «меньше 6» применяется только к новому топику: на уже собранном стенде у него останется прежнее число партиций. Сохранность данных от числа партиций не зависит — копий всегда `replicationFactor = 3`.

> **Хранение в Kafka ограничено.** Топики не хранятся неделю (дефолт Kafka): в `kafka.yaml` заданы `log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию и сегмент 128 MiB. Kafka — транзитный буфер перед ClickHouse, а демо-клиенты шлют события круглосуточно: без этих лимитов тома брокеров переполнялись за ~17 часов, брокеры падали с `No space left on device`, и вместе с ними ложился весь ingest Sentry.

4. Метрики Kafka в VictoriaMetrics (после §2):

```bash
kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml
kubectl -n vmks get vmpodscrape
```

### 4. Kafka credentials (Secret для внешнего Kafka)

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

### 4.1. PostgreSQL credentials (Secret для Managed PostgreSQL)

Пароль Managed PostgreSQL генерирует Terraform (`terraform/postgresql-managed.tf`), а файл Secret `k8s/managed-pg-credentials.yaml` — из шаблона `k8s/managed-pg-credentials.yaml.tpl` (`terraform/templatefile.tf`). Готовый файл в репозиторий не входит: он создаётся при `terraform -chdir=terraform apply` и перечислен в `.gitignore`. После применения Terraform:

```bash
kubectl create namespace sentry
kubectl apply -f k8s/managed-pg-credentials.yaml
```

### 4.2. Redis credentials (Secret для Managed Valkey)

Redis — внешний Yandex Managed Valkey (`terraform/redis-managed.tf`), сабчарт Redis в кластере выключен. Чарт читает пароль из Secret `managed-redis-credentials`, ключ `redis-password` (`externalRedis.existingSecretKey` в values). Файл Secret генерирует Terraform:

```bash
kubectl apply -f k8s/managed-redis-credentials.yaml
```

Секрет нужен **до** `helm upgrade --install sentry`, иначе поды упадут на отсутствующем Secret.

### 5. Установка Sentry

**Порядок зависимостей.** Redis — внешний Yandex Managed Valkey (`externalRedis`, §4.2), PostgreSQL — внешний Yandex Managed PostgreSQL (`externalPostgresql`), а **ClickHouse работает в k8s через clickhouse-operator** (namespace `clickhouse`, `externalClickhouse` в [values_sentry.yaml.tpl](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/values_sentry.yaml.tpl)). Kafka по умолчанию внешняя по отношению к чарту — это Strimzi в namespace `kafka` (§3.3); встроенный Kafka включается переменной `sentry_incluster_kafka_enabled`. Сначала выполните **§0** (ClickHouse Operator + Keeper + ClickHouseInstallation), **§1–§2** (Prometheus CRD + VictoriaMetrics), **§3** (KEDA), **§3.3** (Strimzi Kafka), **§4** (Kafka credentials из Secret'а User Operator'а), **§4.1** (PostgreSQL credentials), **§4.2** (Redis credentials), затем команду ниже.

Установка с `values_sentry.yaml` (генерируется из [values_sentry.yaml.tpl](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/values_sentry.yaml.tpl) через `terraform -chdir=terraform apply`): в файле заданы параметры ClickHouse из k8s-сервиса.

```bash
kubectl create namespace sentry
helm repo add sentry https://sentry-kubernetes.github.io/charts
helm repo update
helm upgrade --install sentry sentry/sentry --version 37.1.1 -n sentry \
  -f values_sentry.yaml --timeout=7200s --create-namespace
```

**Устанавливается долго:** первый `helm upgrade --install` часто занимает 20–40 минут.

После установки зайдите в Sentry в браузере по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik (получите IP командой `terraform -chdir=terraform output -raw ingress_public_ip`):

```bash
echo "http://sentry.$(terraform -chdir=terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

**Relay** и **taskbroker** отдельно не настраиваются. Taskbroker работает на
SQLite: перевести его на PostgreSQL в текущей конфигурации нельзя. Чарт
требует прямое подключение к primary и не допускает PgBouncer в
transaction-режиме, а Managed PostgreSQL отдаёт подключения через порт 6432 с
`pooling_mode = "TRANSACTION"`
([postgresql-managed.tf](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/terraform/postgresql-managed.tf)).
Для перехода понадобится прямой доступ к primary и поднятый `max_connections`:
каждая реплика открывает 128 соединений, migrate Job — ещё 64.

#### Автоскейлинг ingest-consumer-events (KEDA ScaledObject)

После установки Sentry, KEDA (§3) и скрейпов Kafka (§6.1) примените манифест [k8s/keda-ingest-consumer-events.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/keda-ingest-consumer-events.yaml) — `ScaledObject` для `sentry-ingest-consumer-events` с триггером по Kafka lag:

```bash
kubectl apply -f k8s/keda-ingest-consumer-events.yaml
```

- **minReplicaCount:** 1, **maxReplicaCount:** 24 (48 партиций ÷ 2 процесса на под)
- **Триггер Kafka:** `kafka_consumergroup_lag{consumergroup="ingest-consumer", topic="ingest-events"}` — метрику отдаёт Kafka Exporter Strimzi, читается из vmselect (§6.1). Порог `5000`, activation-порог `500`
- **Второй триггер:** CPU, 80% utilization
- **pollingInterval / cooldownPeriod:** не заданы намеренно: KEDA 2.21 применяет их только при `minReplicaCount: 0`, а с `minReplicaCount: 1` они инертны и дают предупреждение при `kubectl apply`. В манифесте задано поведение HPA: `scaleUp.stabilizationWindowSeconds: 0` и `scaleDown.stabilizationWindowSeconds: 300`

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

> Триггер по группе `taskworker-ingest` в ScaledObject для ingest-consumer не ставится: это следующее звено конвейера. С Sentry 36 топик читает `sentry-taskbroker-ingest` (consumer group `taskworker-ingest`), а воркерам задачи уходят по gRPC, поэтому по этой группе скейлится отдельный ScaledObject — [k8s/keda-taskworker.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/keda-taskworker.yaml) (§3).

### 6. Мониторинг Sentry (Prometheus exporter)

После установки Sentry (**§5**) и VictoriaMetrics K8s Stack (**§2**) поднимите [sentry-prometheus-exporter](https://github.com/italux/sentry-prometheus-exporter) ([манифест](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/sentry-prometheus-exporter.yaml)): метрики на порту **9790**, путь `/metrics/`.

> Токен можно выпустить и без UI — прямо в базе Sentry через `sentry shell` (так же делает [scripts/deploy-demo.sh](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/scripts/deploy-demo.sh)); UI-шаг ниже нужен, если хочется видеть интеграцию в списке.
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

> **Скоупы экспортёра — только чтение, и демо-скрипту они не подходят.** [scripts/deploy-demo.sh](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/scripts/deploy-demo.sh) (§8) создаёт проекты и DSN, ему нужны `org:write` и `project:write`. Скрипт проверяет `access` токена и, если прав на запись нет, выпускает отдельный токен в Secret `sentry-demo-token`; `sentry-auth-token` остаётся read-only для экспортёра.

3. Импортируйте дашборд [dashboard/sentry-issues-events-overview.json](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/dashboard/sentry-issues-events-overview.json) в Grafana (`Dashboards → New → Import`).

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

# 5. Метрики видны в VictoriaMetrics (vmselect)
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
curl -s "http://vmselect.${LB_IP}.sslip.io/select/0/prometheus/api/v1/query?query=sentry_open_issue_events" | python3 -m json.tool
```

> **Стоимость сбора метрик растёт с числом проектов.** Экспортёр делает по
> запросу в API Sentry на каждый проект, окружение и окно issue (1h, 24h, 14d),
> плюс отдельный запрос `current-release` на **каждый** открытый issue. На
> стенде после нагрузочного теста (`perf-1`…`perf-N`, по 100 открытых issue на
> проект) сбор занимает минуты: экспортёр упирается в `scrapeTimeout` (600s) и
> Grafana показывает `No data`, а при исчерпании памяти экспортёр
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
> В манифесте заданы лимиты (1 vCPU / 1Gi), а gunicorn запускается одним
> воркером с одним thread (`--workers 1 --threads 1 --timeout 900`): каждый
> воркер собирает метрики сам, и несколько воркеров означают несколько
> параллельных обходов API.

### 6.1. Мониторинг Strimzi Kafka в Grafana

Метрики Kafka снимаются прямо с подов Strimzi, без Yandex Monitoring:

- **JMX Prometheus Exporter** (`:9404`, конфиг [k8s/strimzi/kafka-metrics-configmap.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/strimzi/kafka-metrics-configmap.yaml)) — брокеры и контроллеры;
- **Kafka Exporter** (`:9404`, `kafkaExporter` в [k8s/strimzi/kafka.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/strimzi/kafka.yaml)) — лаг и offsets консьюмер-групп;
- **Cluster Operator** — состояние кластера.

Скрейпы описаны в [k8s/strimzi/vmscrape-kafka.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/strimzi/vmscrape-kafka.yaml). Снимаем по подам (`VMPodScrape`), а не по сервисам: JMX-порт `9404` есть у подов, но сервис `*-brokers` его не публикует.

1. Примените скрейпы (namespace `vmks`, где работает VMAgent):

```bash
kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml
kubectl -n vmks get vmpodscrape
```

2. Проверьте, что метрики доходят:

```bash
curl -s "http://vmselect-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8481/select/0/prometheus/api/v1/query?query=kafka_consumergroup_lag" | jq '.data.result | length'
```

Ожидаемые метрики: `kafka_server_*` (JMX), `kafka_consumergroup_lag` и `kafka_topic_partition_current_offset` (Kafka Exporter), `strimzi_*` (оператор).

3. Для лага достаточно запроса `sum by (consumergroup) (kafka_consumergroup_lag)`. В дашборде Sentry (`dashboard/sentry-issues-events-overview.json`) есть панели Kafka: under-replicated partitions (`sum by (topic) (kafka_topic_partition_under_replicated_partition)`), минимальный ISR (`min by (topic) (kafka_topic_partition_in_sync_replica)`), replication factor (`max by (topic) (kafka_topic_partition_replicas)`) и размер лога по топикам (`sum by (topic) (kafka_log_log_size)`).

> Сервисный аккаунт `monitoring-viewer-sa` и API-ключ остались в Terraform ([monitoring.tf](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/terraform/monitoring.tf), [docs/yc-monitoring-auth.md](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/docs/yc-monitoring-auth.md)) — их можно переиспользовать для метрик других managed-сервисов Yandex Cloud.

### 6.2. Мониторинг ClickHouse Operator в Grafana

После установки clickhouse-operator (**§0.1**) и VictoriaMetrics K8s Stack (**§2**) подключите scrape метрик operator'а.

Operator expose-ит Prometheus-метрики на порту **8888**. Манифест [k8s/vmscrape-clickhouse-operator.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/vmscrape-clickhouse-operator.yaml) создаёт `VMServiceScrape` в namespace `vmks` (где работает `VMAgent` из §2).

```bash
kubectl apply -f k8s/vmscrape-clickhouse-operator.yaml
```

Проверка:

```bash
kubectl -n vmks get vmservicescrape clickhouse-operator
```

Импортируйте дашборд ClickHouse Operator в Grafana (`Dashboards -> New -> Import`, загрузите JSON-файл, datasource — Prometheus/VictoriaMetrics). JSON-файл дашборда: [Altinity_ClickHouse_Operator_dashboard.json](https://github.com/Altinity/clickhouse-operator/blob/main/grafana-dashboard/Altinity_ClickHouse_Operator_dashboard.json) — показывает состояние оператора: количество CR, reconcile latency, количество managed ClickHouseInstallation.

### 6.3. Метрики самого ClickHouse

Встроенный Prometheus-endpoint ClickHouse включён в `k8s/clickhouse/clickhouse-installation.yaml` (`spec.configuration.settings`, порт **9363**). Отдельный Service [k8s/clickhouse-prometheus-service.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/clickhouse-prometheus-service.yaml) публикует этот порт: оператор Altinity не добавляет 9363 в свои headless-сервисы, а `VMServiceScrape` ищет порт по имени.

```bash
kubectl apply -f k8s/clickhouse-prometheus-service.yaml
kubectl apply -f k8s/vmscrape-clickhouse-server.yaml
```

Проверка — в VictoriaMetrics должны появиться метрики со всех трёх реплик:

```bash
curl -s "http://vmselect.${LB_IP}.sslip.io/select/0/prometheus/api/v1/label/__name__/values" \
  | python3 -c 'import json,sys; print([n for n in json.load(sys.stdin)["data"] if n.startswith("ClickHouse")][:5])'
```

### 6.4. Второй дашборд Sentry на плагине `grafana-sentry-datasource`

Экспортёр из **§6** отдаёт метрики в формате Prometheus: их видно в VictoriaMetrics, но у них есть цена — обход всех проектов организации и отдельный запрос `current-release` на каждый открытый issue. Если нужны цифры «как в Sentry» (сколько issue, сколько событий за интервал, разрез событий по проекту, релизу и outcome), второй дашборд берёт их напрямую из API Sentry через официальный плагин Grafana Labs [grafana-sentry-datasource](https://github.com/grafana/sentry-datasource).

Плагин ставится чартом Grafana: в `vmks-values.yaml.tftpl` задан `grafana.plugins: [grafana-sentry-datasource]`, а чарт поднимает контейнер с `GF_PLUGINS_PREINSTALL_SYNC` и сам скачивает плагин при старте. Отдельный образ и `kubectl cp` не нужны.

> Плагин добавляет Grafana второй источник данных. Устанавливать его в уже работающую Grafana можно обычным `helm upgrade`: у Grafana зональный RWO-том, поэтому в чарте включена стратегия `Recreate` (см. `vmks-values.yaml.tftpl`). Без неё новый под встаёт на другой узел, не может приаттачить PVC и висит в `Init:0/1` с `Multi-Attach error`.

1. Проверьте, что плагин установился:

```bash
kubectl -n vmks exec deploy/vmks-grafana -c grafana -- \
  ls /var/lib/grafana/plugins
```

2. Создайте источник данных **Sentry** (`Connections → Data sources → Add data source → Sentry`) и заполните поля:

| Поле | Значение |
| --- | --- |
| **URL** | `http://sentry-web.sentry.svc.cluster.local:9000` — Grafana ходит в Sentry внутри кластера, внешний адрес через sslip.io не нужен |
| **Organization slug** | `sentry` — столько же, сколько у `SENTRY_ORG` в [scripts/deploy-demo.sh](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/scripts/deploy-demo.sh) |
| **Auth token** | токен из §6 с правами **Read** на Organization, Project, Issue & Event |

Токен экспортёра подходит: плагин только читает. Поле URL и slug можно задать и провижинингом — `jsonData.url`, `jsonData.orgSlug`, `secureJsonData.authToken`, `type: grafana-sentry-datasource`.

3. Нажмите **Save & test**. Ожидаемый ответ — `1 projects found` (или больше, если проектов несколько): плагин проверяет доступ к организации, список проектов и окружений.

4. Импортируйте дашборд [dashboard/sentry-issues-events-via-datasource.json](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/dashboard/sentry-issues-events-via-datasource.json) (`Dashboards → New → Import`). В нём три переменные: источник данных, `project` и `environment` — обе заполняются из API Sentry.

Чем два дашборда отличаются:

| Критерий | `sentry-issues-events-overview.json` (экспортёр) | `sentry-issues-events-via-datasource.json` (плагин) |
| --- | --- | --- |
| Источник | VictoriaMetrics: метрики уже записаны | API Sentry на каждый refresh панели |
| Запросов на обновление | 1 PromQL на панель | 1 HTTP в `sentry-web` на панель |
| Нагрузка на Sentry | раз в `scrape_interval` (300 с) | при каждом refresh дашборда |
| История | retention VictoriaMetrics | retention Snuba/ClickHouse |
| Алерты | vmalert | Grafana alerting |
| Если `sentry-web` недоступен | показывает последние записанные значения | панели пустые |
| Метка `release` на issue | есть, ценой 2400 запросов из 2546 | нет |
| Ресурсы в кластере | 0.2 vCPU / 1Gi под экспортёр | 0, только Grafana |

**Когда какой смотреть.** Экспортёр — для алертов, истории за недели и когда Sentry нагружен: он не ходит в API на каждый refresh. Плагин — когда нужны цифры Sentry «как в UI» (сколько issue, сколько событий Sentry принял и отбросил, разрез событий по проекту и релизу) и когда важна свежесть: он видит событие сразу, а не через `scrape_interval`. Экспортёр при этом остаётся включённым: плагин его не заменяет, а дополняет.

Соответствие панелей (проверено на стенде 15.12.2026, Sentry 26.11.0, плагин 2.2.12):

| Панель в `sentry-issues-events-overview.json` (экспортёр) | Что получилось на плагине |
| --- | --- |
| `sentry_open_issue_events` — сумма open issue events за окно | `issues` с `is:unresolved`: число строк ответа + трансформация `groupBy` по `Status`. Семантика другая: строки, а не сумма событий; число упирается в `issuesLimit` (10000) |
| `rate(sentry_events_total[30m])` — события в секунду | `statsV2`, `sum(quantity)`, `category error`, без `groupBy`: события за часовой интервал в том виде, как их считает Sentry |
| События в новых issue за 24 ч | **Не воспроизводится.** Тип `eventsStats` на Sentry 26.11 возвращает нули: Sentry больше не пишет в legacy `events` (в ClickHouse только `errors_*` и `eap_items_*`), а фикс для нового dataset — upstream PR [#777](https://github.com/grafana/sentry-datasource/pull/777) — ещё не влит в 2.2.12 |
| New issues by release — гистограмма | **Не воспроизводится** как issue: Issues API не отдаёт release у issue. В дашборде есть «Events by release» — это **события** по релизам (`events` + `groupBy release`, `eventsLimit` 1000) |
| New issues by project — временной ряд числа открытых issue | Временного ряда нет: плагин отдаёт только список issue. В дашборде — таблица «Open issues by project» (`groupBy Project.Slug`), срез на момент refresh |
| New issues by environment — график | **Не воспроизводится**: у issue нет environment. Ближайшее — фильтр `environment` в template-переменной дашборда |
| Events by project — график | `statsV2` с `groupBy project` серии не отдаёт (только `totals`, без `intervals`), поэтому разрез — `events` + `groupBy project`, `eventsLimit` 1000 |
| Events by project — счётчик `sum(quantity)`, `category error` | `statsV2` без `groupBy` даёт общий счёт; разрез по `outcome` (`accepted`, `filtered` и т.д.) работает и на экспортёре такого разреза нет |
| Kafka: 4 панели | **Не воспроизводятся**: плагин про Kafka ничего не знает, панели остаются только в дашборде на экспортёре |

**Почему в дашборде нет панелей Events Stats.** В плагине 2.2.12 запросы типов `events` и `eventsStats` собирают URL к `/api/0/organizations/{org}/events/` и `/events-stats/` **без параметра `dataset`**, поэтому Sentry отвечает из своего дефолта — dataset `discover`. Sentry 26 выводит значения `discover`, `transactions` и `events` из этих эндпоинтов: с 03.12.2026 идут brownout-окна, в которые запросы падают, а вне окон `discover` по новым событиям отдаёт нули — события лежат в новых датасетах (`errors`, EAP). На стенде это видно по `executedQueryString`: `.../events-stats/?query=...` без `dataset`, ответ — 289 точек по нулям при 25 реальных событиях в ClickHouse (`errors_local`).

Исправление — upstream PR [grafana/sentry-datasource#777](https://github.com/grafana/sentry-datasource/pull/777) «Fix Events and Events Stats queries failing when Sentry retires the discover dataset». Он добавляет `dataset=errors` в оба билдера запросов; для запросов по ошибкам `errors` возвращает те же строки, что раньше отдавал `discover`. PR открыт с 10.12.2026, входит в работу по issue [#754](https://github.com/grafana/sentry-datasource/issues/754) и **в релиз 2.2.12 не входит** — поэтому панелей на `eventsStats` в дашборде нет: они показывали бы нули.

Зачем он нужен именно нам: без него в плагине не работают временные ряды «события в новых issue», «события по проектам» и «события по релизам» — только списки (`events`) и счётчики Sentry (`statsV2`). Когда фикс выйдет в релиз (или если поставить патченный билд `v2.2.12-prodex.1`, который упоминается в PR), эти панели можно включить и получить полноценные ряды вместо таблиц с `eventsLimit`. Отдельно в PR оговорено: запросы по транзакциям (`event.type:transaction` через Events) перестанут возвращать строки — для них нужен тип `Spans`, он в плагине уже есть.

Проверить, какой dataset реально использован, можно по инспектору запроса в Grafana или по `meta.dataset` в ответе Sentry: `discover` — запрос уйдёт в нули, `errors` — вернёт события.

Наблюдения по стоимости и времени (панель за 24 ч, `eventsLimit` как в дашборде):

| Панель | Время ответа | Что видно на стенде |
| --- | --- | --- |
| Issues (`is:unresolved`, лимит 10000) | 0.5–0.7 с | 2 issue (15 и 10 событий) |
| StatsV2 (`sum(quantity)`, `category error`) | 0.25–0.35 с | 25 событий за 24 ч |
| StatsV2 (`groupBy outcome`) | 0.3 с | `accepted` — все 25 |
| Events (`eventsLimit` 100) | 0.25–0.3 с | 25 событий, поля `id`, `message`, `project`, `release` |
| Events (`eventsLimit` 1000) | 0.3 с | до 1000 строк, дальше — обрезка выборки |

Каждый запрос — отдельный HTTP в `sentry-web`: в логах Grafana `queryData` занимает 0.1–0.5 с при 25 событиях в базе. С ростом числа событий плагин платит за `eventsLimit` и агрегации Sentry, а экспортёр — за число проектов и открытых issue (см. §6).

Что важно помнить:

- плагин ходит в API Sentry, а не в VictoriaMetrics, поэтому его данные не переживают очистку событий в Sentry (`nodestore` в S3 и ClickHouse) и не годятся для истории за месяцы — это работа экспортёра;
- тип `eventsStats` в плагине 2.2.12 на Sentry 26.11 отдаёт нули (Sentry перешёл на новый dataset `errors`/EAP), поэтому в дашборде его нет; когда [PR #777](https://github.com/grafana/sentry-datasource/pull/777) выйдет в релиз, панели «события по проектам и релизам» можно будет сделать полноценными временными рядами;
- у `statsV2` с `groupBy project` нет `intervals` — только `totals`, поэтому разрез по проектам в дашборде идёт через `events` + `groupBy` и ограничен `eventsLimit` 1000;
- панели `Total number of New Issues` и `Open issues (list)` показывают одно и то же с разной детализацией: первая — счётчик, вторая — список, по которому видно, что именно считается.

Проверка после установки — плагин зарегистрирован, datasource отвечает, панели не пустые:

```bash
# плагин скачивается при старте Grafana: версия в логе
kubectl -n vmks logs deploy/vmks-grafana -c grafana | grep -i sentry-datasource | tail -3

# datasource: ожидается "plugin health check successful. N projects found."
kubectl -n vmks port-forward svc/vmks-grafana 3000:80 &
GPASS=$(kubectl -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d)
curl -s -u "admin:${GPASS}" http://localhost:3000/api/datasources/uid/sentry/health
```

Если datasource ещё не создан, его можно завести через API (так проверялся стенд):

```bash
TOKEN=$(kubectl -n sentry get secret sentry-auth-token -o jsonpath='{.data.token}' | base64 -d)
cat <<JSON > /tmp/sentry-ds.json
{"name":"Sentry","type":"grafana-sentry-datasource","uid":"sentry","access":"proxy",
 "url":"http://sentry-web.sentry.svc.cluster.local:9000",
 "jsonData":{"url":"http://sentry-web.sentry.svc.cluster.local:9000","orgSlug":"sentry"},
 "secureJsonData":{"authToken":"${TOKEN}"}}
JSON
curl -s -u "admin:${GPASS}" -H 'Content-Type: application/json' \
  -X POST http://localhost:3000/api/datasources -d @/tmp/sentry-ds.json
```

Импорт дашборда из файла — через UI (`Dashboards` -> `New` -> `Import`) либо `POST /api/dashboards/import`. Блока `__inputs` в JSON нет: `${DS_SENTRY}` — templating-переменная типа `datasource` с плагином `grafana-sentry-datasource`; после импорта выберите в ней datasource `sentry` (плагин должен быть установлен).

### 7. Доступ к Sentry

Sentry доступен через [Traefik](https://traefik.io/) по адресу, сформированному через sslip.io из публичного IP балансировщика. Получите IP и сформируйте URL:

```bash
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
echo "http://sentry.${LB_IP}.sslip.io"
```

> Sentry публикуется не стандартным `Ingress`, а `IngressRoute` (`traefikIngressRoute.enabled` в `values_sentry.yaml`): ingest (`/api/<project>/…`, `/api/store`, `/api/0/relays`) должен уходить в `relay`, остальное — в `web`, а в `Ingress` регэкспы не выразить. Grafana и vmselect остаются обычными `Ingress` с классом `traefik`.

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Собственная DNS-зона не нужна: имя `sentry.<IP>.sslip.io` автоматически резолвится в IP балансировщика Traefik.

Убедитесь, что `LoadBalancer` Traefik получил внешний IP, совпадающий с `terraform -chdir=terraform output -raw ingress_public_ip`:

```bash
kubectl -n traefik get svc traefik
```

### 8. Демо-клиенты Sentry

Два HTTP-сервиса (Python / FastAPI и Node.js / Express) с одинаковыми маршрутами для проверки self-hosted Sentry: исключения, сообщения, транзакции, breadcrumbs, контекст.

> 📋 Полная сводка возможностей Sentry и их реализации в проекте — в [docs/sentry-capabilities.md](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/docs/sentry-capabilities.md). Там же — рекомендуемый порядок внедрения новых фич.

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

DSN создаётся автоматически: `scripts/deploy-demo.sh` заводит проекты `demo-python` и `demo-node` в Sentry, выпускает для них ключи и кладёт DSN в Secret'ы `sentry-dsn-python` (namespace `demo-python`) и `sentry-dsn-node` (namespace `demo-nodejs`). Образы демо-клиентов уже собраны в `ghcr.io/patsevanton/sentry-v37-yc-k8s-elastic` workflow `.github/workflows/docker.yml` с тегами `demo-python-<semver>`, `demo-node-<semver>` и `-latest`; в манифестах указан `demo-python-1.68.0` / `demo-node-1.68.0`, публичных registry-креденшелов не требуется.

Если нужно указать свои проекты вручную: **Settings → Client Keys**, DSN должен указывать на **доступный из кластера** хост Sentry.

#### Запуск в Kubernetes

Одна команда из корня репозитория:

```bash
./scripts/deploy-demo.sh
```

Скрипт берёт `SENTRY_URL` из `terraform -chdir=terraform output -raw sentry_url`, находит или создаёт API-токен Sentry (Secret `sentry/sentry-demo-token`), создаёт проекты и DSN, применяет Deployment и Service демо-клиентов, ждёт rollout и проверяет, что issues появились.

Переменные: `SENTRY_URL`, `SENTRY_ORG` (по умолчанию `sentry`), `SENTRY_TEAM` (`sentry`), `DEMO_NAMESPACE_PYTHON` (по умолчанию `demo-python`), `DEMO_NAMESPACE_NODE` (`demo-nodejs`). Namespace'ы в манифестах демо записаны как плейсхолдеры `${DEMO_NAMESPACE_PYTHON}` / `${DEMO_NAMESPACE_NODE}`; и `deploy-demo.sh`, и `bootstrap-sentry-projects.sh` подставляют их через `envsubst`, поэтому переопределение действительно переносит и Secret'ы, и Deployment/Service.

Ручной вариант (если нужно только обновить DSN):

```bash
SENTRY_HOST="sentry.$(terraform -chdir=terraform output -raw ingress_public_ip).sslip.io"
export DEMO_NAMESPACE_PYTHON=demo-python DEMO_NAMESPACE_NODE=demo-nodejs
for f in demo/demo-nodejs/namespace.yaml demo/demo-python/namespace.yaml \
  demo/demo-nodejs/deployment-node.yaml demo/demo-nodejs/service.yaml \
  demo/demo-python/deployment-python.yaml demo/demo-python/service.yaml; do
  envsubst '${DEMO_NAMESPACE_PYTHON} ${DEMO_NAMESPACE_NODE}' <"$f" | kubectl apply -f -
done
kubectl create secret generic sentry-dsn-node -n "${DEMO_NAMESPACE_NODE}" \
  --from-literal=dsn="http://YOUR_SENTRY_DSN_NODE@${SENTRY_HOST}/PROJECT_ID"
kubectl create secret generic sentry-dsn-python -n "${DEMO_NAMESPACE_PYTHON}" \
  --from-literal=dsn="http://YOUR_SENTRY_DSN_PYTHON@${SENTRY_HOST}/PROJECT_ID"
```

Переменная `DEMO_AUTO_EXCEPTION_INTERVAL_SEC` в манифестах demo (и при локальном запуске) задаёт интервал автоматической отправки исключений в Sentry; `0` отключает. По умолчанию 5 реплик × 1 событие в секунду на клиент — это готовый поток событий для проверки KEDA и ingest. Откройте проект в Sentry и убедитесь, что появились issues и (при включённом performance) транзакции.

### 9. Chaos Mesh (Fault Injection для тестирования устойчивости)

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

- [k8s/chaos/kill-sentry-web.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-web.yaml) — убийство пода `sentry-web` каждые 5 минут (`Schedule` + `PodChaos`)
- [k8s/chaos/delay-clickhouse.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/delay-clickhouse.yaml) — задержка сети 200ms из namespace `sentry` в ClickHouse на 5 минут (`NetworkChaos`)
- [k8s/chaos/kill-kafka-broker.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-kafka-broker.yaml) — убийство одного брокера Strimzi каждые 10 минут (`Schedule` + `PodChaos`); кластер держит `default.replication.factor=3`, `min.insync.replicas=2` и PDB `minAvailable: 2`, потери данных нет
- [k8s/chaos/kill-redis-master.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-redis-master.yaml) — убийство master Redis каждые 10 минут (`Schedule` + `PodChaos`); сценарий для in-cluster Redis (`redis_enabled = true`); реплика не спасает: она пингует master по DNS и перезапускается вместе с ним, а Sentry подключён только к сервису master (`appendfsync everysec` теряет до секунды AOF, но relay ~70 секунд не мог писать события — SDK их ретраил)
- [k8s/chaos/kill-sentry-relay.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-relay.yaml) — убийство одного пода `sentry-relay` каждые 5 минут (`Schedule` + `PodChaos`); relay — точка приёма событий от SDK
- [k8s/chaos/partition-sentry-postgres.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/partition-sentry-postgres.yaml) — разрыв сети из namespace `sentry` к хостам Managed PostgreSQL на 5 минут (`NetworkChaos` + `externalTargets`); хосты уникальны для стенда, их надо заменить
- [k8s/chaos/stress-snuba-api.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/stress-snuba-api.yaml) — CPU-нагрузка 80 % на одном поде `snuba-api` 5 минут (`StressChaos`); под остаётся `Ready`, деградация только по времени ответа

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

`TimeChaos` в набор не вошёл: он рапортует `AllInjected`, но метки времени в
логах `sentry-web` совпадают с хостом. Это не баг стенда: Linux time namespace
виртуализует только `CLOCK_MONOTONIC` и `CLOCK_BOOTTIME`, а `CLOCK_REALTIME`
(настенное время, которым подписываются логи и события) в namespace не
переносится — см. [time_namespaces(7)](https://man7.org/linux/man-pages/man7/time_namespaces.7.html).
`TimeChaos` сдвигает monotonic/boottime-offset, поэтому задержки и таймауты в
процессе он проверяет, а «часы в логах» — нет. Эксперимент с `TimeChaos`
имеет смысл только если приложение читает monotonic-clock; для Sentry это не
так, поэтому пример в `k8s/chaos/` не добавлен.

Проверять `kubectl -n chaos-mesh get podchaos,networkchaos,stresschaos,timechaos,schedule` после прогона: `Schedule` остаётся и стреляет снова, разовые объекты надо удалять.

**Результаты прогона 31.12.2026 (стенд A/D/F).** Вместо `Schedule` создавались разовые объекты с теми же селекторами; после проверки все удалены:

- `pod-kill` `sentry-web` — HTTP 503 около 20 с, новый под Ready и HTTP 302 через 25 с;
- `pod-kill` `sentry-relay` — единственный под пересоздан, Ready через ~20 с, события продолжили приниматься;
- `pod-kill` брокера Kafka — `under-replicated partitions` 1 → 0 за ~35 с, без потери топиков, `audit-kafka-topics.sh` после теста пройден;
- `delay-clickhouse` (200 мс, 5 мин) — `AllInjected` → `AllRecovered`, приём событий не прерывался;
- `stress-snuba-api` (CPU 80 %, 5 мин) — под оставался Ready, HTTP и demo-эндпоинты отвечали, `AllRecovered`;
- `partition-sentry-postgres` (5 мин, все три хоста Managed PostgreSQL) — `AllInjected` → `AllRecovered`, после снятия HTTP 302, demo-эндпоинты 200.

`kill-redis-master` не запускался: на стенде Managed Valkey, а не in-cluster Redis.

### 10. Отказ зоны: тест устойчивости

Стенд занимает три зоны (`ru-central1-a`, `ru-central1-d`, `ru-central1-f`), по одной node group в каждой. Отказ зоны моделируется тремя способами:

- `--method stop` (по умолчанию) — остановка ВМ узла: `yc compute instance stop --id`. Гость гасится штатно, сокеты закрываются `FIN`/`RST`, клиент сразу видит обрыв. Проверяется сценарий «узел пропал»: managed node group пересоздаёт ВМ, поды возвращаются.
- `--method drop` — сетевая изоляция всей зоны через `iptables DROP`. На узлах зоны поднимается DaemonSet [k8s/chaos/zone-isolate-daemonset.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/zone-isolate-daemonset.yaml), который ставит `DROP` на `INPUT`, `OUTPUT` и `FORWARD` и снимает правила сам через `--drop-timeout`. Пакеты пропадают молча: клиент висит до сетевого или прикладного таймаута, kubelet теряет apiserver и узел уходит в `NotReady`. Это ближе к реальной потере зоны — именно в таких условиях проявляются ошибки автоматического переключения ([разбор на стенде Mindbox](https://habr.com/ru/companies/mindbox/articles/1114600/)).
- `--method nlb-disable` — отключение зоны на Network Load Balancer Traefik (`yc load-balancer nlb disable-zones`). Узлы и поды остаются живы, гаснет только доставка внешнего трафика на этом балансировщике: официально поддерживаемый облаком способ учений, без остановки ВМ и без firewall-мусора. Внутрикластерный трафик продолжает ходить, поэтому полной изоляции зоны метод не даёт — для неё остаются `stop` и `drop`.

Ни один режим не делает `drain`: поды не вытесняются, а теряют узел или внешний маршрут. Сценарий разрушительный — запускайте его только на одноразовом стенде.

**Раскладка по зонам.** Чтобы потеря зоны не уносила кворум, поды разведены жёстким `topologySpreadConstraints` по `topology.kubernetes.io/zone` (`whenUnsatisfiable: DoNotSchedule`, `maxSkew: 1`):

| Компонент | Манифест | Что даёт 1/1/1 |
|---|---|---|
| ClickHouse | [k8s/clickhouse/clickhouse-installation.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/clickhouse/clickhouse-installation.yaml) | три реплики одного шарда в трёх зонах, потеря зоны оставляет две |
| ClickHouse Keeper | [k8s/clickhouse/clickhouse-keeper-installation.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/clickhouse/clickhouse-keeper-installation.yaml) | кворум 2 из 3 переживает потерю зоны, а не остаётся с одним голосом |
| Kafka (брокеры и контроллеры) | [k8s/strimzi/kafka.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/strimzi/kafka.yaml) | по одному брокеру и контроллеру на зону; `min.insync.replicas=2` продолжает выполняться |

Ограничение жёсткое намеренно: на мягком `ScheduleAnyway` планировщик может собрать две реплики в одной зоне, и тогда отказ именно этой зоны роняет кворум. Раскладка действует при планировании — уже запущенные поды не переезжают. Применение манифестов меняет StatefulSet, и операторы перекатывают поды по одному; после переката проверьте `kubectl get pods -o wide`, что поды действительно разложены по зонам.

**Как запускать.** Проверку выполняет [scripts/test-zone-failure.sh](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/scripts/test-zone-failure.sh):

```bash
# интерактивно: покажет узел и спросит подтверждение
./scripts/test-zone-failure.sh --zone ru-central1-a

# без вопросов, для автоматизации
./scripts/test-zone-failure.sh --zone ru-central1-f --yes

# снять замер отказа и не ждать возврата узла
./scripts/test-zone-failure.sh --zone ru-central1-d --no-restore --yes

# сетевая изоляция всей зоны через iptables DROP (ближе к реальной потере зоны)
./scripts/test-zone-failure.sh --zone ru-central1-d --method drop --yes

# отключение зоны на NLB: узлы живы, гаснет только внешний трафик
./scripts/test-zone-failure.sh --zone ru-central1-a --method nlb-disable --yes
```

Перед прогоном скрипт делает preflight: раскладка ClickHouse, Keeper, Kafka
(брокеры и контроллеры) и `vmstorage` должна быть 1/1/1. На топологии 2/1/0
отказ зоны с двумя подами роняет кворум, и тест измеряет не то, поэтому
прогон останавливается до каких-либо действий. Флаг `--force` оставляет
только `WARN` — для осознанных экспериментов на «плохой» топологии.

| Флаг | По умолчанию | Что задаёт |
|---|---|---|
| `--zone` | — (обязателен) | зона, которая выводится из строя |
| `--method` | `stop` | способ отказа: `stop` — остановка ВМ узла, `drop` — `iptables DROP` на всех узлах зоны, `nlb-disable` — выключение зоны на NLB |
| `--force` | выключен | прогонять на топологии не 1/1/1, только `WARN` вместо остановки |
| `--node` | единственный узел зоны | конкретный узел для `--method stop`, если в зоне их несколько (`drop` изолирует всю зону) |
| `--drop-timeout` | `600` | сколько секунд держится изоляция в режиме `drop` |
| `--nlb` | автоопределение по IP | id балансировщика для `--method nlb-disable` |
| `--nlb-hold` | `180` | сколько секунд зона выключена на NLB |
| `--wait-timeout` | `1800` | сколько секунд ждать восстановления |
| `--stabilize-timeout` | `300` | сколько секунд после возврата узла ждать, пока ClickHouse снова 3/3, а Kafka — без under-replicated |
| `--poll-interval` | `10` | шаг опроса состояния |
| `--no-restore` | выключен | не ждать возврата узла, выйти после замера отказа |
| `--artifacts-dir` | `artifacts` | куда писать отчёты |
| `--load-rps` | `1` | темп нагрузочной пробы в Sentry, событий/с (`0` — выключить) |
| `--load-dsn` | Secret `demo-python` | DSN для пробы (иначе `SENTRY_DSN_PERF` или Secret демо-клиента) |
| `--yes` | выключен | не спрашивать подтверждение |

Скрипт делает шесть шагов: проверяет раскладку 1/1/1, снимает состояние компонентов, выводит зону из строя, ждёт `NotReady` и замеряет недоступность Sentry по HTTP, число живых реплик ClickHouse, кворум Keeper и готовых брокеров Kafka, ждёт восстановления и стабилизации данных (ClickHouse 3/3, Kafka без under-replicated), пишет отчёт. YC разрешает менять зоны NLB не чаще раза в две минуты, поэтому `--nlb-hold` по умолчанию 180 с, а `enable-zones` после ошибки сверяет `disable_zone_statuses`: если `--duration` уже истёк и зона вернулась сама, это не считается сбоем восстановления. В режиме `stop` зона выводится остановкой ВМ (`yc compute instance stop --id`) с принудительным уводом мастера PostgreSQL и Valkey из отключаемой зоны; в режиме `drop` — маркировкой узлов зоны (`chaos.patsevanton/zone-isolate=true`), DaemonSet ставит `DROP`, а через `--drop-timeout` снимает правила сам, после чего скрипт удаляет DaemonSet и метки; в режиме `nlb-disable` — `yc load-balancer nlb disable-zones`, а зона возвращается в балансировку через `trap` и в конце прогона.

**Расчётный и измеренный бюджет обнаружения отказа зоны.** Аннотации CCM на
сервисе Traefik (`terraform/k8s.tf`) задают проверку NLB явно: интервал 2 с, таймаут
1 с, порог unhealthy 3, порог healthy 2. Бюджет обнаружения —
`interval × unhealthy threshold = 2 × 3 = 6 с` плюс задержка применения в
балансировщике.

Замер есть: скрипт резолвит `ingress_public_ip` и шлёт нагрузку и
HTTP-проверки на публичный `sentry.<IP>.sslip.io`, то есть балансировщик
входит в путь трафика. Прогон 12.12.2026 (`nlb-disable`, зона
`ru-central1-a`, 180 с) дал один ответ 502 из 1088 запросов пробы и p99
180 мс при живых узлах и подах, полное восстановление — 313 с. Это ровно
тот эффект, которого следует ждать: короткое окно ошибок на выводе
эндпоинта из балансировки. В прогоне 31.12.2026 поды Traefik стояли в D и F,
поэтому выключение зоны A ошибок не дало (0 ошибок, p99 88 мс) — это
подтверждает, что зона без реплики Traefik в трафике не участвует; замер
вывода зоны с репликой остаётся за прогоном 12.12.2026.

`externalTrafficPolicy: Local` обязателен вместе с ним: при `Cluster`
TCP-проверка NLB отвечает kube-proxy на любом узле, а не Traefik, и узел
без пода остаётся в балансировке. С `Local` узлы без пода Traefik
исключаются, и трафик не ходит через мёртвую зону транзитом. Плата — часть
узлов не участвует в балансировке, пока на них нет реплики Traefik: при
двух репликах на три зоны одна зона всегда без пода, и это ожидаемо.
Отсюда и вывод про режим: выключение зоны без пода Traefik не даёт эффекта
вообще, меряется только зона с репликой, а отдельный прогон `nlb-disable`
нужен лишь под цель измерить длительность вывода зоны из балансировки —
для проверки отказоустойчивости показательнее `drop`.

Мастер managed-БД не падает вместе с узлом: хост базы — отдельная ВМ, и похостовой остановки в API нет. Поэтому в режиме `stop` скрипт после остановки узла принудительно переводит мастер в живую зону: `yc managed-postgresql cluster start-failover --host <реплика>` и `yc managed-redis cluster start-failover --failover-type switch-from-hostnames`. Если мастер уже вне отключаемой зоны, шаг пропускается. В режиме `drop` мастер не трогается: `iptables` на узлах кластера не задевает хосты managed-сервиса, и проверяется только data plane Sentry.

Отчёт складывается в `artifacts/zone-failure-<время>/`:

- `report.md` — тайминги (когда узел стал `NotReady`, когда пропал и вернулся Sentry, когда поды зоны снова `Running`), состояние компонентов до и после;
- `report.json` — те же данные для сравнения прогонов, включая `pending_reasons` (причина `PodScheduled` у каждого застрявшего пода), блок `load` (принятый темп, p99, доля 429 и доля ошибок до/во время/после отказа), `alerts` (какие алерты vmalert были firing, в какие секунды открылись и закрылись, и был ли алерт firing ещё до изоляции зоны), пик under-replicated partitions, время стабилизации данных (`data_stabilized`) и блок `nlb` для режима `nlb-disable`;
- `load.csv` — сырые ответы ingest-endpoint от нагрузочной пробы (`epoch,status,latency_ms`), `load-probe.log` — её лог;
- `snapshot.log` — сырые снимки раскладки, реплик ClickHouse, Kafka, PostgreSQL и Valkey.

**Влияние на приём событий.** Параллельно с отказом скрипт шлёт события в
Sentry с темпом `--load-rps` (по умолчанию 1 событие/с) на DSN демо-клиента и
считает ответы ingest-endpoint. В отчёте появляется таблица «до / во время /
после»: принятый темп, p99, доля 429 и доля ошибок. Это то, что видит SDK клиента, а не
состояние подов: просадка приёма при живых подах видна именно здесь. Если DSN
не найден, проба пропускается с `WARN`, а в `report.json` остаётся
`load.enabled: false`.

Сценарий «отказ зоны под нагрузкой» — тот же тест с ненулевым темпом:

```bash
# 20 событий/с на DSN демо-клиента, вся зона F изолирована на 600 с
./scripts/test-zone-failure.sh --zone ru-central1-f --method drop \
  --drop-timeout 600 --load-rps 20 --yes

# свой DSN вместо Secret демо-клиента
./scripts/test-zone-failure.sh --zone ru-central1-d --method stop \
  --load-rps 5 --load-dsn "$SENTRY_DSN_PERF" --yes
```

Темп выбирается так, чтобы проба не перенасыщала ingest сама по себе: на стенде
1 событие/с — фон, 20 событий/с — заметная нагрузка без очереди. Отдельно
смотрите, поднялись ли алерты: тест, который прошёл без единого алерта при
видимой просадке приёма, — это не «всё хорошо», а дыра в мониторинге.

**Что считать нормой.**

| Компонент | Что происходит при отказе зоны | Норма |
|---|---|---|
| ClickHouse (1 shard × 3 реплики) | под в отказавшей зоне пропадает, две живые реплики продолжают принимать запись и чтение | `system.clusters` показывает 2 живых хоста; в окне отказа возможны ошибки на переключении реплики, дальше запросы идут |
| ClickHouse Keeper | остаются два голоса из трёх | `SELECT count() FROM system.zookeeper WHERE path = '/'` отвечает |
| Kafka | в зоне теряются один брокер и один контроллер, остаются 2 + 2 | запись с `acks=all` не останавливается, `under-replicated partitions` больше нуля в окне отказа и возвращается к нулю после |
| Managed PostgreSQL | три хоста в A, D и F (мастер и две реплики); при потере зоны остаются два хоста, managed-сервис переводит мастера | Sentry переподключается через особый FQDN мастера `c-<id>.rw.mdb.yandexcloud.net`; скрипт дополнительно уводит мастера из отказавшей зоны, потому что хост базы — отдельная ВМ |
| Sentry | поды отказавшей зоны перезапускаются на живых узлах, `web` и `relay` масштабируются HPA | UI и ingest отвечают после возврата узла; в окне отказа возможны 5xx и таймауты, клиенты их ретраят |
| Redis | Yandex Managed Valkey: мастер и две реплики в A, D и F, failover переключает сервис, особый FQDN мастера не меняется | Sentry переподключается сам; при failover теряется неотданный буфер (persistence off), принятые события уже в Kafka |
| Traefik | две реплики контроллера в разных зонах (`DoNotSchedule`), балансировщик внешний | адрес Sentry резолвится и отвечает всё время, пока жива хотя бы одна зона с репликой |
| Наблюдаемость | метрики с отказавшей зоны пропадают, но сбор идёт с живой реплики `vmagent`, а `kube_*` — с живой реплики `kube-state-metrics` | Grafana и vmselect на живых узлах отвечают, `vmstorage` и `vmselect` переживают потерю одной реплики |

Провалом считаются: потеря кворума Keeper, остановка записи в Kafka, поды остановленного узла, оставшиеся `Pending` после `Ready` узла (кроме зонального PVC — он возвращается только со своей зоной), и Sentry, не восстановившийся за `--wait-timeout`. Восстановление подов считается по конкретному узлу, а не по зоне: часть подов после отказа переезжает в другую зону, и «подов в зоне стало как было» не выполняется уже никогда.

**Ограничения.**

- PVC ClickHouse, Keeper и Kafka зональные (`yc-network-ssd`). Под возвращается только в свою зону, поэтому до возврата узла он остаётся `Pending`. Это ожидаемое поведение, а не зависший rollout.
- После отказа свободной ёмкости в живых зонах меньше, и часть подов без PVC может остаться `Pending`, пока группа узлов не добавит узел; запас ёмкости по зонам — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда».
- Поды Sentry (snuba, taskworker, ingest-consumer) не разведены по зонам: у чарта нет `topologySpreadConstraints`. Отказ зоны для них — это перезапуск на живых узлах, а не мгновенное переключение.
- `tolerationSeconds` задан явно, а не оставлен дефолтным 300 с: у stateless-подов Sentry (`global.tolerations` в `values_sentry.yaml.tpl`), vmselect/vminsert/vmagent/vmalert и Traefik — 15 с, у ClickHouse, Keeper, Kafka, vmstorage, Grafana и Alertmanager — 60 с. Иначе под на мёртвом узле пять минут считается живым, и трафик продолжает на него идти.
- Принудительный failover мастера PostgreSQL и Valkey — односторонний: после прогона мастер остаётся в живой зоне и обратно скрипт его не возвращает. Это осознанно: возвращать мастер в только что отказавшую зону незачем.
- Жёсткая раскладка применяется только при планировании и не двигает существующие поды. Если ClickHouse, Keeper или Kafka уже стоят не 1/1/1, их PVC привязаны к своим зонам, и после применения манифестов под, которому не хватило зоны, останется `Pending`. На чистой установке раскладка сразу даёт 1/1/1; на работающем стенде поды с зональными PVC нужно пересоздавать осознанно: реплика ClickHouse догоняет данные сама, а Keeper — только пока жив кворум двух других подов.
- Это тест потери зоны, а не планового обслуживания. Для `drain` действуют PDB: у Kafka `minAvailable: 2`, а у ClickHouse и Keeper оператор Altinity создаёт по одному PDB на кластер с `maxUnavailable: 1` (`chi-sentry-clickhouse-sentry-cluster` и `chk-clickhouse-keeper-keeper-cluster`; `pdbManaged` по умолчанию включён). То есть одновременно вытесняется не больше одного пода из трёх, а отказ зоны PDB не ограничивает: остановка ВМ узла — недобровольное прерывание.
- Режим `drop` снять досрочно нельзя: пока правила `DROP` стоят, kubelet недоступен и `kubectl exec` до узла не доходит. Изоляция снимается только по таймеру `--drop-timeout`. Если контейнер DaemonSet будет убит раньше, правила останутся до перезагрузки ВМ — поэтому режим допустим только на одноразовом стенде.
- **Прогоны на одноразовых стендах.** Отсчёт — от включения отказа.

  **Прогон 31.12.2026** — текущая конфигурация: зоны A/D/F, Traefik 43.3.0, Kafka 4.4.0, Sentry 37.1.1; в F два узла:

  | Прогон | `NotReady` | Возврат узла | Поды зоны `Running` | Данные стабильны | Полное восстановление |
  |---|---|---|---|---|---|
  | `stop`, зона `ru-central1-d`, узел `cl1krkcaqoa9ge3e6reb-opaf` | 73 с | 192 с, ВМ подняла node group | 233 с | 249 с | 308 с |
  | `drop`, зона `ru-central1-f`, вся зона, изоляция 600 с | 97 с | 663 с, правила снял таймер | 682 с | 804 с | 866 с |
  | `nlb-disable`, зона `ru-central1-a`, 180 с | — (узлы живы) | 228 с | — (поды не трогались) | 244 с | 303 с |

  Приём событий: в `stop` 1.0 соб/с, 0 ошибок, p99 88 мс; в `drop` 0.95 соб/с, 4 ошибки (0.54 %), p99 100 мс, поднялся `ServiceDown` на 298 с и оставался firing до конца прогона (последний опрос на 690 с); в `nlb-disable` зоны `ru-central1-a` 1.0 соб/с, 0 ошибок, p99 88 мс — но поды Traefik в этом прогоне стояли в D и F, поэтому зона A не участвовала в трафике и эффект вывода зоны из балансировки не измерялся (см. оговорку ниже). В `drop` живых реплик ClickHouse было меньше трёх с 175 с, under-replicated partitions выросли до 302 и вернулись к нулю к 804 с. В `stop` мастер PostgreSQL и Valkey остался в A — failover не потребовался.

  **Прошлый прогон 12.12.2026** (зоны A/D/E, Traefik 43.2.0, Kafka 4.3.2):

  | Прогон | `NotReady` | Возврат узла | Поды зоны `Running` | Данные стабильны | Полное восстановление |
  |---|---|---|---|---|---|
  | `stop`, зона `ru-central1-d`, один узел | 89 с | 434 с, ВМ подняла node group | 616 с | 653 с | 717 с |
  | `drop`, зона `ru-central1-e`, вся зона, изоляция 600 с | 103 с | 642 с, правила снял таймер | 732 с | 751 с | 818 с |
  | `nlb-disable`, зона `ru-central1-a`, 180 с | — (узлы живы) | 229 с | — (поды не трогались) | 249 с | 313 с |

  Приём событий: в `stop` из 3100 запросов пробы 0 ошибок, p99 159 мс; в `drop` 6 таймаутов из 3293 сразу после включения изоляции, дальше 2xx, p99 174 мс; в `nlb-disable` один ответ 502 из 1088, p99 180 мс. В `drop` живых реплик ClickHouse было меньше трёх с 168 с, under-replicated partitions выросли до 399 и вернулись к нулю к 687 с. Отчёты лежат в `artifacts/zone-failure-*`, каталог в git не коммитится.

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
curl -s -o /dev/null -w '%{http_code}\n' "$(terraform -chdir=terraform output -raw sentry_url)/"
```

### 11. Нагрузочный тест S3 nodestore

Скрипт `scripts/test-nodestore-perf.sh` проверяет, что S3 выдерживает профиль записи Sentry, и показывает, сколько объектов на событие реально пишет nodestore. Он не меняет конфигурацию Sentry: только применяет ConfigMap/Secret и Job'ы в namespace `sentry`. Нагрузку можно разложить на несколько шардов (`--shards`), включить плавный выход на целевую интенсивность (`--ramp`) и подмешать транзакции (`--transaction-ratio`), чтобы проверить не только ошибки, но и запись в ClickHouse.

```bash
# 20 событий/с, 5 минут, с прямым замером S3
./scripts/test-nodestore-perf.sh --yes

# 50 событий/с, 10 минут, без S3-benchmark и без подсчёта бакета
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
по ключу проекта, поэтому весь поток событий одного проекта уходит в одну
партицию: ни число партиций, ни число консьюмеров здесь не помогают, один
брокер получает всю запись и его лог не успевает чиститься по retention.
`--projects N` создаёт проекты
`perf-1..perf-N` (скрипт `scripts/bootstrap-perf-projects.sh`) и раскладывает
threads по их DSN; `--dsns a,b,c` передаёт готовый список.

Перед запуском скрипт проверяет, что в `sentry.conf.py` действительно `SENTRY_NODESTORE = "sentry_nodestore_s3...`", что есть ключи `NODESTORE_S3_*` и DSN (по умолчанию — Secret `demo-python/sentry-dsn-python`, создаётся `./scripts/deploy-demo.sh`). Если Sentry ещё на старом бэкенде, скрипт останавливается с подсказкой.

Что запускается:

| Job | Что делает |
|---|---|
| `nodestore-perf-s3bench-*` | PUT и GET объектов того же размера и с той же раскладкой ключей, что у плагина (`nodestore/xx/xxxx/...`), с zstd. Даёт latency Object Storage без Sentry |
| `nodestore-perf-loadgen-*-s<N>` | По одному на шард: события и транзакции через Sentry SDK с заданным RPS; считает принятые, rate-limited, ошибки, latency `capture_event` (p50/p95/p99/p99.9), прирост объектов и байт в бакете |

Отчёт — `artifacts/nodestore-perf-<UTC>/report.md` плюс `loadgen.json` (сводка по всем шардам), `shard-*.json`, `s3bench.json` и сырые логи в `raw/`. В отчёте: фактический темп, objects/event, Kafka lag группы `ingest-consumer` до и после. Положительный результат — события приняты без 429, объектов на событие около 1–10 (точное значение зависит от типа событий), лаг не растёт, p99 `capture_event` в пределах секунд.

Флаги: `--rps`, `--duration`, `--warmup`, `--settle`, `--workers`, `--event-bytes`, `--shards`, `--ramp`, `--transaction-ratio`, `--projects`, `--dsn`, `--dsns`, `--note`, `--s3-objects`, `--s3-concurrency`, `--skip-s3bench`, `--no-bucket-stat`, `--artifacts-dir`, `--keep`, `--yes`. `--note` пишет метку в `report.md` (например, какая компрессия включена) — удобно для A/B.

`--settle` (по умолчанию 60 с) — пауза после отправки перед подсчётом бакета и снятием Kafka lag: консьюмерам нужно время, чтобы дописать хвост событий в nodestore.

#### 11.1. Пропускная способность конвейера

Тест упирается не в S3, а в конвейер relay → Kafka → ingest-consumer. Пока
консьюмер не успевает, события копятся в топике `ingest-events`, а
`objects/event` в отчёте падает, потому что до nodestore они ещё не дошли.
Смотрите сначала на Kafka lag, потом на бакет.

Замеры на стенде (события 16 КиБ, транзакций 10–15 %). Первые три строки — на
узлах 4 vCPU / 20 GiB и in-cluster Redis из чарта; строки 12 и 24 партиций —
профиль §11.2 на Managed Valkey:

| Конфигурация | Устойчивая скорость | Что ломается |
|---|---|---|
| 3 партиции, 3 пода × 1 процесс | ~85 событий/с | лаг растёт уже на 100 событиях/с |
| 3 партиции, 3 пода × 2 процесса | ~110 событий/с | при 150+ лаг растёт |
| 6 партиций, 3 пода × 4 процесса | ~160 событий/с | дальше упирается буфер relay в Redis |
| 12 партиций, 12 подов × 2 процесса, узлы 8 vCPU / 32 GiB | ~500–600 событий/с (расчёт) | если упрётся — ingest-consumer и шардирование ClickHouse |
| 24 партиции, 24 пода × 2 процесса, узлы 8 vCPU / 32 GiB (A/D 2–3), Valkey 16 GiB | ~690 событий/с принято relay, 0 ответов 429 | лаг вырос до 327 тыс: консьюмеры падали при ребалансе, брокеры ловили produce timeout |

Прогон 800 событий/с на профиле из §11.2 (1200 с, 8 шардов по 16 threads,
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
  Пока этот пул меньше потока событий, события копятся в `taskworker-ingest`, а не в
  `ingest-events`, и `objects/event` в отчёте падает. Реплики этого пула
  считает KEDA по лагу топика (`k8s/keda-taskworker.yaml`, до 30 подов); HPA
  чарта для пула выключен: `taskWorker.workers[ingest].autoscaling.enabled:
  false`. Замер ~20 событий/с на под снят при четырёх подах и ограничен сверху
  диспетчером `sentry-taskbroker-ingest` (2 CPU, SQLite, один писатель): при
  разборе потолка первым делом смотрите его троттлинг.
- Партиции — жёсткий потолок параллелизма, а не только числа подов. Один
  под с двумя процессами (`sentry.ingestConsumerEvents.concurrency: 2`, чарт
  передаёт их консьюмеру как `--processes`) — это одно членство в группе: партиции, попавшие
  членству, делятся между двумя процессами пода. Поэтому подов нужно вдвое
  меньше числа партиций: `maxReplicaCount` в `k8s/keda-ingest-consumer-events.yaml`
  держите равным `numPartitions / concurrency` (сейчас 48 / 2 = 24). При 48
  подах каждый под получал одну партицию, второй процесс простаивал, а группа
  вдвое чаще ребалансировалась и держала вдвое больше соединений с брокерами.
- Партиции не лечат пул воркеров задач. В `terraform/templatefile.tf` число партиций
  задаётся по топикам: дефолт 6, а `topicOverrides` поднимает только те
  топики, где партиции действительно ограничивают консьюмеров —
  `ingest-events` (48), `events` (24), `transactions` (12) и их commit log.
  У `taskworker-*` остаётся дефолт: `sentry-taskworker-ingest` Kafka не
  читает вовсе, его параллелизм — число подов, а не партиций. Прежнее
  значение 48 на все сто с лишним топиков умножалось на сегменты, индексы
  и файловые дескрипторы на трёх брокерах без выигрыша.
- Поднимать группу нужно одним шагом: постепенный scale-up HPA (по 4 пода)
  даёт пять-шесть ревизий группы подряд, и на каждой arroyo успевает словить
  таймаут коммита офсетов. Политика scale-up в `k8s/keda-ingest-consumer-events.yaml`
  снимает ограничение по шагу, но число подов всё равно считает HPA по лагу:
  при пороге 5000 лаг 327 тыс. даёт максимум, лаг 15 тыс. — три пода. Если
  нужен быстрый выход на максимум при небольшом лаге, уменьшайте порог.
- Генератор должен выходить на темп постепенно, но без потери окна замера:
  threads вступают последовательно внутри `--ramp`. Интервал считается как
  `WORKERS / RPS_PER_SHARD`, а момент вступления thread — как
  `RAMP × worker_id / WORKERS`. Формула вида
  `WORKERS / (RPS × elapsed/RAMP)` давала на старте знаменатель почти ноль:
  первый `sleep` уходил на минуты, и прогон 600 событий/с с ramp 30 с
  отправил 9 событий/с вместо 62 за 300 с. Заниженные «фактические темпы»
  в отчётах — это недодача генератора, а не потолок стенда; смотрите на
  долю от плана.
- Диски брокеров считайте по объёму топиков, а не «на глазок»: топик с 24
  партициями при `log.retention.bytes=512Mi` занимает до 4 GiB на брокере
  (8 партиций × 512 MiB), а в пайплайне полтора десятка топиков. На прогоне
  600 событий/с том 20 GiB заполнился за час (19.4 GiB), после чего брокеры
  ушли в `CrashLoopBackOff` с `No space left on device` в
  `FileQuorumStateStore`, а продюсеры — в `Timed out ProduceRequest`. В
  `k8s/strimzi/kafka.yaml` под это заложено 100 GiB на брокера.
- Число процессов в поде задаётся значением
  `sentry.ingestConsumerEvents.concurrency` в `values_sentry.yaml.tpl` (чарт
  передаёт его консьюмеру как `--processes`); одновременно поднимайте лимит
  CPU пода — на 500m консьюмер не успевает и падает по liveness.
- Кэш и буфер событий живут в Yandex Managed Valkey (`terraform/redis-managed.tf`).
  Буфер растёт, пока relay не отдаёт события в Kafka быстрее, чем их приносит
  SDK. `maxmemory-policy: allkeys-lru` и персистентность `OFF` заданы на
  кластере: при переполнении вытесняются
  старые ключи, теряется только неотданный буфер, а принятые события уже в
  Kafka. Managed-сервис не уходит в `OOMKilled`, но память ограничена
  пресетом: `hm3-c4-m16` — это 16 GiB RAM на хост, рабочий профиль для
  600–800 событий/с; выше — следующий пресет или больше шардов.

#### 11.2. Профиль под высокие нагрузки

Профиль рассчитан на 1200 событий/с.

Бюджет дисков и квоты — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда».

| Узел | Значение |
|---|---|
| Node group | профиль, autoscale и диск — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда» |
| Kafka | 48 партиций у `ingest-events`, 24 у `events`, 12 у `transactions`, 6 по умолчанию; брокер requests 2 CPU / 8 GiB (лимит 8 / 20 GiB), том 100 GiB, контроллеры 1 CPU / 2 GiB (лимит 2 / 4 GiB) |
| ingest-consumer | до 24 подов × 2 процесса, 300m / 2 CPU (48 партиций / 2) |
| relay | HPA до 12 |
| taskWorker | `ingest` — до 30 реплик по лагу (KEDA), requests 500m, лимит 3 CPU / 4 GiB |
| snuba consumers | 1–12 реплик по лагу (KEDA) |
| Redis | Yandex Managed Valkey 9.1, `hm3-c4-m16`, 3 хоста в A, D и F, persistence off, `ALLKEYS_LRU` |
| PostgreSQL | Managed PostgreSQL `s2.small` (4 vCPU / 16 GiB), 3 хоста в A, D и F |
| ClickHouse | requests 2 CPU / 8 GiB, limits 8 / 24 GiB, том 40 GiB |

Автоскейлинг распределён по типу нагрузки:

- **Kafka lag (KEDA):** `ingest-consumer-events` (топик `ingest-events`),
  `sentry-taskworker-ingest` (топик `taskworker-ingest`) и snuba-консьюмеры
  (`snuba-consumers`, `transactions_group`).
- **CPU (HPA):** relay, web и пулы воркеров задач `default`, `long`,
  `products`. У пула `ingest` HPA выключен: его реплики считает KEDA по лагу,
  потому что воркер задачи из Kafka не читает — их отдаёт taskbroker по gRPC,
  и лаг `ingest-events` про этот участок ничего не говорит.

#### 11.3. Результаты профиля 1200

Прогон 1200 событий/с: 1800 с, 12 шардов по 16 threads, ramp 300 с, 15 %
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
одна партиция. Весь поток событий шёл в `events-43`: её лог на брокере-2 вырос до
13.6 ГиБ, `log.retention.bytes=512Mi` не успевал удалять сегменты, брокер
переставал успевать отдавать фетчи и реплицировать, ISR схлопывался, а
продюсеры получали таймауты. Сколько бы ни было партиций и консьюмеров, при
одном активном проекте они не дают ничего.

Что исправлено по итогам прогона:

- генератор умеет несколько DSN (`--projects N` создаёт проекты `perf-1..N`
  и раскладывает threads по ним, `--dsns` — свой список): поток событий расходится по
  партициям, а не упирается в одну;
- брокеры: `num.network.threads` 3→12, `num.io.threads` 8→16,
  `num.replica.fetchers` 1→4, `queued.max.requests` 100→1000
  (`k8s/strimzi/kafka.yaml`);
- relay сжимает батчи в Kafka (`compression.type=lz4` по умолчанию,
  переключается переменной `relay_kafka_compression`; см. §11.5,
  `message.timeout.ms=60000`) — меньше байт на партицию и реже таймауты;
- `maxReplicaCount` у `ingest-consumer-events` приведён к
  `numPartitions / concurrency` = 24.

#### 11.4. Контрольный прогон с несколькими проектами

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
  прогона, которые retention дописывает/удаляет до сих пор; новый поток событий туда
  больше не идёт.
- **Поток разошёлся по партициям.** 24 проекта дали 24 DSN и разные партиции
  `events` вместо одной.
- relay принял 779 из 900 событий/с (86.5 % плана) с 0 отказов; недобор — это
  окно ramp и старт с холодной группы.

Что осталось и почему 1200/с не доходит до nodestore:

- ingest-consumer вычитывает ~270 событий/с, поэтому lag вырос на 214 тыс. за
  7 минут. Каждое событие — синхронный PUT в S3-nodestore, а его latency
  на этом стенде 273 мс (p50, прямой замер: 323 PUT/s при concurrency 96).
  Поток записи упирается в произведение «число процессов × 1/latency»:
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
latency PUT**. Чтобы честно принять 1200 событий/с при 273 мс, нужно
около 330 одновременных записей: это 165 подов по 2 процесса или 8–16
процессов на под с памятью 4–6 ГиБ (процесс Sentry занимает ~400 МиБ). Ни то,
ни другое на трёх узлах не помещается, поэтому дальше — только снижать
latency S3 (ближе бакет/эндпоинт, асинхронная запись, батчинг объектов)
или мерить relay-профиль отдельно от end-to-end.

Куда расти дальше, если измеренного потолка мало:

- **latency nodestore — главный рычаг.** End-to-end поток событий считайте как
  `поды × процессы / latency PUT`: при 273 мс на запись 48 процессов
  дают ~176 событий/с. Помогает не число партиций, а больше одновременных
  записей (процессы/поды с запасом памяти) или меньшая latency S3;
- пул `sentry-taskworker-ingest` растёт сам по лагу топика
  `taskworker-ingest` (KEDA, до 30 подов) — это первый рычаг и он уже
  включён. Дальше упирается не в число подов, а в диспетчер
  `sentry-taskbroker-ingest`: он один, пишет в SQLite и раздаёт задачи по
  gRPC. Проверяйте его троттлинг (`container_cpu_cfs_throttled_periods_total`)
  раньше, чем поднимать `maxReplicaCount`;
- больше партиций `ingest-events` (и пропорционально `maxReplicaCount`):
  параллелизм консьюмера ограничен числом партиций, а не размером узлов;
- распределять поток событий по проектам: партиция топика `events` выбирается по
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
- отдельный пул постоянно работающих узлов под Kafka и ClickHouse:
  остановка ВМ узла даёт выборы лидера и всплеск лага.

Ограничения:

- События идут в реальный Sentry и остаются в бакете до lifecycle, поэтому тест лучше гонять на стенде.
- `--no-bucket-stat` отключает листинг бакета: на 100M+ объектов он занимает минуты. Без него objects/event не считается.
- Подсчёт бакета включает фоновый трафик демо-клиентов. Для чистого замера остановите их на время прогона или вычтите baseline.
- Job'ы ставят пакеты при старте (`python:3.12-slim` + `pip install`), им нужен исходящий интернет.

#### 11.5. Компрессия Kafka в relay: lz4 или zstd

Relay сжимает батчи перед записью в Kafka (`compression.type` в
`kafka_config`). Значение задаёт переменная `relay_kafka_compression`
(`terraform/variables.tf`, по умолчанию `lz4`), шаблон подставляет её в
`values_sentry.yaml.tpl`:

```bash
# попробовать zstd на стенде
TF_VAR_relay_kafka_compression=zstd terraform -chdir=terraform apply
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
   TF_VAR_relay_kafka_compression=zstd terraform -chdir=terraform apply
   kubectl -n sentry rollout restart deploy/sentry-relay
   kubectl -n sentry get configmap sentry-relay \
     -o jsonpath='{.data.config\.yml}' | grep -A1 compression
   ```

5. Повторите тот же прогон с `--note "compression=zstd"`.

6. Сравните:

   ```bash
   # байт в партициях топика events (JMX-метрика Strimzi, суммируется по партициям)
   curl -s 'http://vmselect-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8481/select/0/prometheus/api/v1/query' \
     --data-urlencode 'query=sum by (topic) (kafka_log_log_size{topic=~"events.*"})' | jq -r '.data.result[] | "\(.metric.topic) \(.value[1])"'

   # CPU и троттлинг relay
   curl -s 'http://vmselect-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8481/select/0/prometheus/api/v1/query' \
     --data-urlencode 'query=sum(rate(container_cpu_usage_seconds_total{pod=~"sentry-relay.*"}[5m]))' | jq -r '.data.result[0].value[1]'
   ```

   Плюс из `report.md`: фактический темп, ошибки/429, лаг до и после,
   рестарты контейнеров.

Что считать победой `zstd`: при том же фактическом темпе и нулевых ошибках
партиции занимают заметно меньше байт, а троттлинг relay и лаг консьюмеров
не выросли. Если relay начал троттлиться или лаг поехал — на этом профиле
оптимален `lz4`, и это тоже результат.

#### 11.6. Прогон 1800 на собранном с нуля стенде

**Прошлый прогон** (тогда Sentry 37.0.0 и Strimzi 1.3.1; сейчас Sentry 37.1.1
и Strimzi 1.4.0). Стенд пересобран с нуля (`terraform -chdir=terraform destroy` + `apply`) на `main`: Kubernetes
1.35, узлы в A/D/E по 16 vCPU / 64 GiB / 50 GiB SSD, Sentry 37.0.0, Kafka
Strimzi 1.3.1, ClickHouse 1 shard × 3 реплики. Профиль нагрузки выше
профиля 1200: **1800 событий/с, 1800 с, 20 шардов по 16 threads, ramp 300 с,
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

## 12. Границы применимости стенда

Стенд проверяет отказ **одной зоны** в одном регионе. Этого достаточно, чтобы
увидеть поведение кворумов, managed-БД и балансировщика, но не достаточно для
выводов о Disaster Recovery.

| Что покрыто | Чем |
|---|---|
| Отказ зоны `ru-central1-a/d/f` | `scripts/test-zone-failure.sh` (`stop`, `drop`, `nlb-disable`) |
| Отказ пода, брокера, реплики ClickHouse | Chaos Mesh (`k8s/chaos/`) |
| Перегрузка ingest | `scripts/test-nodestore-perf.sh` и профили §11 |
| Переполнение дисков Kafka, OOM подов | Лимиты в манифестах и алерты vmalert |

Что **не** покрыто и требует отдельной работы:

- **Потеря региона — не тестируется.** Все данные Sentry — PostgreSQL,
  ClickHouse, S3 (`sentry-filestore-*`, `sentry-nodestore-*`) — в одном
  регионе `ru-central1`, копий у другого провайдера нет. Сценарий сознательно
  вне рамок стенда: чтобы его пережить, нужен второй регион — отдельный
  кластер, репликация PostgreSQL и Object Storage, DNS-переключение, то есть
  вторые затраты на все компоненты. RTO/RPO потери региона не измеряются и в
  планах не стоят.
- **Бэкапы вне провайдера — не тестируются.** Managed PostgreSQL и Valkey в
  трёх зонах — это отказоустойчивость, а не бэкап; штатные бэкапы Managed
  PostgreSQL остаются у провайдера. Выгрузка `pg_dump` на стороннюю площадку
  и проверка восстановления в чистую базу в рамки стенда не входят и не
  планируются: для этого нужны внешнее хранилище, учётные данные и
  расписание.
- **Terraform state.** Блока `backend` нет, состояние лежит файлом на машине
  оператора. При потере машины инфраструктуру не из чего восстанавливать.
- **Заморозка квот.** В день крупной аварии облако может не дать создать ВМ
  в живой зоне, даже если квота была.

**Запас ёмкости на случай потери зоны.** Квоты зон, профиль нод и размеры
томов — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда». Вывод,
ради которого раздел написан: при потере зоны A или D две оставшиеся зоны
подхватывают нагрузку только частично — в F запаса нет (квота по ядрам
целиком уходит на два узла), а в живой A/D остаётся половина квоты сверх
текущих четырёх узлов, тогда как отказавшая зона несёт до своей квоты.
Полный переезд трёх зон в две текущие квоты не помещается; для этого нужен
запас в F — квота должна быть выше 32 vCPU. Запросы на 36, 48 и 64 vCPU
отклонены quota-manager 17.12.2026, повторный запрос на 64 vCPU — 31.12.2026,
поэтому `max` в `k8s-node-group-f` остаётся 2. «Переключаться» при потере региона сейчас некуда — это
зафиксировано, чтобы не выяснялось в момент аварии.

**Квота на managed-базы упирается раньше зональных.** На свежем облаке
`terraform -chdir=terraform apply` доходит до создания Valkey и падает с `not enough quota`,
оставляя половину стенда созданной: квота managed-баз там ниже, чем просит
стенд. Перед развёртыванием проверьте квоты скриптом — он считает и
managed-базы, и зональные лимиты — и, если их не хватает, поднимите квоту
или уменьшите пресеты:

```bash
./scripts/check-quotas.sh
```

На 31.12.2026 в quota-manager квота зоны F — 32 vCPU; запросы на 36, 48 и
64 vCPU (последний — 31.12.2026) отклонены. Поэтому в `terraform/k8s.tf` у F
`min = max = 2`, а `scripts/check-quotas.sh` считает F по двум узлам.

## 13. Проверка манифестов и служебные скрипты

Проверка манифестов не требует кластера (`kubeconform` + `yamllint`):

```bash
./scripts/validate-manifests.sh
```

Скрипт рендерит все манифесты `k8s/` и `demo/` через `envsubst` и проверяет
их по схемам Kubernetes 1.35 и CRD-каталогу. Та же проверка запускается в CI
([`.github/workflows/checks.yml`](.github/workflows/checks.yml)) на
`pull_request` и `push`; подробности — в [docs/manifest-checks.md](docs/manifest-checks.md).

Остальные скрипты в `scripts/`:

| Скрипт | Назначение |
|---|---|
| `check-quotas.sh` | Preflight квот облака (managed-базы и зональные vCPU/RAM/SSD) до `terraform apply` |
| `validate-manifests.sh` | Проверка манифестов `k8s/` и `demo/` без кластера |
| `audit-kafka-topics.sh` | Аудит топиков Kafka: RF ≥ 3, ISR ≥ 2, нет under-replicated партиций |
| `deploy-demo.sh` | Установка демо-клиентов: проекты/DSN в Sentry, Secret'ы, Deployment/Service |
| `bootstrap-sentry-projects.sh` | Создание проектов `demo-python`/`demo-node` (+ `native`, `sourcemap-upload`) и Secret'ов с DSN; вызывается из `deploy-demo.sh` |
| `bootstrap-perf-projects.sh` | Создание проектов `perf-N` и печать их DSN построчно; вызывается из `test-nodestore-perf.sh --projects` |
| `test-zone-failure.sh` | Тест отказа зоны (`stop`, `drop`, `nlb-disable`), отчёты в `artifacts/zone-failure-*` |
| `test-nodestore-perf.sh` | Нагрузочный тест S3 nodestore, отчёты в `artifacts/nodestore-perf-*` |
| `sentry-load-probe.py` | Генератор нагрузки для `test-zone-failure.sh`: шлёт события в Sentry и пишет CSV |
| `load-summary.py` | Сводка CSV от `sentry-load-probe.py` по фазам теста отказа зоны |
| `get-yc-iam-token.py` | Получение IAM-токена Yandex Cloud из ключа сервисного аккаунта (JWT → OAuth) |
| `update_kafka_dashboard.py` | Дописывает панели Kafka в JSON дашборда `yc-managed-kafka-overview.json`; путь передаётся аргументом или `KAFKA_DASHBOARD_JSON`, результат по умолчанию перезаписывает исходный файл (`-o` — другой путь). Сам дашборд в репозитории не хранится |
