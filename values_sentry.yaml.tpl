user:
  create: true
  email: "${user_email}"
  password: "${sentry_admin_password}"

# Дефолт kubelet — 300 с: под на мёртвом узле всё это время считается живым,
# и трафик продолжает на него идти. Явные tolerationSeconds понижают порог
# для stateless-подов Sentry до 15 с. Чарт подставляет global.tolerations во
# все компоненты, у которых не заданы свои.
global:
  tolerations:
    - key: node.kubernetes.io/not-ready
      operator: Exists
      effect: NoExecute
      tolerationSeconds: 15
    - key: node.kubernetes.io/unreachable
      operator: Exists
      effect: NoExecute
      tolerationSeconds: 15

route:
  main:
    enabled: false

# Маршруты Sentry: ingest (/api/<project>/…, /api/store, /api/0/relays) уходит
# в relay, остальное — в web. Стандартный Ingress этого не выражает: Traefik
# трактует pathType ImplementationSpecific как PathPrefix, и регэкспы в пути
# становятся литералами. Поэтому используется IngressRoute — штатный для Traefik
# режим чарта, где правила заданы явными PathRegexp/PathPrefix с приоритетами.
ingress:
  enabled: false
  hostname: "${ingress_hostname}"

traefikIngressRoute:
  enabled: true
  hostname: "${ingress_hostname}"
  entryPoints:
    - web

system:
  url: "${system_url}"

config:
  sentryConfPy: |
    SENTRY_AIR_GAP = True

    # Плагин nodestore-s3 раскладывает объекты по префиксам id
    # (nodestore/<id[:2]>/<id[2:6]>/<id[6:]>). Чарт не умеет передавать эту
    # опцию через values, поэтому включаем её здесь. Без шардинга 100M+
    # объектов лежат в плоском пространстве имён: листинг бакета и консоль
    # становятся нерабочими, а поменять раскладку можно только перезаписью.
    if "SENTRY_NODESTORE_OPTIONS" in globals():
        SENTRY_NODESTORE_OPTIONS["object_sharding"] = True

externalClickhouse:
  host: "${external_clickhouse.host}"
  tcpPort: ${external_clickhouse.tcpPort}
  secure: ${external_clickhouse.secure}
  httpPort: ${external_clickhouse.httpPort}
  username: "${external_clickhouse.username}"
  password: "${external_clickhouse.password}"
  database: "${external_clickhouse.database}"
  singleNode: ${external_clickhouse.singleNode}
  clusterName: "${external_clickhouse.clusterName}"
  distributedClusterName: "${external_clickhouse.distributedClusterName}"

postgresql:
  enabled: ${postgresql_enabled}
  primary:
    extendedConfiguration: |
      max_connections = 150
    resources:
      requests:
        cpu: 250m
        memory: 512Mi
      limits:
        cpu: 1000m
        memory: 1Gi

%{ if external_postgresql_enabled ~}
externalPostgresql:
  host: "${external_postgresql.host}"
  port: ${external_postgresql.port}
  username: "${external_postgresql.username}"
  existingSecret: "managed-pg-credentials"
  existingSecretKeys:
    password: "password"
  database: "${external_postgresql.database}"
  sslmode: "${external_postgresql.sslmode}"
%{ endif ~}

cache:
  enabled: true

# Redis в кластере — только для отладки без managed-сервиса: основной путь —
# внешний Yandex Managed Valkey (redis-managed.tf), тогда redis_enabled = false.
redis:
  enabled: ${redis_enabled}
  # Redis — кэш project config, счётчики rate limit и буфер событий перед
  # Kafka. На нагрузочном тесте 300 событий/с набор перевалил за 2 ГБ, и под
  # уходил в OOMKilled; с noeviction буфер упирался в maxmemory и relay
  # переставал отдавать события в Kafka — конвейер вставал целиком.
  #
  # allkeys-lru: при переполнении вытесняются старые ключи, и приём
  # продолжается. Для кэша и буфера это приемлемо: принятые события уже
  # лежат в Kafka, при вытеснении теряется только то, что до неё не доехало.
  #
  # Персистентность выключена намеренно. AOF на каждом событии — это лишние
  # IOPS на SSD и fork при rewrite; после рестарта Redis теряется только
  # неотданный буфер, а не данные Sentry (они в PostgreSQL, ClickHouse и S3).
  commonConfiguration: |-
    appendonly no
    save ""
    maxmemory 8gb
    maxmemory-policy allkeys-lru
  master:
    resources:
      requests:
        cpu: 500m
        memory: 1Gi
      limits:
        cpu: 2
        memory: 10Gi
  replica:
    resources:
      requests:
        cpu: 500m
        memory: 1Gi
      limits:
        cpu: 2
        memory: 10Gi
%{ if external_redis_enabled ~}
externalRedis:
  host: "${external_redis.host}"
  port: ${external_redis.port}
  existingSecret: "managed-redis-credentials"
  existingSecretKey: "redis-password"
  ssl: ${external_redis.ssl}
%{ endif ~}
kafka:
  enabled: ${kafka_enabled}
  zookeeper:
    enabled: false
  kraft:
    enabled: true
  provisioning:
    enabled: true
    replicationFactor: 1

# Used when kafka.enabled = false (external Kafka).
externalKafka:
%{ if length(external_kafka.cluster) > 0 ~}
  cluster:
%{ for broker in external_kafka.cluster ~}
    - host: "${broker.host}"
      port: ${broker.port}
%{ endfor ~}
%{ endif ~}
  sasl:
    mechanism: "${external_kafka.sasl.mechanism}"
    existingSecret: "${kafka_credentials_secret_name}"
    existingSecretKeys:
      mechanism: "mechanism"
      username: "username"
      password: "password"
  security:
    protocol: "${external_kafka.security.protocol}"
  provisioning:
    enabled: ${external_kafka.provisioning.enabled}
    replicationFactor: ${external_kafka.provisioning.replicationFactor}
    numPartitions: ${external_kafka.provisioning.numPartitions}
%{ if length(external_kafka.provisioning.topicOverrides) > 0 ~}
    # Точечные переопределения: больше дефолта — топикам, которые упираются в
    # параллелизм консьюмеров, меньше — топикам с одним консьюмером
    # (см. templatefile.tf).
    topicOverrides:
%{ for topic, override in external_kafka.provisioning.topicOverrides ~}
      "${topic}":
        partitions: ${override.partitions}
%{ endfor ~}
%{ endif ~}
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi

relay:
  init:
    resources:
      requests:
        cpu: 50m
        memory: 128Mi
      limits:
        cpu: 200m
        memory: 256Mi
  # Продюсер relay → Kafka (`ingest-events`). Тело события — сжатый JSON на
  # ~12 КиБ, и без сжатия брокеры переваривают втрое больше байт, чем нужно.
  # Прогон 1200 событий/с показал `Timed out ProduceRequest in flight (after
  # 1000ms)` на брокерах: с lz4 в сеть и на диск уходит в 3–5 раз меньше.
  # Таймаут сообщения — 60 с, чтобы всплеск на брокере не превращался
  # в потерю события.
  processing:
    kafkaConfig:
      messageMaxBytes: 50000000
      messageTimeoutMs: 60000
      requestTimeoutMs: 30000
    # В чарте 37 это соседний ключ, а не поле внутри `kafkaConfig`:
    # шаблон relay дописывает список прямо в `kafka_config`.
    #
    # lz4 по умолчанию: самый дешёвый по CPU кодек, а на профиле 1200 CPU
    # relay был расходным ресурсом (2 CPU на под). zstd сжимает JSON-события
    # на 15–25 % плотнее и тоже поддержан: relay собирает rdkafka с фичей
    # `zstd`, консьюмеры (arroyo, snuba) — на librdkafka. Переключается
    # переменной relay_kafka_compression и проверяется замером: сравните
    # размер партиций и CPU relay/консьюмеров на одном и том же профиле.
    additionalKafkaConfig:
      - name: compression.type
        value: ${relay_kafka_compression}
  resources:
    requests:
      cpu: 300m
      memory: 512Mi
    limits:
      # Лимит 500m упирался уже на 160 событиях/с по 16 КиБ: relay разбирает
      # и сжимает тело запроса, и это чистый CPU. 2 CPU на под дают запас до
      # 800–1000 событий/с при 5–6 репликах.
      cpu: 2
      memory: 2Gi
  autoscaling:
    enabled: true
    minReplicas: 1
    # 12 реплик по 2 CPU закрывают профиль до ~1500 событий/с: relay
    # сжимает тело запроса и разбирает конверт, это чистый CPU.
    maxReplicas: 12
    targetCPUUtilizationPercentage: 70

vroom:
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 1Gi

uptimeChecker:
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 1Gi

metrics:
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 1Gi

pgbouncer:
  enabled: ${postgresql_enabled}
  replicas: 2
  poolSize: "40"
  maxClientConn: "8192"
  poolMode: "transaction"
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 1Gi

sentry:
  cleanup:
    # Cleanup за один прогон чистит PostgreSQL, файлы и nodestore. Дефолтных
    # 100 секунд не хватает, job убивается по DeadlineExceeded, и старые
    # node-ы не удаляются. days совпадает с lifecycle nodestore-бакета
    # (lifecycle на день длиннее, см. s3.tf).
    activeDeadlineSeconds: 7200
    concurrencyPolicy: Forbid
    days: ${sentry_cleanup_days}
    resources:
      requests:
        cpu: 200m
        memory: 512Mi
      limits:
        cpu: 1000m
        memory: 2Gi
  taskBroker:
    # Состояние брокера (SQLite) лежит на PVC. Класс задан явно: дефолтный
    # в YC — yc-network-hdd, и при исчерпании квоты на HDD в зоне поды
    # брокера висят в Pending с ProvisioningFailed. Остальные тома стенда
    # (ClickHouse, Keeper, Kafka, symbolicator, Grafana) тоже SSD.
    persistence:
      storageClass: yc-network-ssd
    # Диспетчер между топиком `taskworker-ingest` и пулом воркеров: один под
    # на SQLite (реплик не добавить, база — один писатель), плюс 64+64
    # соединения жёстко зашиты в taskbroker. На прогоне 800 событий/с пул из
    # четырёх воркеров разгребал ~85 событий/с, и замер не разделяет, кто был
    # потолком — воркеры или брокер. Лимит — 2 CPU: 500m на диспетчер,
    # который кормит десяток воркеров, — очевидный дисбаланс. Троттлинг виден
    # по `container_cpu_cfs_throttled_periods_total`.
    resources:
      requests:
        cpu: 200m
        memory: 256Mi
      limits:
        cpu: "2"
        memory: 2Gi
  web:
    resources:
      requests:
        cpu: 200m
        memory: 1536Mi
      limits:
        cpu: 1000m
        memory: 2Gi
    autoscaling:
      enabled: true
      minReplicas: 1
      maxReplicas: 3
      targetCPUUtilizationPercentage: 70
  taskWorker:
    livenessProbe:
      initialDelaySeconds: 30
    # Воркеры разделены по брокерам задач: default, ingest, long, products.
    # Конвейер событий разгребает только `ingest`, поэтому репликами именно
    # его управляет KEDA по лагу топика `taskworker-ingest`
    # (k8s/keda-taskworker.yaml): лаг показывает размер бэклога сразу, а CPU
    # пода — запаздывающий сигнал. Остальные три пула остаются на HPA чарта.
    # У `ingest` HPA выключен точечно: HPA и KEDA на одном Deployment
    # перетягивали бы `replicas` друг у друга.
    replicas: 2
    concurrency: 4
    autoscaling:
      enabled: true
      minReplicas: 1
      maxReplicas: 4
      targetCPUUtilizationPercentage: 60
    workers:
      - name: default
        brokerName: default
        brokerReplicas: 1
        concurrency: 4
        replicas: 2
      - name: ingest
        brokerName: ingest
        brokerReplicas: 1
        concurrency: 4
        replicas: 2
        autoscaling:
          enabled: false
      - name: long
        brokerName: long
        brokerReplicas: 1
        concurrency: 4
        replicas: 2
      - name: products
        brokerName: products
        brokerReplicas: 1
        concurrency: 4
        replicas: 2
    resources:
      requests:
        cpu: 500m
        memory: 1Gi
      limits:
        cpu: 3
        memory: 4Gi
  taskScheduler:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestConsumerAttachments:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestConsumerEvents:
    # --processes для arroyo-консьюмера: без него под обрабатывает ~20–28
    # событий/с на процесс. Замер на стенде: 2 процесса на под дают ~110
    # событий/с при трёх партициях и ~250–300 при шести. На профиле 1200 —
    # 48 партиций и 24 пода по 2 процесса, то есть до 48 процессов и
    # ~1000–1300 событий/с (см. templatefile.tf и k8s/keda-ingest-consumer-events.yaml).
    concurrency: 2
    resources:
      requests:
        # 24 пода × 300m = 7.2 CPU requests: столько нужно зарезервировать,
        # иначе скейлер не сможет их запланировать на занятых узлах.
        cpu: 300m
        memory: 1Gi
      limits:
        cpu: 2
        memory: 2Gi
  ingestConsumerTransactions:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestFeedback:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestMonitors:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestOccurrences:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  ingestProfiles:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  metricsConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  monitorsClockTasks:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  monitorsClockTick:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  postProcessForwardErrors:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  postProcessForwardIssuePlatform:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  postProcessForwardTransactions:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  processSpans:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerEvents:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerGenericMetrics:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerMetrics:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerResultsEapItems:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerTransactions:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  uptimeResults:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi

snuba:
  api:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  cleanup:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  consumer:
    # Реплики управляются KEDA по лагу группы snuba-consumers
    # (k8s/keda-snuba-consumers.yaml); здесь — стартовое значение.
    #
    # `processes` не задаём: в чарте 37 snuba.rustConsumer=true, а
    # `snuba rust-consumer` не поддерживает --processes (падает с
    # `Error: No such option: --processes`). Параллелизм задаётся числом
    # подов, а не процессов внутри пода.
    replicas: 2
    resources:
      requests:
        cpu: 400m
        memory: 1Gi
      limits:
        cpu: 2
        memory: 4Gi
  eapItemsConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  groupAttributesConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  issueOccurrenceConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  metricsConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  outcomesBillingConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  outcomesConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  profilingChunksConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  profilingFunctionsConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  profilingProfilesConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  replacer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  replaysConsumer:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerEapItems:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerEvents:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerMetrics:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  subscriptionConsumerTransactions:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
  transactionsConsumer:
    maxBatchSize: "3"
    # Как и consumer, скейлится KEDA по лагу группы transactions_group.
    # `processes` убран по той же причине: rust-consumer его не принимает.
    replicas: 2
    resources:
      requests:
        cpu: 400m
        memory: 1Gi
      limits:
        cpu: 2
        memory: 4Gi

hooks:
  activeDeadlineSeconds: ${sentry_hooks_active_deadline_seconds}

filestore:
  backend: s3
  s3:
    accessKey: "${filestore.s3.accessKey}"
    secretKey: "${filestore.s3.secretKey}"
    bucketName: "${filestore.s3.bucketName}"
    endpointUrl: "https://storage.yandexcloud.net"
    region_name: "ru-central1"
    signature_version: "s3v4"
    default_acl: "private"

# Nodestore — сырые события. Чарт 37 умеет ставить плагин
# getsentry/sentry-nodestore-s3 init-контейнером и рендерить
# SENTRY_NODESTORE/SENTRY_NODESTORE_OPTIONS из этого блока.
# Удаление по возрасту делает lifecycle-правило бакета (s3.tf), а не
# Sentry: cleanup() плагина — no-op без delete_through.
nodestore:
  backend: s3
  installViaInitContainer: true
  s3:
    accessKeyId: "${nodestore.s3.accessKeyId}"
    secretAccessKey: "${nodestore.s3.secretAccessKey}"
    bucketName: "${nodestore.s3.bucketName}"
    bucketPath: "nodestore"
    endpointUrl: "https://storage.yandexcloud.net"
    regionName: "ru-central1"
    compression: "True"
    # Yandex Object Storage не любит новые контрольные суммы botocore
    setAwsChecksumCalculationVar: true

symbolicator:
  enabled: true
  api:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        cpu: 500m
        memory: 1Gi
    securityContext:
      fsGroup: 65532
    usedeployment: false
    persistence:
      enabled: true
      # Ключ именно storageClassName (в taskbroker — storageClass): шаблон
      # symbolicator читает его из этого поля, без него PVC уходит на
      # дефолтный yc-network-hdd.
      storageClassName: yc-network-ssd
      size: "1Gi"
