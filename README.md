# Развёртывание Sentry 37.1.1 в Yandex Cloud на Kubernetes

## Что такое Sentry

[Sentry](https://docs.sentry.io/) — платформа мониторинга приложений. SDK для backend и frontend — Python, Node.js, Go, Java, PHP, Ruby, .NET, браузера и мобильных платформ — перехватывают исключения и отправляют события на сервер Sentry. Сервер группирует одинаковые ошибки в issues, показывает стек-трейс, хлебные крошки, теги, пользователя, релиз и окружение, а алерты сообщают о новых и участившихся проблемах.

Помимо мониторинга ошибок, Sentry закрывает производительность (транзакции, спаны и распределённые трассировки), профилирование, мониторинг cron-задач, структурированные логи и сбор пользовательской обратной связи; доступность отдельных возможностей зависит от версии SDK. Sentry можно развернуть в своей инфраструктуре: веб-приложение распространяется по [Functional Source License](https://open.sentry.io/licensing/), SDK — по MIT.

Self-hosted Sentry — это не один контейнер, а связка веб-приложения, воркеров, Relay, Snuba, ClickHouse, Kafka, PostgreSQL, Redis и объектного хранилища. В статье мы устанавливаем и настраиваем Self-hosted Sentry в Yandex Cloud.

Материал устроен как связная статья и одновременно как рабочее руководство: сначала проблема и архитектура, затем инженерные решения и порядок развёртывания, после — проверка, отказоустойчивость, нагрузочное тестирование и ограничения. Все команды можно повторить на своём облаке; файлы конфигурации лежат в репозитории.

## 1. Проблема

Нужно развернуть Sentry в собственном облаке так, чтобы:

- события принимались и обрабатывались без ручного участия, а воркеры масштабировались под нагрузку;
- отказ одной зоны доступности не ронял ни приём событий, ни кворумы Kafka, ClickHouse и управляемых баз;
- инфраструктура описывалась кодом и воспроизводимо поднималась с нуля;
- состояние системы было видно в метриках и дашбордах, а не только в UI Sentry;
- у стенда были честно известны границы: что проверено, а что нет.

Отдельная сложность — совместимость компонентов. Sentry 37.1.1 (приложение 26.11.0) требует современный ClickHouse с определёнными настройками, Kafka для очередей и Relay, S3 для сырых событий и артефактов, а managed-сервисы облака навязывают свои ограничения: TLS, PgBouncer в transaction-режиме, отсутствие доступа к control-plane и квотам.

### Стенд и актуальность

Числовые результаты проверок отказоустойчивости относятся к текущему стенду на 31.12.2026; дата и конфигурация остальных проверок указаны по месту. Прежние замеры на других топологиях и версиях не приведены как актуальные: там были другие зоны, узлы и версии Sentry, Traefik и Kafka.

| Параметр | Значение |
|---|---|
| Облако и регион | Yandex Cloud, `ru-central1` |
| Зоны доступности | `ru-central1-a`, `ru-central1-d`, `ru-central1-f` |
| Kubernetes | Yandex Managed Kubernetes 1.35 |
| Sentry | Helm-чарт `sentry/sentry` 37.1.1 (приложение 26.11.0) |
| ClickHouse | Altinity clickhouse-operator 0.28.0, 1 shard × 3 реплики, Keeper × 3 |
| Kafka | Strimzi 1.4.0, Kafka 4.4.0, KRaft: 3 контроллера + 3 брокера |
| PostgreSQL | Yandex Managed PostgreSQL `s2.small`, 3 хоста |
| Redis | Yandex Managed Valkey 9.1 `hm3-c4-m16`, 3 хоста |
| Объектное хранилище | Yandex Object Storage: бакеты filestore и nodestore |
| Автоскейлинг | KEDA 2.21.1 + HPA чарта Sentry |
| Мониторинг | VictoriaMetrics K8s Stack 0.100.2, Grafana, vmalert |
| Вход | Traefik 43.3.0, 2 реплики, Yandex NLB |

Узлы, квоты, профили нод и размеры томов описаны в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда». Там же — фактическая раскладка по зонам, с которой развёртывается стенд.

Состояние замеров на 31.12.2026:

- **Отказ зоны (`stop`, `drop`)** и **Chaos Mesh** — проверены на текущем стенде, результаты в [§6](#6-отказоустойчивость).
- **Ёмкость конвейера, latency S3, objects/event** — актуального прогона на текущем стенде нет; профиль и методика замера вынесены в [issue #64](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/64).
- **Сравнение `lz4` и `zstd`** — вынесено в [issue #66](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/66).
- **`nlb-disable` для зоны с репликой Traefik** — вынесено в [issue #65](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/65): в прогоне 31.12.2026 обе реплики Traefik стояли в D и F, поэтому выключение зоны A внешний трафик не затрагивало.

## 2. Архитектура

![Архитектура стенда Sentry в Yandex Cloud](docs/assets/habr/architecture.svg)

*Рисунок 1. Компоненты стенда и их размещение по кластеру и managed-сервисам.*

Внешний трафик приходит на Yandex NLB и попадает в Traefik, развёрнутый в двух репликах. Traefik отправляет ingest-запросы (`/api/<project>/…`, `/api/store`, `/api/0/relays`) в Relay, остальное — в веб-приложение Sentry. Relay принимает события от SDK и пишет их в Kafka; дальше события проходят через Snuba в ClickHouse, а сырые события сохраняются в S3-бакет nodestore. Артефакты (debug-символы, source maps) лежат в отдельном S3-бакете filestore.

PostgreSQL и Valkey — управляемые сервисы Yandex Cloud по три хоста в A, D и F. ClickHouse и Kafka живут в самом кластере Kubernetes: Altinity clickhouse-operator и Strimzi дают контроль над версиями, портами и конфигурацией, которого не хватает managed-вариантам. Метрики собирает VictoriaMetrics K8s Stack: VMAgent пишет в VMCluster с `replicationFactor: 3`, Grafana показывает дашборды, vmalert считает алерты, а KEDA читает Kafka lag из vmselect.

### Путь события и границы автоскейлинга

![Путь события и границы автоскейлинга](docs/assets/habr/event-pipeline.svg)

*Рисунок 2. Два пути обработки: поток событий в ClickHouse и отдельный путь исполнения задач с записью в S3.*

У Sentry два разных пути обработки:

1. **Поток событий.** SDK отправляет envelope в Relay. Relay пишет в топик `ingest-events` (48 партиций, RF 3), его читает `sentry-ingest-consumer-events` — до 24 подов по два процесса. Дальше события и транзакции идут в топики `events` и `transactions` (24 и 12 партиций), их разбирают Snuba-консьюмеры (до 12 подов каждый) и записывают в ClickHouse.
2. **Исполнение задач.** Задачи для пост-обработки попадают в топик `taskworker-ingest` и consumer group с тем же именем. Воркер Sentry Kafka не читает: задачи ему отдаёт диспетчер `sentry-taskbroker-ingest` по gRPC, а воркер пишет результат в S3 nodestore. Поэтому у этого пула отдельный триггер KEDA по лагу и собственный предел реплик — до 30 подов.

Relay, web и пулы воркеров задач (`default`, `long`, `products`) масштабируются HPA по CPU. Консьюмеры, которые читают Kafka, и пул `ingest` масштабируются KEDA по лагу. Подробности — в [§3.5](#35-автоскейлинг-hpa-по-cpu-и-keda-по-kafka-lag).

## 3. Инженерные решения

### 3.1. ClickHouse в кластере, а не Managed ClickHouse

ClickHouse для Sentry/Snuba развёрнут через [Altinity clickhouse-operator](https://github.com/Altinity/clickhouse-operator) в namespace `clickhouse`: один шард, три реплики и три узла ClickHouse Keeper для координации репликации.

Почему не Managed ClickHouse:

- `system.clusters` отдаёт порт 9000 без TLS — Snuba работает без `secure=true`;
- DNS-хостнеймы реплик резолвятся внутри кластера;
- полный контроль над версией ClickHouse, конфигурацией и ресурсами;
- clickhouse-operator обычно дешевле managed-кластера.

Управляемый ClickHouse требует TLS и внешних хостнеймов, а значит — правок в конфигурации Snuba и дополнительных сетевых настроек. Внутрикластерный вариант проще и воспроизводимее; плата — самостоятельное обслуживание оператора, Keeper и бэкапов.

Кластер доступен из namespace `sentry` по адресу `clickhouse-sentry-clickhouse.clickhouse.svc.cluster.local` на порту 9000 (TCP) и 8123 (HTTP). Имя кластера в `system.clusters` — `sentry-cluster`; значения `clusterName` и `distributedClusterName` в values Sentry должны с ним совпадать.

### 3.2. Хранилище метрик: VMCluster, а не VMSingle

VictoriaMetrics K8s Stack поднимает оператор, **VMCluster** (`vmstorage`, `vmselect`, `vminsert`), **VMAgent**, Grafana, vmalert, Alertmanager, node-exporter и kube-state-metrics. Хранилище метрик — именно VMCluster, а не одиночный VMSingle: `VMSingle` живёт в одной зоне и вместе с ней теряет всю историю, а `VMCluster` с `replicationFactor: 3` и тремя `vmstorage` по одному поду в зоне переживает отказ зоны.

Раскладка и отказоустойчивость мониторинга:

- `vmstorage`, `vmselect`, `vminsert`, `vmagent` и `kube-state-metrics` разведены жёстким `topologySpreadConstraints` (`DoNotSchedule`, `maxSkew: 1`) по `topology.kubernetes.io/zone`;
- `vmstorage` и `vmselect` — по три реплики с PVC, `vminsert` — две реплики без PVC, `vmagent` и `kube-state-metrics` — по две реплики без PVC;
- у `vmagent` и `vmalert` по две реплики (HA, не шардирование), поэтому `dedup.minScrapeInterval: 20s` задан и на `vmstorage`, и на `vmselect`;
- `kube-state-metrics` работает в двух репликах без шардинга, поэтому в его `VMServiceScrape` добавлены `labeldrop` на `instance` (в `metricRelabelConfigs`) и на `pod` (в `relabelConfigs`, на уровне цели). Ряды двух подов становятся идентичными, и дедупликация схлопывает их в один; self-метрики KSM на порту 8081 не скрейпятся;
- PDB есть у `vmstorage` и `vmselect` (`minAvailable: 2`), у `vminsert`, `vmagent`, `vmalert`, `alertmanager` и `kube-state-metrics` (`minAvailable: 1`); у Grafana и node-exporter PDB нет;
- все компоненты стека запускаются с `priorityClassName: vmks-critical` ([`k8s/priority-class.yaml`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/priority-class.yaml)), чтобы мониторинг не вытеснялся нагрузкой Sentry.

Control-plane компоненты Yandex Managed K8s (`kube-controller-manager`, `kube-scheduler`, `kube-etcd`) живут вне кластера и недоступны для скрейпинга. В `vmks-values.yaml.tftpl` они отключены (`enabled: false`): иначе `vmagent` держит пустой scrape-pool, а `vmalert` — `RecordingRulesNoData`. Там же подняты `evaluationInterval` у vmalert и лимиты `search.maxConcurrentRequests` у `vmstorage`/`vmselect`, чтобы массовая оценка правил и широкие панели Grafana не получали 429.

> **Обновление CRD оператора.** В чарте включён `crds.plain: true`, а Helm не обновляет каталог `crds/` при `helm upgrade`. Поэтому в `vmks-values.yaml.tftpl` включён штатный механизм чарта — `victoria-metrics-operator.crds.upgrade.enabled: true`: хук `pre-install,pre-upgrade` запускает Job `vmks-crds-upgrade-crds`, который распаковывает вшитый в чарт `crd.yaml.bz2` и применяет его через `kubectl apply --server-side`. Вариант называется именно с префиксом сабчарта; ключ без префикса Helm молча проигнорирует.
>
> **`forceConflicts: true` обязателен.** CRD на стенде созданы Helm'ом из каталога `crds/` (field manager `helm`), а хук применяет их server-side apply от менеджера `kubectl`. Без `forceConflicts` на каждом существующем CRD выходит `Apply failed with 1 conflict: conflict with "helm" using apiextensions.k8s.io/v1: .spec.versions`, Job падает с `BackoffLimitExceeded`, и `helm upgrade` откатывается на pre-upgrade hook. Проверено на стенде 15.12.2026: с флагом апгрейд 0.99.1 → 0.100.2 и повторный 0.100.2 → 0.100.2 завершаются `deployed`.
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

### 3.3. Kafka: Strimzi, KRaft и раскладка по зонам

Kafka развёрнута через [Strimzi](https://strimzi.io/) в namespace `kafka` в режиме KRaft: три контроллера и три брокера, без ZooKeeper. Манифесты — в [`k8s/strimzi/`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/tree/main/k8s/strimzi).

Ключевые решения:

- **Репликация и кворум.** `default.replication.factor=3`, `min.insync.replicas=2`, для служебных топиков — `offsets.topic.replication.factor=3` и `transaction.state.log.replication.factor=3`. Запись с `acks=all` продолжается при отказе одного брокера. PDB `minAvailable: 2` для брокеров и контроллеров.
- **Раскладка по зонам.** В `Kafka` задан `rack.topologyKey: topology.kubernetes.io/zone` (`broker.rack`), а в `KafkaNodePool` — жёсткий `topologySpreadConstraints` по зоне. Без `broker.rack` Kafka раскладывает реплики партиций случайно и может положить все три копии в одну зону: `replication.factor=3` при этом не защищает от отказа зоны.
- **Ограниченное хранение.** `log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию, сегмент 128 MiB. Kafka — транзитный буфер перед ClickHouse, а демо-клиенты шлют события круглосуточно: без лимитов тома брокеров переполнялись, брокеры падали с `No space left on device`, и вместе с ними ложился весь ingest Sentry. Дисковый бюджет считается так: топик с 24 партициями при `log.retention.bytes=512Mi` занимает до 4 GiB на брокере (восемь партиций на брокер), а в пайплайне полтора десятка топиков; в [`kafka.yaml`](k8s/strimzi/kafka.yaml) под это заложено 100 GiB на брокера.
- **Число партиций.** Дефолт задан явно (`num.partitions: 6`), а `topicOverrides` в [`terraform/templatefile.tf`](terraform/templatefile.tf) поднимает только топики, где партиции ограничивают консьюмеров: `ingest-events` — 48, `events` и `snuba-commit-log` — 24, `transactions` и `snuba-transactions-commit-log` — 12; топики с одним консьюмером — 1–2, остальное — 6. У `taskworker-*` остаётся дефолт: воркер Kafka не читает, его параллелизм — число подов.
- **Партиции уменьшать нельзя.** Kafka не умеет урезать число партиций, а `topicctl apply` (Job `sentry-kafka-provisioning`) на таком расхождении падает с `ErrFewerPartitions` — намеренно, чтобы не пересоздавать топик и не терять данные. Поэтому «меньше 6» применяется только к новому топику; сохранность данных от числа партиций не зависит — копий всегда `replicationFactor = 3`.
- **Сеть и потоки брокера.** `num.network.threads: 12`, `num.io.threads: 16`, `num.replica.fetchers: 4`; брокер — requests 2 CPU / 8 GiB, limits 8 / 20 GiB, контроллеры — 1 CPU / 2 GiB (limits 2 / 4 GiB). Это запас под репликацию и горячие партиции.
- **Безопасность.** Listener `sasl:9092` (SASL_PLAINTEXT + SCRAM-SHA-512), пользователь `sentry` создаётся `KafkaUser` с ACL на топики и группы.

После установки и после изменения топиков раскладку и RF проверяет `scripts/audit-kafka-topics.sh`: RF ≥ 3, ISR ≥ 2, under-replicated партиций нет.

### 3.4. S3: filestore и nodestore

По умолчанию чарт Sentry хранит артефакты на локальной ФС (`/var/lib/sentry/files`) с PVC в режиме **RWO** (ReadWriteOnce). RWO-том доступен только одному поду, а taskworker'ы на шаге `assemble` debug-файлов не находят blob-ы — получаются `FileNotFoundError` и `internal server error` в UI. Поэтому filestore переведён на S3-бэкенд: бакет `sentry-filestore-*` доступен всем подам одновременно.

```yaml
filestore:
  backend: s3
```

Nodestore — сырые события, которые Sentry читает при открытии issue, — лежит в отдельном бакете `sentry-nodestore-*` (lifecycle-правило на 91 день есть только у него). Terraform создаёт сервисный аккаунт `sa-s3-nodestore` с `storage.editor` и статическим ключом.

Бэкенд в чарте 37 задаётся блоком `nodestore`:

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

`installViaInitContainer` ставит `getsentry/sentry-nodestore-s3` в поды при старте. Это официальный код Sentry (тот же пакет, что в `getsentry/self-hosted`), но без коммерческой поддержки, а пакет ставится из ветки `main` — после пересборки пода версия может измениться. Для продакшена надёжнее `installViaInitContainer: false` и свой image Sentry с пином на commit/тег.

`object_sharding` чарт через values не передаёт, поэтому он включён в `config.sentryConfPy` (`values_sentry.yaml.tpl`): плагин раскладывает ключи как `nodestore/<id[:2]>/<id[2:6]>/<id[6:]>`. Без шардинга 100M+ объектов оказываются в плоском пространстве имён — листинг бакета и консоль становятся нерабочими, а поменять раскладку можно только перезаписью всех объектов.

Удаление по возрасту делает lifecycle бакета, а не Sentry: у плагина `cleanup()` — no-op, пока не включён `delete_through`, а `delete_through` чистит PostgreSQL, а не бакет. Правило бакета на день длиннее `sentry.cleanup.days`: Sentry успевает удалить строки событий из PostgreSQL, и детали ещё существующих событий не начинают отдавать 500. Lifecycle применяется асинхронно, фактический ретеншн — `days + 1…2`. Отдельный CronJob чарта (`sentry.cleanup`) чистит PostgreSQL и nodestore; в шаблоне заданы `activeDeadlineSeconds: 7200`, `concurrencyPolicy: Forbid` и `days = var.sentry_cleanup_days` (по умолчанию 90).

![Жизненный цикл nodestore: cleanup Sentry и lifecycle бакета](docs/assets/habr/nodestore-retention.svg)

*Рисунок 3. Sentry cleanup удаляет строки событий из PostgreSQL на 90-й день, а lifecycle бакета удаляет объекты из S3 на 91-й день и позже.*

### 3.5. Автоскейлинг: HPA по CPU и KEDA по Kafka lag

Автоскейлинг разделён по типу нагрузки:

- **Kafka lag (KEDA):** `ingest-consumer-events` — по лагу группы `ingest-consumer` на топике `ingest-events` (min 1, max 24, порог 5000, activation-порог 500); snuba-консьюмеры — группы `snuba-consumers` и `transactions_group` (min 1, max 12); `sentry-taskworker-ingest` — по лагу группы `taskworker-ingest` на топике `taskworker-ingest` (min 1, max 30). Метрику `kafka_consumergroup_lag` отдаёт Kafka Exporter Strimzi, KEDA читает её из vmselect.
- **CPU (HPA):** relay (до 12 реплик), web и пулы воркеров задач `default`, `long`, `products`.

У пула `taskworker-ingest` HPA чарта выключен (`taskWorker.workers[ingest].autoscaling.enabled: false`): HPA и KEDA на одном Deployment перетягивали бы `replicas`. Воркер задачи из Kafka не читает — их отдаёт `sentry-taskbroker-ingest` по gRPC, поэтому лаг `ingest-events` про этот участок ничего не говорит. Если лаг растёт, а поды не появляются, первым делом смотрите троттлинг брокера: `container_cpu_cfs_throttled_periods_total` на `sentry-taskbroker-ingest`.

Партиции — жёсткий потолок параллелизма консьюмера. Один под с двумя процессами (`sentry.ingestConsumerEvents.concurrency: 2`, чарт передаёт их консьюмеру как `--processes`) — это одно членство в группе: партиции делятся между двумя процессами пода. Поэтому `maxReplicaCount` в [`k8s/keda-ingest-consumer-events.yaml`](k8s/keda-ingest-consumer-events.yaml) равен `numPartitions / concurrency` (сейчас 48 / 2 = 24). При лишних подах каждый получал бы одну партицию, второй процесс простаивал, а группа чаще ребалансировалась.

`pollingInterval` и `cooldownPeriod` в `ScaledObject` не заданы намеренно: KEDA 2.21 применяет их только при `minReplicaCount: 0`, а с `minReplicaCount: 1` они инертны и дают предупреждение при `kubectl apply`. Вместо них задано поведение HPA: `scaleUp.stabilizationWindowSeconds: 0` и `scaleDown.stabilizationWindowSeconds: 300`. Резкий scale-up группы одним шагом нужен потому, что постепенный рост по 4 пода даёт несколько ревизий группы подряд, и arroyo успевает словить таймаут коммита офсетов при ребалансе.

![Карта автоскейлинга: HPA по CPU и KEDA по Kafka lag](docs/assets/habr/autoscaling-map.svg)

*Рисунок 4. Два сигнала автоскейлинга, их триггеры и границы реплик.*

**Relay и taskbroker отдельно не настраиваются.** Taskbroker работает на SQLite: перевести его на PostgreSQL в текущей конфигурации нельзя. Чарт требует прямое подключение к primary и не допускает PgBouncer в transaction-режиме, а Managed PostgreSQL отдаёт подключения через порт 6432 с `pooling_mode = "TRANSACTION"`. Для перехода понадобится прямой доступ к primary и поднятый `max_connections`: каждая реплика открывает 128 соединений, migrate Job — ещё 64.

### 3.6. Вход: Traefik ×2 и health check NLB

Sentry публикуется не стандартным `Ingress`, а `IngressRoute` (`traefikIngressRoute.enabled` в `values_sentry.yaml`): ingest (`/api/<project>/…`, `/api/store`, `/api/0/relays`) должен уходить в `relay`, остальное — в `web`, а в `Ingress` регэкспсы не выразить. Grafana и vmselect остаются обычными `Ingress` с классом `traefik`.

Terraform ставит Traefik сам (`helm_release.traefik` в `terraform/k8s.tf`) из OCI-чарта `oci://ghcr.io/traefik/helm/traefik` версии **43.3.0** в двух репликах с жёстким `topologySpreadConstraints` по зоне (`DoNotSchedule`, `maxSkew: 1`) и PDB `minAvailable: 1`. С одной репликой отказ её зоны роняет весь внешний доступ к Sentry и Grafana.

На сервисе Traefik (`terraform/k8s.tf`) заданы аннотации CCM для проверки NLB: интервал 2 с, таймаут 1 с, порог unhealthy 3, порог healthy 2. Бюджет обнаружения отказа узла — `interval × unhealthy threshold = 2 × 3 = 6 с` плюс задержка применения в балансировщике.

`externalTrafficPolicy: Local` обязателен вместе с такой проверкой: при `Cluster` TCP-проверка NLB отвечает kube-proxy на любом узле, а не Traefik, и узел без пода остаётся в балансировке. С `Local` узлы без пода Traefik исключаются, и трафик не ходит через мёртвую зону транзитом. Плата — при двух репликах на три зоны одна зона всегда без пода Traefik, и она не участвует во внешней балансировке.

![externalTrafficPolicy Local и health check NLB](docs/assets/habr/ingress-local.svg)

*Рисунок 5. NLB исключает узел без пода Traefik из балансировки; бюджет обнаружения отказа — 6 с плюс задержка балансировщика.*

### 3.7. Два способа наблюдать Sentry

![Два способа наблюдать Sentry](docs/assets/habr/monitoring-options.svg)

*Рисунок 6. Экспортёр отдаёт метрики в VictoriaMetrics; плагин Grafana ходит в API Sentry на каждый refresh.*

Экспортёр [sentry-prometheus-exporter](https://github.com/italux/sentry-prometheus-exporter) отдаёт метрики в формате Prometheus: их видно в VictoriaMetrics, есть история и алерты vmalert. Цена — обход всех проектов организации, окружений и окон issue, плюс отдельный запрос `current-release` на каждый открытый issue. На стенде с многими проектами сбор занимает минуты: экспортёр упирается в `scrapeTimeout` и падает с `OOMKilled`. Лечится ограничением списка проектов через ConfigMap `sentry-exporter-config` (`projects=demo-python,demo-nodejs`) и одним gunicorn-воркером с одним thread, потому что каждый воркер собирает метрики сам.

Второй путь — официальный плагин Grafana Labs [grafana-sentry-datasource](https://github.com/grafana/sentry-datasource): он ходит в API Sentry на каждый refresh панели и показывает цифры «как в UI» (сколько issue, сколько событий Sentry принял и отбросил, разрез по проекту, релизу и outcome). Плагин не заменяет экспортёр, а дополняет его.

| Критерий | `sentry-issues-events-overview.json` (экспортёр) | `sentry-issues-events-via-datasource.json` (плагин) |
|---|---|---|
| Источник | VictoriaMetrics: метрики уже записаны | API Sentry на каждый refresh панели |
| Запросов на обновление | 1 PromQL на панель | 1 HTTP в `sentry-web` на панель |
| Нагрузка на Sentry | раз в `scrape_interval` (300 с) | при каждом refresh дашборда |
| История | retention VictoriaMetrics | retention Snuba/ClickHouse |
| Алерты | vmalert | Grafana alerting |
| Если `sentry-web` недоступен | показывает последние записанные значения | панели пустые |
| Метка `release` на issue | есть, ценой дополнительных запросов `current-release` | нет |
| Ресурсы в кластере | под экспортёра 1 vCPU / 1Gi | 0, только Grafana |

Проверка плагина на стенде 15.12.2026 (Sentry 26.11.0, плагин 2.2.12) показала, что часть панелей прямого аналога не имеет:

- `eventsStats` в плагине 2.2.12 возвращает нули: Sentry вывел legacy-датасет `discover` из новых событий, а запросы плагина идут без параметра `dataset`. Исправление — upstream PR [grafana/sentry-datasource#777](https://github.com/grafana/sentry-datasource/pull/777), в релиз 2.2.12 оно не входит;
- у issue нет релиза, поэтому «New issues by release» не воспроизводится; в дашборде плагина есть «Events by release» — это события по релизам;
- у issue нет environment, временного ряда новых issue по проекту плагин не отдаёт — только срез списком или таблицей;
- `statsV2` с `groupBy project` не отдаёт интервалы, поэтому разрез по проектам идёт через `events` с `eventsLimit` 1000;
- панели Kafka в дашборде плагина не воспроизводятся — их знает только экспортёр.

Экспортёр — для алертов, истории за недели и когда Sentry нагружен. Плагин — когда нужны свежие цифры «как в Sentry» и срезы, которых нет в Prometheus. Оба дашборда остаются включёнными.

## 4. Развёртывание

Инфраструктура применяется одним root Terraform-стеком в каталоге [`terraform/`](terraform): там лежат все `*.tf`. Шаблоны values (`values_sentry.yaml.tpl`, `vmks-values.yaml.tftpl`) остаются в корне, там же появляются сгенерированные `values_sentry.yaml`, `vmks-values.yaml` и Secret'ы в `k8s/` — по этим путям их читают `helm` и `kubectl`. Состояние лежит файлом `terraform/terraform.tfstate` (`.gitignore`), `backend` не настроен.

Все команды `terraform` запускаются с `-chdir=terraform`. Порядок установки ниже важен: Helm-чарт Sentry ссылается на ClickHouse, Kafka, PostgreSQL, Valkey, S3 и ScaledObject'ы, поэтому каждая зависимость поднимается раньше Sentry.

![Порядок развёртывания и зависимости](docs/assets/habr/deployment-order.svg)

*Рисунок 7. Что должно быть готово до Helm-релиза Sentry: Terraform, ClickHouse, VictoriaMetrics, KEDA, Kafka и секреты; ScaledObject и мониторинг — после.*

### 4.1. Подготовка инфраструктуры (Terraform)

Terraform создаёт VPC, управляемый Kubernetes с тремя node group (A, D, F), Managed PostgreSQL, Managed Valkey, два бакета Object Storage (`sentry-filestore-*` для артефактов и `sentry-nodestore-*` для сырых событий), DNS-записи, ingress-IP и Traefik 43.3.0.

**Расширения PostgreSQL.** При миграциях Sentry создаёт расширение `btree_gist`, но в Managed PostgreSQL расширениями нельзя управлять командами SQL — они подключаются через API кластера. Поэтому у базы `sentry` в [`postgresql-managed.tf`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/terraform/postgresql-managed.tf) объявлен блок:

```hcl
extension {
  name = "btree_gist"
}
```

Без него post-install hook `sentry-db-init` (`sentry upgrade`) падает с `permission denied to create extension "btree_gist"` и установка Sentry не завершается.

Подготовка окружения:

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

`check-quotas.sh` считает и квоты managed-баз, и зональные лимиты. На свежем облаке `apply` может дойти до создания Valkey и упасть с `not enough quota`, оставив половину стенда созданной, — тогда квоту поднимают или уменьшают пресеты до повторного `apply`.

### 4.2. ClickHouse: оператор, Keeper и кластер

**4.2.1. Altinity clickhouse-operator.** Operator устанавливается вручную. Helm-values задаются в файле [`clickhouse-operator-values.yaml`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/clickhouse-operator-values.yaml): namespace'ы перечислены в `watchNamespaces` (чарт раскладывает его в `watch.namespaces.include`), `onKeeperResourceUpdate: reconcile` остаётся в `configs.files.config.yaml`.

Почему не `configs.files.config.yaml.watch.namespaces` списком: в чарте это таблица `{include, exclude}`, Helm на таком перекрытии пишет `cannot overwrite table with non table` и молча подменяет настройку целиком. В 0.28 оператор ожидает именно таблицу.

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

**4.2.2. ClickHouse Keeper.** ClickHouse с `replicasCount > 1` требует ZooKeeper-совместимый координатор для репликации данных. Используется [ClickHouse Keeper](https://clickhouse.com/docs/guides/sre/keeper/clickhouse-keeper).

```bash
kubectl create namespace clickhouse
kubectl apply -f k8s/clickhouse/clickhouse-keeper-installation.yaml
kubectl -n clickhouse get pods -l clickhouse-keeper.altinity.com/chk=clickhouse-keeper
```

Дождитесь готовности всех трёх подов Keeper.

**4.2.3. Кластер ClickHouse.**

```bash
kubectl apply -f k8s/clickhouse/clickhouse-installation.yaml
kubectl -n clickhouse get clickhouseinstallation sentry-clickhouse
```

В STATUS должно быть `Completed`, поды — в `Running`. Кластер — один шард и три реплики; Keeper обеспечивает кворум 2 из 3 при отказе зоны.

### 4.3. Prometheus Operator CRD и VictoriaMetrics

VictoriaMetrics Operator по умолчанию включает конвертацию Prometheus-совместимых CRD (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, `Probe`, `ScrapeConfig`, `AlertmanagerConfig` из `monitoring.coreos.com`). Если этих CRD нет, оператор падает при старте с ошибкой `if kind is a CRD, it should be installed before calling Start`.

Установите **только CRD** (без Prometheus Operator):

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus-operator-crds prometheus-community/prometheus-operator-crds --version 34.0.0
kubectl get crd | grep monitoring.coreos.com
```

Затем установите VictoriaMetrics K8s Stack. `vmks-values.yaml` генерируется Terraform из шаблона `vmks-values.yaml.tftpl` (IP подставляется автоматически), поэтому `terraform -chdir=terraform apply` должен быть выполнен до `helm`.

```bash
kubectl apply -f k8s/priority-class.yaml
kubectl create namespace vmks
helm upgrade --install vmks oci://ghcr.io/victoriametrics/helm-charts/victoria-metrics-k8s-stack \
  --version 0.100.2 \
  -n vmks \
  -f vmks-values.yaml \
  --wait --timeout=15m
```

**Пароль Grafana.**

```bash
kubectl -n vmks get secret vmks-grafana -o jsonpath='{.data.admin-password}' | base64 -d && echo
```

Логин по умолчанию — `admin` (ключ `admin-user` того же Secret).

Веб-интерфейс Grafana доступен по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik:

```bash
echo "http://grafana.$(terraform -chdir=terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

Публичный вход в метрики — `vmselect` (`vmselect.<IP>.sslip.io`). Prometheus API в кластерном режиме живёт под префиксом `/select/<tenant>/prometheus`, поэтому запросы идут на `http://vmselect.<IP>.sslip.io/select/0/prometheus/api/v1/query`.

### 4.4. KEDA

KEDA масштабирует консьюмеров Sentry по накоплению сообщений в Kafka.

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

Манифесты `ScaledObject` лежат в `k8s/keda-ingest-consumer-events.yaml`, `k8s/keda-snuba-consumers.yaml` и `k8s/keda-taskworker.yaml`. Они применяются после установки Sentry и мониторинга Kafka — в [§4.8](#48-установка-sentry-и-автоскейлинг).

### 4.5. S3: filestore и nodestore

Terraform создаёт бакеты и сервисный аккаунт; чарт Sentry получает настройки из `values_sentry.yaml` (генерируется из `values_sentry.yaml.tpl`). Назначение бакетов, шардинг ключей, lifecycle и cleanup описаны в [§3.4](#34-s3-filestore-и-nodestore).

После установки Sentry проверьте, что nodestore действительно включён:

```bash
kubectl -n sentry get configmap sentry-sentry -o jsonpath='{.data.sentry\.conf\.py}' | grep -A5 SENTRY_NODESTORE
```

Ожидается `SENTRY_NODESTORE = "sentry_nodestore_s3.S3PassthroughDjangoNodeStorage"`. Срок хранения в бакете задаётся lifecycle-правилом Terraform на `var.sentry_cleanup_days + 1` дней.

### 4.6. Kafka на Strimzi

Манифесты — в [`k8s/strimzi/`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/tree/main/k8s/strimzi):

| Файл | Что создаёт |
|---|---|
| `kafka.yaml` | `KafkaNodePool` controller (3 реплики, 10 GiB) и broker (3 реплики, 100 GiB), `Kafka` в режиме KRaft: listener `sasl:9092` (SASL_PLAINTEXT + SCRAM-SHA-512), `default.replication.factor=3` (а также `offsets.topic.replication.factor=3` и `transaction.state.log.replication.factor=3`), `min.insync.replicas=2`, ограниченное хранение (`log.retention.hours=24`, `log.retention.bytes=512 MiB` на партицию), Kafka Exporter |
| `kafka-user.yaml` | `KafkaUser` `sentry` (SCRAM-SHA-512, ACL на все топики и группы) |
| `kafka-pdb.yaml` | PodDisruptionBudget `minAvailable: 2` для брокеров и контроллеров |
| `kafka-metrics-configmap.yaml` | Конфиг JMX Prometheus Exporter для брокеров |
| `vmscrape-kafka.yaml` | VMPodScrape: JMX-метрики брокеров и контроллеров, Kafka Exporter, метрики оператора |

1. Установите оператор Strimzi в namespace `strimzi`:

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

2. Создайте namespace `kafka` и примените манифесты:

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

4. Подключите метрики Kafka к VictoriaMetrics (после [§4.3](#43-prometheus-operator-crd-и-victoriametrics)):

```bash
kubectl apply -f k8s/strimzi/vmscrape-kafka.yaml
kubectl -n vmks get vmpodscrape
```

Метрики снимаются прямо с подов Strimzi, без Yandex Monitoring:

- **JMX Prometheus Exporter** (`:9404`, конфиг [`kafka-metrics-configmap.yaml`](k8s/strimzi/kafka-metrics-configmap.yaml)) — брокеры и контроллеры;
- **Kafka Exporter** (`:9404`, `kafkaExporter` в [`kafka.yaml`](k8s/strimzi/kafka.yaml)) — лаг и offsets консьюмер-групп;
- **Cluster Operator** — состояние кластера.

Снимаем по подам (`VMPodScrape`), а не по сервисам: JMX-порт 9404 есть у подов, но сервис `*-brokers` его не публикует. Проверьте, что метрики доходят:

```bash
curl -s "http://vmselect-vmks-victoria-metrics-k8s-stack.vmks.svc.cluster.local:8481/select/0/prometheus/api/v1/query?query=kafka_consumergroup_lag" | jq '.data.result | length'
```

Ожидаемые метрики: `kafka_server_*` (JMX), `kafka_consumergroup_lag` и `kafka_topic_partition_current_offset` (Kafka Exporter), `strimzi_*` (оператор). Для лага достаточно запроса `sum by (consumergroup) (kafka_consumergroup_lag)`. В дашборде Sentry есть панели Kafka: under-replicated partitions (`sum by (topic) (kafka_topic_partition_under_replicated_partition)`), минимальный ISR (`min by (topic) (kafka_topic_partition_in_sync_replica)`), replication factor (`max by (topic) (kafka_topic_partition_replicas)`) и размер лога по топикам (`sum by (topic) (kafka_log_log_size)`).

5. Проверьте раскладку и RF топиков:

```bash
./scripts/audit-kafka-topics.sh
```

> Сервисный аккаунт `monitoring-viewer-sa` и API-ключ остались в Terraform ([`monitoring.tf`](terraform/monitoring.tf), [`docs/yc-monitoring-auth.md`](docs/yc-monitoring-auth.md)) — их можно переиспользовать для метрик других managed-сервисов Yandex Cloud.

### 4.7. Секреты подключения

**Kafka.** Чарт Sentry ожидает Secret `kafka-credentials` в namespace `sentry` (`externalKafka.sasl.existingSecret: "kafka-credentials"`). Secret должен существовать **до** `helm upgrade --install sentry`, иначе Job `sentry-kafka-provisioning` упадёт с `secret "kafka-credentials" not found`.

Пароль генерирует User Operator Strimzi и кладёт в Secret `kafka/sentry` (ключ `password`). Ключа `username` в этом Secret нет начиная со Strimzi 1.x — имя пользователя совпадает с именем `KafkaUser` (`sentry`). Соберите Secret в namespace `sentry` с ключами, которых ждёт `externalKafka.sasl.existingSecretKeys`:

```bash
kubectl create namespace sentry
kafka_password=$(kubectl -n kafka get secret sentry -o jsonpath='{.data.password}' | base64 -d)
kubectl -n sentry create secret generic kafka-credentials \
  --from-literal=mechanism='SCRAM-SHA-512' \
  --from-literal=username='sentry' \
  --from-literal=password="${kafka_password}"
```

Ключи соответствуют секции `externalKafka.sasl.existingSecretKeys`: `mechanism` — `SCRAM-SHA-512`, `username` — `sentry`, `password` — пароль Kafka. Bootstrap-адрес, который Sentry получает из `values_sentry.yaml`: `kafka-cluster-kafka-bootstrap.kafka.svc.cluster.local:9092`.

**PostgreSQL.** Пароль Managed PostgreSQL генерирует Terraform ([`postgresql-managed.tf`](terraform/postgresql-managed.tf)), а файл Secret `k8s/managed-pg-credentials.yaml` — из шаблона `k8s/managed-pg-credentials.yaml.tpl` ([`templatefile.tf`](terraform/templatefile.tf)). Готовый файл в репозиторий не входит: он создаётся при `terraform -chdir=terraform apply` и перечислен в `.gitignore`.

```bash
kubectl create namespace sentry
kubectl apply -f k8s/managed-pg-credentials.yaml
```

**Redis.** Redis — внешний Yandex Managed Valkey ([`redis-managed.tf`](terraform/redis-managed.tf)), сабчарт Redis в кластере выключен. Чарт читает пароль из Secret `managed-redis-credentials`, ключ `redis-password` (`externalRedis.existingSecretKey` в values). Файл Secret генерирует Terraform:

```bash
kubectl apply -f k8s/managed-redis-credentials.yaml
```

Секрет нужен **до** `helm upgrade --install sentry`, иначе поды упадут на отсутствующем Secret.

### 4.8. Установка Sentry и автоскейлинг

**Порядок зависимостей.** Redis — внешний Yandex Managed Valkey, PostgreSQL — внешний Yandex Managed PostgreSQL, ClickHouse — в кластере через clickhouse-operator (namespace `clickhouse`, `externalClickhouse` в [`values_sentry.yaml.tpl`](values_sentry.yaml.tpl)). Kafka по умолчанию внешняя по отношению к чарту — это Strimzi в namespace `kafka`; встроенный Kafka включается переменной `sentry_incluster_kafka_enabled`. Сначала выполните [§4.2](#42-clickhouse-оператор-keeper-и-кластер) (ClickHouse), [§4.3](#43-prometheus-operator-crd-и-victoriametrics) (CRD и VictoriaMetrics), [§4.4](#44-keda), [§4.6](#46-kafka-на-strimzi) (Strimzi и Kafka), [§4.7](#47-секреты-подключения) (секреты Kafka, PostgreSQL, Valkey), затем команду ниже.

Установка с `values_sentry.yaml`, сгенерированным Terraform:

```bash
kubectl create namespace sentry
helm repo add sentry https://sentry-kubernetes.github.io/charts
helm repo update
helm upgrade --install sentry sentry/sentry --version 37.1.1 -n sentry \
  -f values_sentry.yaml --timeout=7200s --create-namespace
```

**Устанавливается долго:** первый `helm upgrade --install` часто занимает 20–40 минут.

После установки зайдите в Sentry в браузере по адресу, сформированному через sslip.io из публичного IP балансировщика Traefik:

```bash
echo "http://sentry.$(terraform -chdir=terraform output -raw ingress_public_ip).sslip.io"
```

> **sslip.io** — бесплатный wildcard-DNS: `<anything>.<IP>.sslip.io` всегда резолвится в `<IP>`. Не требует делегирования доменной зоны.

**Автоскейлинг ingest-consumer-events.** После установки Sentry, KEDA ([§4.4](#44-keda)) и скрейпов Kafka ([§4.6](#46-kafka-на-strimzi)) примените `ScaledObject` для `sentry-ingest-consumer-events`:

```bash
kubectl apply -f k8s/keda-ingest-consumer-events.yaml
```

- **minReplicaCount:** 1, **maxReplicaCount:** 24 (48 партиций ÷ 2 процесса на под);
- **Триггер Kafka:** `kafka_consumergroup_lag{consumergroup="ingest-consumer", topic="ingest-events"}` — метрику отдаёт Kafka Exporter Strimzi, читается из vmselect. Порог `5000`, activation-порог `500`;
- **Второй триггер:** CPU, 80 % utilization;
- **Поведение HPA:** `scaleUp.stabilizationWindowSeconds: 0`, `scaleDown.stabilizationWindowSeconds: 300`.

Snuba-консьюмеры (`snuba-consumers` и `transactions_group`) скейлятся отдельным манифестом — после scrub-задач они следующие в конвейере и упираются в ClickHouse:

```bash
kubectl apply -f k8s/keda-snuba-consumers.yaml
```

Пул `sentry-taskworker-ingest` — последнее звено перед nodestore — скейлится третьим манифестом по лагу топика `taskworker-ingest`:

```bash
kubectl apply -f k8s/keda-taskworker.yaml
```

- **scaleTargetRef:** `sentry-taskworker-ingest`, **minReplicaCount:** 1, **maxReplicaCount:** 30;
- **Триггер Kafka:** `kafka_consumergroup_lag{consumergroup="taskworker-ingest", topic="taskworker-ingest"}`, порог `5000`, activation-порог `500`;
- **Второй триггер:** CPU, 80 % utilization;
- В `values_sentry.yaml.tpl` у этого пула выключен HPA чарта (`taskWorker.workers[ingest].autoscaling.enabled: false`).

Ключевой момент: воркер не читает Kafka сам, задачи ему отдаёт `sentry-taskbroker-ingest` по gRPC, поэтому партиции топика здесь ни при чём — параллелизм задаётся числом подов. Если лаг растёт, а поды не появляются, смотрите троттлинг брокера: `container_cpu_cfs_throttled_periods_total` на `sentry-taskbroker-ingest`.

Проверка:

```bash
kubectl -n sentry get scaledobject
kubectl -n sentry get scaledobject ingest-consumer-events
kubectl -n sentry get hpa keda-hpa-ingest-consumer-events
kubectl -n sentry get scaledobject taskworker-ingest
kubectl -n sentry get hpa keda-hpa-taskworker-ingest
```

> Триггер по группе `taskworker-ingest` в ScaledObject для ingest-consumer не ставится: это следующее звено конвейера. С Sentry 36 топик читает `sentry-taskbroker-ingest` (consumer group `taskworker-ingest`), а воркерам задачи уходят по gRPC, поэтому по этой группе скейлится отдельный ScaledObject.

### 4.9. Мониторинг Sentry, Kafka и ClickHouse

**4.9.1. Экспортёр Sentry.** После установки Sentry ([§4.8](#48-установка-sentry-и-автоскейлинг)) и VictoriaMetrics ([§4.3](#43-prometheus-operator-crd-и-victoriametrics)) поднимите [sentry-prometheus-exporter](https://github.com/italux/sentry-prometheus-exporter) ([манифест](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/sentry-prometheus-exporter.yaml)): метрики на порту **9790**, путь `/metrics/`.

Токен можно выпустить в UI Sentry: **Settings → Developer Settings → Custom Integrations → Create New Integration** (тип **Internal Integration**). В **Permissions** задайте **Read** для Organization, Project, Issue & Event; для Release выберите **Admin** (только так токен получит `project:releases`). Скопируйте токен после сохранения. Подробнее: [Internal Integration](https://docs.sentry.io/product/integrations/integration-platform/internal-integration/), [как создать auth token](https://docs.sentry.io/api/guides/create-auth-token/).

Или выпустите токен без UI — прямо в базе Sentry через `sentry shell` (так же делает [`scripts/deploy-demo.sh`](scripts/deploy-demo.sh)):

```bash
kubectl -n sentry exec deploy/sentry-web -- sentry shell -c "
from sentry.models import User, ApiToken
u = User.objects.filter(is_superuser=True).order_by('id').first()
t = ApiToken.objects.create(user=u, name='prometheus-exporter',
    scope_list=['org:read','project:read','project:releases','event:read','member:read'])
print('TOKEN=' + t.token)
"
```

Создайте Secret и примените манифесты:

```bash
kubectl -n sentry create secret generic sentry-auth-token --from-literal=token='SENTRY_AUTH_TOKEN'
kubectl apply -f k8s/sentry-prometheus-exporter.yaml
kubectl apply -f k8s/vmscrape-sentry-prometheus-exporter.yaml
```

> **Скоупы экспортёра — только чтение, и демо-скрипту они не подходят.** [`scripts/deploy-demo.sh`](scripts/deploy-demo.sh) создаёт проекты и DSN, ему нужны `org:write` и `project:write`. Скрипт проверяет `access` токена и, если прав на запись нет, выпускает отдельный токен в Secret `sentry-demo-token`; `sentry-auth-token` остаётся read-only для экспортёра.

Импортируйте дашборд [`dashboard/sentry-issues-events-overview.json`](dashboard/sentry-issues-events-overview.json) в Grafana (`Dashboards → New → Import`).

Если проектов много, ограничьте список через ConfigMap (без него экспортёр обходит все проекты организации):

```bash
kubectl -n sentry create configmap sentry-exporter-config \
  --from-literal=projects='demo-python,demo-nodejs' \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n sentry rollout restart deploy/sentry-prometheus-exporter
```

Проверьте, что экспортёр работает:

```bash
# под в Running, без рестартов
kubectl -n sentry get pods -l app=sentry-prometheus-exporter

# в логах нет ошибок DNS, должно быть «projects loaded from API: N»
kubectl -n sentry logs -l app=sentry-prometheus-exporter --tail=20

# VMServiceScrape в статусе operational
kubectl -n vmks get vmservicescrape sentry-prometheus-exporter

# метрики отдаются (первый запрос идёт в API Sentry)
kubectl -n sentry port-forward svc/sentry-prometheus-exporter 9790:9790 &
curl -s --max-time 90 http://localhost:9790/metrics/ \
  | grep -E 'sentry_open_issue_events|sentry_events_total|sentry_issues_bucket'
kill %1

# метрики видны в VictoriaMetrics
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
curl -s "http://vmselect.${LB_IP}.sslip.io/select/0/prometheus/api/v1/query?query=sentry_open_issue_events" \
  | python3 -m json.tool
```

В манифесте заданы лимиты (1 vCPU / 1Gi), а gunicorn запускается одним воркером с одним thread (`--workers 1 --threads 1 --timeout 900`): каждый воркер собирает метрики сам.

**4.9.2. Метрики ClickHouse.** Встроенный Prometheus-endpoint ClickHouse включён в `k8s/clickhouse/clickhouse-installation.yaml` (`spec.configuration.settings`, порт **9363**). Отдельный Service [`k8s/clickhouse-prometheus-service.yaml`](k8s/clickhouse-prometheus-service.yaml) публикует этот порт: оператор Altinity не добавляет 9363 в свои headless-сервисы, а `VMServiceScrape` ищет порт по имени.

```bash
kubectl apply -f k8s/clickhouse-prometheus-service.yaml
kubectl apply -f k8s/vmscrape-clickhouse-server.yaml
```

Метрики оператора — на порту **8888**; манифест [`k8s/vmscrape-clickhouse-operator.yaml`](k8s/vmscrape-clickhouse-operator.yaml) создаёт `VMServiceScrape` в namespace `vmks`:

```bash
kubectl apply -f k8s/vmscrape-clickhouse-operator.yaml
kubectl -n vmks get vmservicescrape clickhouse-operator
```

Дашборд оператора: [Altinity_ClickHouse_Operator_dashboard.json](https://github.com/Altinity/clickhouse-operator/blob/master/grafana-dashboard/Altinity_ClickHouse_Operator_dashboard.json) (`Dashboards → New → Import`, datasource — Prometheus/VictoriaMetrics). Проверка, что метрики ClickHouse доходят:

```bash
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
curl -s "http://vmselect.${LB_IP}.sslip.io/select/0/prometheus/api/v1/label/__name__/values" \
  | python3 -c 'import json,sys; print([n for n in json.load(sys.stdin)["data"] if n.startswith("ClickHouse")][:5])'
```

**4.9.3. Второй дашборд на плагине `grafana-sentry-datasource`.** Плагин ставится чартом Grafana: в `vmks-values.yaml.tftpl` задан `grafana.plugins: [grafana-sentry-datasource]`, а чарт поднимает контейнер с `GF_PLUGINS_PREINSTALL_SYNC` и скачивает плагин при старте. Отдельный образ и `kubectl cp` не нужны. У Grafana зональный RWO-том, поэтому в чарте включена стратегия `Recreate`: без неё новый под встаёт на другой узел, не может приаттачить PVC и висит в `Init:0/1` с `Multi-Attach error`.

Проверьте, что плагин установился:

```bash
kubectl -n vmks exec deploy/vmks-grafana -c grafana -- \
  ls /var/lib/grafana/plugins
```

Создайте источник данных **Sentry** (`Connections → Data sources → Add data source → Sentry`):

| Поле | Значение |
|---|---|
| **URL** | `http://sentry-web.sentry.svc.cluster.local:9000` — Grafana ходит в Sentry внутри кластера |
| **Organization slug** | `sentry` — столько же, сколько у `SENTRY_ORG` в [`scripts/deploy-demo.sh`](scripts/deploy-demo.sh) |
| **Auth token** | токен из §4.9.1 с правами **Read** на Organization, Project, Issue & Event |

Токен экспортёра подходит: плагин только читает. Поле URL и slug можно задать и провижинингом — `jsonData.url`, `jsonData.orgSlug`, `secureJsonData.authToken`, `type: grafana-sentry-datasource`.

Нажмите **Save & test**. Ожидаемый ответ — `1 projects found` (или больше): плагин проверяет доступ к организации, список проектов и окружений. Импортируйте дашборд [`dashboard/sentry-issues-events-via-datasource.json`](dashboard/sentry-issues-events-via-datasource.json) (`Dashboards → New → Import`). В нём три переменные: источник данных, `project` и `environment`.

Проверка после установки:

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

Импорт дашборда из файла — через UI (`Dashboards` → `New` → `Import`) либо `POST /api/dashboards/import`. Блока `__inputs` в JSON нет: `${DS_SENTRY}` — templating-переменная типа `datasource` с плагином `grafana-sentry-datasource`; после импорта выберите в ней datasource `sentry` (плагин должен быть установлен).

Назначение панелей и ограничения плагина (нули на `eventsStats`, отсутствие release/environment у issue, лимит `eventsLimit`) разобраны в [§3.7](#37-два-способа-наблюдать-sentry). Когда [PR #777](https://github.com/grafana/sentry-datasource/pull/777) выйдет в релиз, «события по проектам и релизам» можно будет сделать полноценными временными рядами.

### 4.10. Доступ к Sentry

Sentry доступен через [Traefik](https://traefik.io/) по адресу, сформированному через sslip.io из публичного IP балансировщика:

```bash
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
echo "http://sentry.${LB_IP}.sslip.io"
```

Убедитесь, что `LoadBalancer` Traefik получил внешний IP, совпадающий с `terraform -chdir=terraform output -raw ingress_public_ip`:

```bash
kubectl -n traefik get svc traefik
```

Публикация через `IngressRoute` и настройки NLB описаны в [§3.6](#36-вход-traefik-2-и-health-check-nlb).

### 4.11. Демо-клиенты Sentry

Два HTTP-сервиса (Python / FastAPI и Node.js / Express) с одинаковыми маршрутами для проверки self-hosted Sentry: исключения, сообщения, транзакции, breadcrumbs, контекст. Полная сводка возможностей — в [`docs/sentry-capabilities.md`](docs/sentry-capabilities.md).

| Путь | Описание |
|---|---|
| `GET /health` | Проверка готовности (без DSN) |
| `GET /demo/exception` | Необработанное исключение |
| `GET /demo/capture-exception` | Необработанное исключение (другой текст) |
| `GET /demo/message` | `capture_message` (info + warning) |
| `GET /demo/transaction` | Spans / performance |
| `GET /demo/breadcrumb` | Breadcrumb, затем ошибка |
| `GET /demo/context` | Теги, user, context + message |

Без `SENTRY_DSN` маршруты `/demo/*` отвечают **503**, `/health` всегда **200**.

DSN создаётся автоматически: `scripts/deploy-demo.sh` заводит проекты `demo-python` и `demo-node` в Sentry, выпускает для них ключи и кладёт DSN в Secret'ы `sentry-dsn-python` (namespace `demo-python`) и `sentry-dsn-node` (namespace `demo-nodejs`). Образы собраны в `ghcr.io/patsevanton/sentry-v37-yc-k8s-elastic` workflow `.github/workflows/docker.yml` с тегами `demo-python-<semver>`, `demo-node-<semver>` и `-latest`; в манифестах указаны `demo-python-1.68.0` / `demo-node-1.68.0`.

Одна команда из корня репозитория:

```bash
./scripts/deploy-demo.sh
```

Скрипт берёт `SENTRY_URL` из `terraform -chdir=terraform output -raw sentry_url`, находит или создаёт API-токен Sentry (Secret `sentry/sentry-demo-token`), создаёт проекты и DSN, применяет Deployment и Service демо-клиентов, ждёт rollout и проверяет, что issues появились.

Переменные: `SENTRY_URL`, `SENTRY_ORG` (по умолчанию `sentry`), `SENTRY_TEAM` (`sentry`), `DEMO_NAMESPACE_PYTHON` (по умолчанию `demo-python`), `DEMO_NAMESPACE_NODE` (`demo-nodejs`). Namespace'ы в манифестах демо записаны как плейсхолдеры `${DEMO_NAMESPACE_PYTHON}` / `${DEMO_NAMESPACE_NODE}`; `deploy-demo.sh` и `bootstrap-sentry-projects.sh` подставляют их через `envsubst`, поэтому переопределение переносит и Secret'ы, и Deployment/Service.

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

Переменная `DEMO_AUTO_EXCEPTION_INTERVAL_SEC` в манифестах demo (и при локальном запуске) задаёт интервал автоматической отправки исключений в Sentry; `0` отключает. По умолчанию 5 реплик × 1 событие в секунду на клиент — готовый поток событий для проверки KEDA и ingest. Откройте проект в Sentry и убедитесь, что появились issues и (при включённом performance) транзакции.

### 4.12. Chaos Mesh

[Chaos Mesh](https://chaos-mesh.org/) — платформа fault injection в Kubernetes: убивает поды, задерживает и теряет сетевые пакеты, нагружает CPU/память, имитирует сбои дисков. Устанавливается в namespace `chaos-mesh`:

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

Проверка и доступ к дашборду:

```bash
kubectl -n chaos-mesh get pods
kubectl -n chaos-mesh port-forward svc/chaos-dashboard 2333:2333 &
# Откройте http://localhost:2333
```

Примеры экспериментов:

- [k8s/chaos/kill-sentry-web.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-web.yaml) — убийство пода `sentry-web` каждые 5 минут (`Schedule` + `PodChaos`);
- [k8s/chaos/delay-clickhouse.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/delay-clickhouse.yaml) — задержка сети 200 мс из namespace `sentry` в ClickHouse на 5 минут (`NetworkChaos`);
- [k8s/chaos/kill-kafka-broker.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-kafka-broker.yaml) — убийство одного брокера Strimzi каждые 10 минут; кластер держит `default.replication.factor=3`, `min.insync.replicas=2` и PDB `minAvailable: 2`, потери данных нет;
- [k8s/chaos/kill-redis-master.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-redis-master.yaml) — сценарий для in-cluster Redis (`redis_enabled = true`); на текущем стенде managed Valkey, поэтому эксперимент не применяется;
- [k8s/chaos/kill-sentry-relay.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/kill-sentry-relay.yaml) — убийство одного пода `sentry-relay` каждые 5 минут;
- [k8s/chaos/partition-sentry-postgres.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/partition-sentry-postgres.yaml) — разрыв сети из namespace `sentry` к хостам Managed PostgreSQL на 5 минут; хосты уникальны для стенда, их надо заменить;
- [k8s/chaos/stress-snuba-api.yaml](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/k8s/chaos/stress-snuba-api.yaml) — CPU-нагрузка 80 % на одном поде `snuba-api` 5 минут.

> В Chaos Mesh 2.8 у `PodChaos` больше нет поля `spec.scheduler`: периодичность задаётся через `Schedule`, у `NetworkChaos` с `target` обязателен `spec.target.mode`.

Применение и остановка:

```bash
kubectl apply -f k8s/chaos/kill-sentry-web.yaml
kubectl apply -f k8s/chaos/delay-clickhouse.yaml
kubectl -n chaos-mesh delete schedule kill-sentry-web
kubectl -n chaos-mesh delete networkchaos delay-clickhouse
```

`TimeChaos` в набор не вошёл: Linux time namespace виртуализирует только `CLOCK_MONOTONIC` и `CLOCK_BOOTTIME`, а `CLOCK_REALTIME`, которым подписываются логи и события, в namespace не переносится — см. [time_namespaces(7)](https://man7.org/linux/man-pages/man7/time_namespaces.7.html). `TimeChaos` сдвигает monotonic/boottime-offset, поэтому «часы в логах» им не проверить, а для Sentry это не тот механизм, который нужен.

После прогона проверяйте `kubectl -n chaos-mesh get podchaos,networkchaos,stresschaos,timechaos,schedule`: `Schedule` остаётся и стреляет снова, разовые объекты надо удалять.

## 5. Проверка

### 5.1. Чек-лист после установки

```bash
# Поды и Job'ы Sentry
kubectl -n sentry get pods
kubectl -n sentry get jobs

# Кластеры ClickHouse и Kafka
kubectl -n clickhouse get clickhouseinstallation sentry-clickhouse
kubectl -n kafka get kafka kafka-cluster
kubectl -n clickhouse get pods
kubectl -n kafka get pods

# Раскладка, RF и ISR топиков Kafka
./scripts/audit-kafka-topics.sh

# Автоскейлинг
kubectl -n sentry get scaledobject
kubectl -n sentry get hpa

# Скрейпы мониторинга
kubectl -n vmks get vmservicescrape
kubectl -n vmks get vmpodscrape

# Внешние адреса
LB_IP=$(terraform -chdir=terraform output -raw ingress_public_ip)
curl -s -o /dev/null -w '%{http_code}\n' "http://sentry.${LB_IP}.sslip.io/"
echo "http://grafana.${LB_IP}.sslip.io"
```

Проверьте в Sentry, что демо-клиенты создали issues и транзакции, в Grafana — что оба дашборда Sentry отдают данные, а в VictoriaMetrics — что есть метрики Sentry, Kafka и ClickHouse. Метрики Kafka проверяются запросом из [§4.6](#46-kafka-на-strimzi), экспортёра — из [§4.9](#49-мониторинг-sentry-kafka-и-clickhouse).

### 5.2. Проверка манифестов без кластера

```bash
./scripts/validate-manifests.sh
```

Скрипт рендерит все манифесты `k8s/` и `demo/` через `envsubst` и проверяет их по схемам Kubernetes 1.35 и CRD-каталогу через `kubeconform` и `yamllint`. Та же проверка запускается в CI ([`.github/workflows/checks.yml`](.github/workflows/checks.yml)) на `pull_request` и `push`; подробности — в [`docs/manifest-checks.md`](docs/manifest-checks.md).

### 5.3. Служебные скрипты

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

## 6. Отказоустойчивость

### 6.1. Раскладка по зонам

![Раскладка 1/1/1 по зонам](docs/assets/habr/zone-layout.svg)

*Рисунок 8. При жёстком spread по зонам потеря одной колонки оставляет 2 из 3 копий Kafka, Keeper и ClickHouse.*

Чтобы потеря зоны не уносила кворум, поды разведены жёстким `topologySpreadConstraints` по `topology.kubernetes.io/zone` (`whenUnsatisfiable: DoNotSchedule`, `maxSkew: 1`):

| Компонент | Манифест | Что даёт 1/1/1 |
|---|---|---|
| ClickHouse | [`k8s/clickhouse/clickhouse-installation.yaml`](k8s/clickhouse/clickhouse-installation.yaml) | три реплики одного шарда в трёх зонах, потеря зоны оставляет две |
| ClickHouse Keeper | [`k8s/clickhouse/clickhouse-keeper-installation.yaml`](k8s/clickhouse/clickhouse-keeper-installation.yaml) | кворум 2 из 3 переживает потерю зоны, а не остаётся с одним голосом |
| Kafka (брокеры и контроллеры) | [`k8s/strimzi/kafka.yaml`](k8s/strimzi/kafka.yaml) | по одному брокеру и контроллеру на зону; `min.insync.replicas=2` продолжает выполняться |

Тем же жёстким spread разложены `vmstorage` (3 → 1/1/1), `vmselect` (3 → 1/1/1), `vminsert` (2 → 1/1/0), `vmagent` и `kube-state-metrics` (по 2 в разных зонах). Ограничение жёсткое намеренно: на мягком `ScheduleAnyway` планировщик может собрать две реплики в одной зоне, и тогда отказ именно этой зоны роняет кворум. Раскладка действует при планировании — уже запущенные поды не переезжают. Применение манифестов меняет StatefulSet, и операторы перекатывают поды по одному; после переката проверьте `kubectl get pods -o wide`, что поды действительно разложены по зонам.

Плата за жёсткий spread — ожидание возврата потерянной зоны: у `vmstorage` (10 GiB) и `vmselect` (1 GiB) PVC зональный, а `vminsert` без PVC всё равно держится в `Pending` до возврата зоны. У ClickHouse, Keeper и Kafka PVC тоже зональные (`yc-network-ssd`): под возвращается только в свою зону.

### 6.2. Сценарии отказа и запуск теста

Стенд занимает три зоны (`ru-central1-a`, `ru-central1-d`, `ru-central1-f`), по одной node group в каждой. Отказ зоны моделируется тремя способами:

- `--method stop` (по умолчанию) — остановка ВМ узла: `yc compute instance stop --id`. Гость гасится штатно, сокеты закрываются `FIN`/`RST`, клиент сразу видит обрыв. Проверяется сценарий «узел пропал»: managed node group пересоздаёт ВМ, поды возвращаются.
- `--method drop` — сетевая изоляция всей зоны через `iptables DROP`. На узлах зоны поднимается DaemonSet [`k8s/chaos/zone-isolate-daemonset.yaml`](k8s/chaos/zone-isolate-daemonset.yaml), который ставит `DROP` на `INPUT`, `OUTPUT` и `FORWARD` и снимает правила сам через `--drop-timeout`. Пакеты пропадают молча: клиент висит до сетевого или прикладного таймаута, kubelet теряет apiserver и узел уходит в `NotReady`. Это ближе к реальной потере зоны — именно в таких условиях проявляются ошибки автоматического переключения ([разбор на стенде Mindbox](https://habr.com/ru/companies/mindbox/articles/1114600/)).
- `--method nlb-disable` — отключение зоны на Network Load Balancer Traefik (`yc load-balancer nlb disable-zones`). Узлы и поды остаются живы, гаснет только доставка внешнего трафика: официально поддерживаемый облаком способ учений, без остановки ВМ и без firewall-мусора. Внутрикластерный трафик продолжает ходить, поэтому полной изоляции зоны метод не даёт — для неё остаются `stop` и `drop`.

Ни один режим не делает `drain`: поды не вытесняются, а теряют узел или внешний маршрут. Сценарий разрушительный — запускайте его только на одноразовом стенде.

**Как запускать.** Проверку выполняет [`scripts/test-zone-failure.sh`](scripts/test-zone-failure.sh):

```bash
# интерактивно: покажет узел и спросит подтверждение
./scripts/test-zone-failure.sh --zone ru-central1-a

# без вопросов, для автоматизации
./scripts/test-zone-failure.sh --zone ru-central1-f --yes

# снять замер отказа и не ждать возврата узла
./scripts/test-zone-failure.sh --zone ru-central1-d --no-restore --yes

# сетевая изоляция всей зоны через iptables DROP (ближе к реальной потере зоны)
./scripts/test-zone-failure.sh --zone ru-central1-d --method drop --yes

# отключение зоны на NLB: узлы живы, гаснет только внешний трафик.
# зону выбирайте по фактической раскладке подов Traefik:
#   kubectl -n traefik get pods -o wide
./scripts/test-zone-failure.sh --zone <зона с репликой Traefik> \
  --method nlb-disable --yes
```

Перед прогоном скрипт делает preflight: раскладка ClickHouse, Keeper, Kafka (брокеры и контроллеры) и `vmstorage` должна быть 1/1/1. На топологии 2/1/0 отказ зоны с двумя подами роняет кворум, и тест измеряет не то, поэтому прогон останавливается до каких-либо действий. Флаг `--force` оставляет только `WARN` — для осознанных экспериментов на «плохой» топологии.

| Флаг | По умолчанию | Что задаёт |
|---|---|---|
| `--zone` | — (обязателен) | зона, которая выводится из строя |
| `--method` | `stop` | способ отказа: `stop`, `drop` или `nlb-disable` |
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

![Алгоритм test-zone-failure.sh: preflight, три метода отказа, восстановление](docs/assets/habr/zone-test-flow.svg)

*Рисунок 9. Порядок шагов теста отказа зоны и различия методов `stop`, `drop` и `nlb-disable`.*

Мастер managed-БД не падает вместе с узлом: хост базы — отдельная ВМ, и похостовой остановки в API нет. Поэтому в режиме `stop` скрипт после остановки узла принудительно переводит мастер в живую зону: `yc managed-postgresql cluster start-failover --host <реплика>` и `yc managed-redis cluster start-failover --failover-type switch-from-hostnames`. Если мастер уже вне отключаемой зоны, шаг пропускается. В режиме `drop` мастер не трогается: `iptables` на узлах кластера не задевает хосты managed-сервиса, и проверяется только data plane Sentry.

Бюджет обнаружения отказа NLB — `interval × unhealthy threshold = 2 × 3 = 6 с` плюс задержка применения в балансировщике (настройки — в [§3.6](#36-вход-traefik-2-и-health-check-nlb)). Скрипт резолвит `ingress_public_ip` и шлёт нагрузку и HTTP-проверки на публичный `sentry.<IP>.sslip.io`, то есть балансировщик входит в путь трафика.

**Отчёт** складывается в `artifacts/zone-failure-<время>/`:

- `report.md` — тайминги (когда узел стал `NotReady`, когда пропал и вернулся Sentry, когда поды зоны снова `Running`), состояние компонентов до и после;
- `report.json` — те же данные для сравнения прогонов, включая `pending_reasons` (причина `PodScheduled` у каждого застрявшего пода), блок `load` (принятый темп, p99, доля 429 и доля ошибок до/во время/после отказа), `alerts` (какие алерты vmalert были firing, в какие секунды открылись и закрылись, и был ли алерт firing ещё до изоляции зоны), пик under-replicated partitions, время стабилизации данных (`data_stabilized`) и блок `nlb` для режима `nlb-disable`;
- `load.csv` — сырые ответы ingest-endpoint от нагрузочной пробы (`epoch,status,latency_ms`), `load-probe.log` — её лог;
- `snapshot.log` — сырые снимки раскладки, реплик ClickHouse, Kafka, PostgreSQL и Valkey.

**Влияние на приём событий.** Параллельно с отказом скрипт шлёт события в Sentry с темпом `--load-rps` (по умолчанию 1 событие/с) на DSN демо-клиента и считает ответы ingest-endpoint. В отчёте появляется таблица «до / во время / после»: принятый темп, p99, доля 429 и доля ошибок. Это то, что видит SDK клиента, а не состояние подов: просадка приёма при живых подах видна именно здесь. Если DSN не найден, проба пропускается с `WARN`, а в `report.json` остаётся `load.enabled: false`.

Сценарий «отказ зоны под нагрузкой» — тот же тест с ненулевым темпом:

```bash
# 20 событий/с на DSN демо-клиента, вся зона F изолирована на 600 с
./scripts/test-zone-failure.sh --zone ru-central1-f --method drop \
  --drop-timeout 600 --load-rps 20 --yes

# свой DSN вместо Secret демо-клиента
./scripts/test-zone-failure.sh --zone ru-central1-d --method stop \
  --load-rps 5 --load-dsn "$SENTRY_DSN_PERF" --yes
```

Темп выбирается так, чтобы проба не перенасыщала ingest сама по себе. Отдельно смотрите, поднялись ли алерты: тест, который прошёл без единого алерта при видимой просадке приёма, — это не «всё хорошо», а дыра в мониторинге.

**Что считать нормой.**

| Компонент | Что происходит при отказе зоны | Норма |
|---|---|---|
| ClickHouse (1 shard × 3 реплики) | под в отказавшей зоне пропадает, две живые реплики продолжают принимать запись и чтение | `system.clusters` показывает 2 живых хоста; в окне отказа возможны ошибки на переключении реплики, дальше запросы идут |
| ClickHouse Keeper | остаются два голоса из трёх | `SELECT count() FROM system.zookeeper WHERE path = '/'` отвечает |
| Kafka | в зоне теряются один брокер и один контроллер, остаются 2 + 2 | запись с `acks=all` не останавливается, `under-replicated partitions` больше нуля в окне отказа и возвращается к нулю после |
| Managed PostgreSQL | три хоста в A, D и F; при потере зоны остаются два хоста, managed-сервис переводит мастера | Sentry переподключается через особый FQDN мастера `c-<id>.rw.mdb.yandexcloud.net`; скрипт дополнительно уводит мастера из отказавшей зоны, потому что хост базы — отдельная ВМ |
| Sentry | поды отказавшей зоны перезапускаются на живых узлах, `web` и `relay` масштабируются HPA | UI и ingest отвечают после возврата узла; в окне отказа возможны 5xx и таймауты, клиенты их ретраят |
| Redis | Yandex Managed Valkey: мастер и две реплики в A, D и F, failover переключает сервис, особый FQDN мастера не меняется | Sentry переподключается сам; при failover теряется неотданный буфер (persistence off), принятые события уже в Kafka |
| Traefik | две реплики контроллера в разных зонах (`DoNotSchedule`), балансировщик внешний | адрес Sentry резолвится и отвечает всё время, пока жива хотя бы одна зона с репликой |
| Наблюдаемость | метрики с отказавшей зоны пропадают, но сбор идёт с живой реплики `vmagent`, а `kube_*` — с живой реплики `kube-state-metrics` | Grafana и vmselect на живых узлах отвечают, `vmstorage` и `vmselect` переживают потерю одной реплики |

Провалом считаются: потеря кворума Keeper, остановка записи в Kafka, поды остановленного узла, оставшиеся `Pending` после `Ready` узла (кроме зонального PVC — он возвращается только со своей зоной), и Sentry, не восстановившийся за `--wait-timeout`. Восстановление подов считается по конкретному узлу, а не по зоне: часть подов после отказа переезжает в другую зону, и «подов в зоне стало как было» не выполняется уже никогда.

**Ручной сценарий**, если скрипт недоступен:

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

### 6.3. Результаты 31.12.2026

Текущая конфигурация: зоны A/D/F, Traefik 43.3.0, Kafka 4.4.0, Sentry 37.1.1; в F два узла. Отсчёт — от включения отказа.

| Прогон | `NotReady` | Возврат узла / зоны | Поды зоны `Running` | Данные стабильны | Полное восстановление |
|---|---|---|---|---|---|
| `stop`, зона `ru-central1-d`, узел `cl1krkcaqoa9ge3e6reb-opaf` | 73 с | 192 с, ВМ подняла node group | 233 с | 249 с | 308 с |
| `drop`, зона `ru-central1-f`, вся зона, изоляция 600 с | 97 с | 663 с, правила снял таймер | 682 с | 804 с | 866 с |
| `nlb-disable`, зона `ru-central1-a`, 180 с | — (узлы живы) | 228 с, зона возвращена в NLB | — (поды не трогались) | 244 с | 303 с |

![Восстановление после отказа зоны](docs/assets/habr/zone-recovery.svg)

*Рисунок 10. Тайминги восстановления для `stop` зоны D и `drop` зоны F.*

Приём событий во время отказа:

![Приём событий во время отказа зоны](docs/assets/habr/zone-load.svg)

*Рисунок 11. Приём событий во время отказа зоны. Это проверка отказа, а не замер ёмкости: темп пробы около 1 события/с.*

- **`stop`, зона D.** 1.0 события/с, 0 ошибок, p99 88 мс. Мастер PostgreSQL и Valkey остался в A — failover не потребовался. Полное восстановление за 308 с.
- **`drop`, зона F.** 0.95 события/с, 4 ошибки (0.54 %), p99 100 мс. Поднялся `ServiceDown` на 298 с и оставался firing до конца прогона (последний опрос на 690 с). Живых реплик ClickHouse было меньше трёх с 175 с, under-replicated partitions выросли до 302 и вернулись к нулю к 804 с. Полное восстановление за 866 с.
- **`nlb-disable`, зона A.** 1.0 события/с, 0 ошибок, p99 88 мс — но обе реплики Traefik в этом прогоне стояли в D и F, поэтому зона A не участвовала в трафике, и эффект вывода зоны из балансировки не измерялся. Актуальный замер для зоны с репликой Traefik вынесен в [issue #65](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/65).

Замеры на прежней топологии и других версиях компонентов сюда не переносятся: это другая конфигурация. Нагрузочные результаты (ёмкость, latency S3, objects/event, выбор кодека) — тема следующего раздела и отдельных прогонов.

### 6.4. Chaos Mesh: результаты 31.12.2026

Вместо `Schedule` создавались разовые объекты с теми же селекторами; после проверки все удалены:

- `pod-kill` `sentry-web` — HTTP 503 около 20 с, новый под Ready и HTTP 302 через 25 с;
- `pod-kill` `sentry-relay` — единственный под пересоздан, Ready через ~20 с, события продолжили приниматься;
- `pod-kill` брокера Kafka — `under-replicated partitions` 1 → 0 за ~35 с, без потери топиков, `audit-kafka-topics.sh` после теста пройден;
- `delay-clickhouse` (200 мс, 5 мин) — `AllInjected` → `AllRecovered`, приём событий не прерывался;
- `stress-snuba-api` (CPU 80 %, 5 мин) — под оставался Ready, HTTP и demo-эндпоинты отвечали, `AllRecovered`;
- `partition-sentry-postgres` (5 мин, все три хоста Managed PostgreSQL) — `AllInjected` → `AllRecovered`, после снятия HTTP 302, demo-эндпоинты 200.

`kill-redis-master` не запускался: на стенде Managed Valkey, а не in-cluster Redis.

### 6.5. Ограничения теста отказа

- PVC ClickHouse, Keeper и Kafka зональные (`yc-network-ssd`). Под возвращается только в свою зону, поэтому до возврата узла он остаётся `Pending`. Это ожидаемое поведение, а не зависший rollout.
- После отказа свободной ёмкости в живых зонах меньше, и часть подов без PVC может остаться `Pending`, пока группа узлов не добавит узел; запас ёмкости по зонам — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда».
- Поды Sentry (snuba, taskworker, ingest-consumer) не разведены по зонам: у чарта нет `topologySpreadConstraints`. Отказ зоны для них — это перезапуск на живых узлах, а не мгновенное переключение.
- `tolerationSeconds` задан явно, а не оставлен дефолтным 300 с: у stateless-подов Sentry (`global.tolerations` в `values_sentry.yaml.tpl`), vmselect/vminsert/vmagent/vmalert и Traefik — 15 с, у ClickHouse, Keeper, Kafka, vmstorage, Grafana и Alertmanager — 60 с. Иначе под на мёртвом узле пять минут считается живым, и трафик продолжает на него идти.
- Принудительный failover мастера PostgreSQL и Valkey — односторонний: после прогона мастер остаётся в живой зоне и обратно скрипт его не возвращает. Это осознанно: возвращать мастер в только что отказавшую зону незачем.
- Жёсткая раскладка применяется только при планировании и не двигает существующие поды. Если ClickHouse, Keeper или Kafka уже стоят не 1/1/1, их PVC привязаны к своим зонам, и после применения манифестов под, которому не хватило зоны, останется `Pending`. На чистой установке раскладка сразу даёт 1/1/1; на работающем стенде поды с зональными PVC нужно пересоздавать осознанно: реплика ClickHouse догоняет данные сама, а Keeper — только пока жив кворум двух других подов.
- Это тест потери зоны, а не планового обслуживания. Для `drain` действуют PDB: у Kafka `minAvailable: 2`, а у ClickHouse и Keeper оператор Altinity создаёт по одному PDB на кластер с `maxUnavailable: 1` (`chi-sentry-clickhouse-sentry-cluster` и `chk-clickhouse-keeper-keeper-cluster`; `pdbManaged` по умолчанию включён). То есть одновременно вытесняется не больше одного пода из трёх, а отказ зоны PDB не ограничивает: остановка ВМ узла — недобровольное прерывание.
- Режим `drop` снять досрочно нельзя: пока правила `DROP` стоят, kubelet недоступен и `kubectl exec` до узла не доходит. Изоляция снимается только по таймеру `--drop-timeout`. Если контейнер DaemonSet будет убит раньше, правила останутся до перезагрузки ВМ — поэтому режим допустим только на одноразовом стенде.

## 7. Нагрузочное тестирование

### 7.1. Как устроен тест S3 nodestore

Скрипт [`scripts/test-nodestore-perf.sh`](scripts/test-nodestore-perf.sh) проверяет, что S3 выдерживает профиль записи Sentry, и показывает, сколько объектов на событие реально пишет nodestore. Он не меняет конфигурацию Sentry: только применяет ConfigMap/Secret и Job'ы в namespace `sentry`. Нагрузку можно разложить на несколько шардов (`--shards`), включить плавный выход на целевую интенсивность (`--ramp`) и подмешать транзакции (`--transaction-ratio`), чтобы проверить не только ошибки, но и запись в ClickHouse.

Минимальный прогон для проверки самого стенда:

```bash
# 20 событий/с, 5 минут, с прямым замером S3
./scripts/test-nodestore-perf.sh --yes
```

Целевой профиль для текущего стенда A/D/F описан в [issue #64](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/64):

```bash
# 1200 событий/с, 30 минут, 12 шардов, 15 % транзакций, ramp 5 минут,
# 24 проекта (по DSN на партицию), 30000 объектов в прямом замере S3.
./scripts/test-nodestore-perf.sh --rps 1200 --duration 1800 --shards 12 \
  --workers 16 --ramp 300 --transaction-ratio 0.15 --projects 24 \
  --s3-objects 30000 --s3-concurrency 96 --yes
```

Несколько DSN важнее, чем кажется. Sentry выбирает партицию топика `events` по ключу проекта, поэтому весь поток событий одного проекта уходит в одну партицию: ни число партиций, ни число консьюмеров здесь не помогают, один брокер получает всю запись и его лог не успевает чиститься по retention. `--projects N` создаёт проекты `perf-1..perf-N` (скрипт [`scripts/bootstrap-perf-projects.sh`](scripts/bootstrap-perf-projects.sh)) и раскладывает threads по их DSN; `--dsns a,b,c` передаёт готовый список.

Перед запуском скрипт проверяет, что в `sentry.conf.py` действительно `SENTRY_NODESTORE = "sentry_nodestore_s3...`, что есть ключи `NODESTORE_S3_*` и DSN (по умолчанию — Secret `demo-python/sentry-dsn-python`, создаётся `./scripts/deploy-demo.sh`). Если Sentry ещё на старом бэкенде, скрипт останавливается с подсказкой.

Что запускается:

| Job | Что делает |
|---|---|
| `nodestore-perf-s3bench-*` | PUT и GET объектов того же размера и с той же раскладкой ключей, что у плагина (`nodestore/xx/xxxx/...`), с zstd. Даёт latency Object Storage без Sentry |
| `nodestore-perf-loadgen-*-s<N>` | По одному на шард: события и транзакции через Sentry SDK с заданным RPS; считает принятые, rate-limited, ошибки, latency `capture_event` (p50/p95/p99/p99.9), прирост объектов и байт в бакете |

Отчёт — `artifacts/nodestore-perf-<UTC>/report.md` плюс `loadgen.json` (сводка по всем шардам), `shard-*.json`, `s3bench.json` и сырые логи в `raw/`. В отчёте: фактический темп, objects/event, Kafka lag группы `ingest-consumer` до и после. Положительный результат — события приняты без 429, лаг консьюмеров не растёт, objects/event в разумных пределах (`--settle` даёт консьюмерам дописать хвост), p99 `capture_event` в пределах секунд.

Флаги: `--rps`, `--duration`, `--warmup`, `--settle`, `--workers`, `--event-bytes`, `--shards`, `--ramp`, `--transaction-ratio`, `--projects`, `--dsn`, `--dsns`, `--note`, `--s3-objects`, `--s3-concurrency`, `--skip-s3bench`, `--no-bucket-stat`, `--artifacts-dir`, `--keep`, `--yes`. `--note` пишет метку в `report.md` (например, какая компрессия включена) — удобно для A/B. `--settle` (по умолчанию 60 с) — пауза после отправки перед подсчётом бакета и снятием Kafka lag.

Ограничения теста:

- события идут в реальный Sentry и остаются в бакете до lifecycle, поэтому тест лучше гонять на стенде;
- `--no-bucket-stat` отключает листинг бакета: на 100M+ объектов он занимает минуты, но без него objects/event не считается;
- подсчёт бакета включает фоновый трафик демо-клиентов; для чистого замера остановите их на время прогона или вычтите baseline;
- Job'ы ставят пакеты при старте (`python:3.12-slim` + `pip install`), им нужен исходящий интернет;
- транзакции в nodestore не пишутся, поэтому objects/event зависит от доли транзакций и от того, успели ли события дойти до S3 к моменту подсчёта.

### 7.2. Актуальный профиль и методика

На текущем стенде A/D/F после перехода на Sentry 37.1.1, Strimzi 1.4.0 и Kafka 4.4.0 подтверждённого end-to-end нагрузочного прогона нет. Прежние замеры на других версиях, узлах и топологиях здесь не приводятся: это другая конфигурация.

Чтобы получить актуальные цифры, [issue #64](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/64) фиксирует условия и профиль: 1200 событий/с, 1800 с, 12 шардов, 15 % транзакций, 24 DSN, ramp 300 с, отдельный прямой замер S3 на 30 000 объектов с concurrency 96. Перед прогоном фиксируются git commit, версии чартов и фактическая раскладка узлов и подов; демо-клиенты останавливаются или замеряется их baseline.

Что фиксируется в отчёте и обсуждении:

- цель/факт, доля плана, ошибки отправки и ответы 429;
- `capture_event` p50/p95/p99/p99.9;
- Kafka lag `ingest-consumer` и `taskworker-ingest` до и после;
- рестарты контейнеров и их причины;
- `Timed out ProduceRequest`, сжатие ISR, throttling брокеров;
- приём relay и основной bottleneck: relay, ingest-consumer, taskbroker, taskworker, Kafka или S3;
- PUT/GET latency S3 и ops/s;
- прирост объектов и байт, objects/event с оговоркой про `--settle`;
- раскладка по партициям `events` при нескольких DSN;
- вердикт: где именно упирается конвейер и что менять.

### 7.3. На что смотреть при разборе результата

Несколько архитектурных правил, которые не зависят от конкретного прогона и помогают читать отчёт:

- **Поток событий упирается не в S3, так в конвейер relay → Kafka → ingest-consumer.** Пока консьюмер не успевает, события копятся в топике `ingest-events`, а objects/event падает, потому что до nodestore они ещё не дошли. Сначала смотрите Kafka lag, потом на бакет.
- **Партиции — жёсткий потолок параллелизма консьюмера.** `maxReplicaCount` у `ingest-consumer-events` держите равным `numPartitions / concurrency` (48 / 2 = 24). Партиции выше 48 не поднимут запись в nodestore: параллелизм задаётся числом подов и процессов, а каждый ждёт PUT в S3.
- **Партиции не лечат пул воркеров задач.** `sentry-taskworker-ingest` Kafka не читает: задачи отдаёт `sentry-taskbroker-ingest` по gRPC, его диспетчер один, пишет в SQLite и ограничен CPU. При разборе потолка первым делом смотрите его троттлинг (`container_cpu_cfs_throttled_periods_total`), а уже потом поднимайте `maxReplicaCount`.
- **Один высоконагруженный проект — одна партиция.** `events` партиционируется по ключу проекта: один шумный проект греет одну партицию и одного брокера-лидера. Для реальной инсталляции поможет разделение проекта или собственный ключ партиционирования, а не наращивание партиций.
- **`log.retention` должен покрывать худший лаг.** Если retention удалит сегменты ниже закоммиченного офсета, консьюмер на `auto.offset.reset=error` падает с `Offset out of range` и уходит в `CrashLoopBackOff`. Запас по retention или алерт на лаг дешевле ручного сброса офсетов.
- **Буфер relay живёт в Managed Valkey.** `maxmemory-policy: allkeys-lru` и персистентность `OFF` заданы на кластере: при переполнении вытесняются старые ключи, теряется только неотданный буфер, принятые события уже в Kafka. Память ограничена пресетом `hm3-c4-m16` — 16 GiB RAM на хост; выше нужен следующий пресет или больше шардов.
- **Генератор должен выходить на темп без потери окна замера.** Threads вступают последовательно внутри `--ramp`; момент вступления — `RAMP × worker_id / WORKERS`. Если фактический темп ниже плана, сначала смотрите долю от плана и недодачу генератора, а не только состояние стенда.
- **ClickHouse: один шард и три реплики.** Сейчас все вставки идут в один шард, а реплики дублируют запись. Для роста записи в ClickHouse нужен второй шард (2 × 2), а не только новые реплики.

### 7.4. Компрессия Kafka в relay: `lz4` или `zstd`

Relay сжимает батчи перед записью в Kafka (`compression.type` в `kafka_config`). Значение задаёт переменная `relay_kafka_compression` ([`terraform/variables.tf`](terraform/variables.tf), по умолчанию `lz4`), шаблон подставляет её в `values_sentry.yaml.tpl`:

```bash
# попробовать zstd на стенде
TF_VAR_relay_kafka_compression=zstd terraform -chdir=terraform apply
```

Что известно про кодеки в этом стеке:

- Kafka 4.x поддерживает `gzip`, `snappy`, `lz4` и `zstd`; `zstd` появился в Kafka 2.1, ограничение — только клиенты;
- relay собирается с `rdkafka` и фичей `zstd`, консьюмеры (`arroyo` в ingest-consumer, `snuba`) работают через librdkafka — `zstd` понимают все участники пайплайна;
- топики Sentry создаются с `compression.type=producer`, поэтому брокер хранит батч как есть и не тратит CPU на перепаковку. Выигрыш кодека — это диск, сеть и трафик репликации (каждое событие пишется трижды при RF=3), а не CPU брокера.

По умолчанию оставлен `lz4`: это самый дешёвый по CPU кодек, а relay CPU (2 CPU на под) — расходуемый ресурс. **`lz4` — не доказанный оптимум, а дефолт по цене CPU.** `zstd` обычно плотнее сжимает JSON-события, но дороже по CPU при сжатии и распаковке; что выиграет на текущем профиле, зависит от того, куда упрётся стенд — в диски брокеров или в CPU relay. Актуального сравнения на текущем стенде нет: оно вынесено в [issue #66](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/66).

Методика A/B для issue #66:

1. Стенд должен быть чистым: бэклог в партициях от предыдущей нагрузки искажает размер логов. Один и тот же профиль нагрузки и один и тот же набор проектов в обоих прогонах.
2. Прогон с `lz4` (дефолт), с меткой в отчёте:

   ```bash
   ./scripts/test-nodestore-perf.sh --rps 900 --duration 420 --shards 12 \
     --dsns "$(paste -sd, perf-dsns.txt)" --skip-s3bench --no-bucket-stat \
     --note "compression=lz4" --yes
   ```

3. Между прогонами дождитесь нулевого лага (`ingest-consumer`, snuba): иначе размер партиций смешает остатки прошлого кодека с новым.
4. Переключите кодек и перезапустите relay — он читает `kafka_config` при старте:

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

   Плюс из `report.md`: фактический темп, ошибки/429, лаг до и после, рестарты контейнеров.

Что считать победой `zstd`: при том же фактическом темпе и нулевых ошибках партиции занимают заметно меньше байт, а троттлинг relay и лаг консьюмеров не выросли. Если relay начал троттлиться или лаг поехал — на этом профиле оптимален `lz4`, и это тоже результат.

## 8. Ограничения

Стенд проверяет отказ **одной зоны** в одном регионе. Этого достаточно, чтобы увидеть поведение кворумов, managed-БД и балансировщика, но недостаточно для выводов о Disaster Recovery.

| Что покрыто | Чем |
|---|---|
| Отказ зоны `ru-central1-a/d/f` | `scripts/test-zone-failure.sh` (`stop`, `drop`, `nlb-disable`) |
| Отказ пода, брокера, реплики ClickHouse | Chaos Mesh (`k8s/chaos/`) |
| Перегрузка ingest | `scripts/test-nodestore-perf.sh`; актуальные результаты — [issue #64](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/64) и [#66](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/66) |
| Переполнение дисков Kafka, OOM подов | Лимиты в манифестах и алерты vmalert |

Что **не** покрыто и требует отдельной работы:

- **Потеря региона — не тестируется.** Все данные Sentry — PostgreSQL, ClickHouse, S3 (`sentry-filestore-*`, `sentry-nodestore-*`) — в одном регионе `ru-central1`, копий у другого провайдера нет. Сценарий сознательно вне рамок стенда: чтобы его пережить, нужен второй регион — отдельный кластер, репликация PostgreSQL и Object Storage, DNS-переключение, то есть вторые затраты на все компоненты. RTO/RPO потери региона не измеряются и в планах не стоят.
- **Бэкапы вне провайдера — не тестируются.** Managed PostgreSQL и Valkey в трёх зонах — это отказоустойчивость, а не бэкап; штатные бэкапы Managed PostgreSQL остаются у провайдера. Выгрузка `pg_dump` на стороннюю площадку и проверка восстановления в чистую базу в рамки стенда не входят и не планируются: для этого нужны внешнее хранилище, учётные данные и расписание.
- **Terraform state.** Блока `backend` нет, состояние лежит файлом на машине оператора. При потере машины инфраструктуру не из чего восстанавливать.
- **Заморозка квот.** В день крупной аварии облако может не дать создать ВМ в живой зоне, даже если квота была.

**Запас ёмкости на случай потери зоны.** Квоты зон, профиль нод и размеры томов — в [`AGENTS.md`](AGENTS.md), раздел «Зоны доступности стенда». Вывод: при потере зоны A или D две оставшиеся зоны подхватывают нагрузку только частично — в F запаса нет (квота по ядрам целиком уходит на два узла), а в живой A/D остаётся половина квоты сверх текущих четырёх узлов. Полный переезд трёх зон в две текущие квоты не помещается; для этого нужен запас в F — квота должна быть выше 32 vCPU. Запросы на 36, 48 и 64 vCPU отклонены quota-manager 17.12.2026, повторный запрос на 64 vCPU — 31.12.2026, поэтому `max` в `k8s-node-group-f` остаётся 2.

![Запас vCPU по зонам при старте 4/4/2 узла](docs/assets/habr/zone-quota.svg)

*Рисунок 12. Текущее потребление и свободная квота vCPU по зонам: A и D оставляют по 32 vCPU, в F запаса нет.*

**Квота на managed-базы упирается раньше зональных.** На свежем облаке `terraform -chdir=terraform apply` доходит до создания Valkey и падает с `not enough quota`, оставляя половину стенда созданной. Перед развёртыванием проверьте квоты скриптом — он считает и managed-базы, и зональные лимиты — и, если их не хватает, поднимите квоту или уменьшите пресеты:

```bash
./scripts/check-quotas.sh
```

**Открытые замеры.** Актуальные результаты по ёмкости конвейера, latency S3 и objects/event появятся после выполнения [issue #64](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/64), сравнение `lz4` и `zstd` — после [issue #66](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/66), замер `nlb-disable` для зоны с репликой Traefik — после [issue #65](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/issues/65). До этого в статье нет числовых выводов по этим сценариям.
