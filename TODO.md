# TODO

## Redis: вынести из кластера в Yandex Managed Valkey

**Статус:** Сделано. Redis больше не ставится сабчартом в namespace `sentry`:
`redis_enabled = false`, `external_redis_enabled = true` в `templatefile.tf`,
кластер описан в `redis-managed.tf` (Valkey 9.1, `hm3-c4-m16`, два хоста в A и
D, `allkeys-lru`, persistence off). Пароль чарт читает из Secret
`managed-redis-credentials`, ключ `redis-password`.

**Что осталось проверить на стенде:**

- failover: отказ зоны с master переключает его на реплику, Sentry
  переподключается сам, FQDN master не меняется;
- после отказа зоны сверить, что relay переживает потерю неотданного буфера
  (persistence off) и не теряет события сверх уже принятых в Kafka.

## ClickHouse

- [x] Включён встроенный Prometheus-endpoint ClickHouse (`settings` в `spec.configuration` в `k8s/clickhouse/clickhouse-installation.yaml`):
  ```yaml
  settings:
    prometheus/endpoint: /metrics
    prometheus/port: "9363"
    prometheus/metrics: "true"
    prometheus/events: "true"
    prometheus/asynchronous_metrics: "true"
    prometheus/status_info: "true"
  ```
  Отдельный Service `k8s/clickhouse-prometheus-service.yaml` публикует порт 9363: оператор Altinity не добавляет его в свои headless-сервисы, а `VMServiceScrape` ищет порт по имени.

- [x] Применён `VMServiceScrape` `k8s/vmscrape-clickhouse-server.yaml` (см. §6.3 README); метрики `ClickHouseMetrics_*`, `ClickHouseProfileEvents_*`, `ClickHouseAsyncMetrics_*` поступают в VictoriaMetrics со всех реплик.
  Осталось импортировать дашборд [ClickHouse_Queries_dashboard.json](https://github.com/Altinity/clickhouse-operator/blob/master/grafana-dashboard/ClickHouse_Queries_dashboard.json) в Grafana.

- БД `sentry` в ClickHouse создавать не нужно: `clickhouse.database` в `values_sentry.yaml.tpl` — `default`, snuba создаёт там свои таблицы сам. Если понадобится отдельная БД, её придётся создавать через `startup_scripts` (в Managed-подобной схеме оператора таблицы создаёт snuba, а не ClickHouse).

## Проверить в будущем

- проверить CACHES в sentry.conf.py. Подробнее в https://github.com/getsentry/sentry/blob/master/self-hosted/sentry.conf.py#L113 и в файле memcached-config-summary.md

## Идеи для снижения расходов и повышения производительности

- [ ] Autoscaling workload-ов: HPA/VPA, корректные requests/limits; для pod-ов с Kafka — KEDA (триггер по lag/глубине очереди и т.п.).
- [ ] Включить TTL/политику очистки старых событий, сэмплинг и фильтрацию шумных логов/трейсов.
- [ ] Тонко настроить Kafka/consumer group (batch size, parallelism), чтобы снизить lag и пиковые затраты.
- [ ] Пересмотреть размер и тип дисков (IOPS/throughput), чтобы не переплачивать за избыточные ресурсы.
- [ ] Вынести тяжёлые аналитические запросы в отдельный контур или отдельные реплики ClickHouse.
- [ ] Включить кэширование частых запросов (Redis/HTTP cache) и уменьшить нагрузку на БД.
- [ ] Настроить регулярные нагрузочные тесты и performance budget (SLO + алерты на деградацию).
- [ ] Подготовить нагрузочное тестирование из большого количества приложений (`app`), которые массово отправляют `exception` в Sentry, и зафиксировать метрики по ingest, lag и стабильности.
- [ ] Проверить корректность очистки/retention для ClickHouse, S3, Symbolicator и других мест, где накапливаются данные.
- [ ] Добавить failover/chaos-сценарии для ingest-контура (недоступность Kafka/ClickHouse/S3) и проверить, что система восстанавливается без потери данных сверх допустимого SLO.
