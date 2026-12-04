# TODO

## Redis: вынести из кластера в Yandex Managed Valkey

**Статус:** Сделано. Redis больше не ставится сабчартом в namespace `sentry`:
`redis_enabled = false`, `external_redis_enabled = true` в `templatefile.tf`,
кластер описан в `redis-managed.tf` (Valkey 9.1, `hm3-c2-m8`, два хоста в A и
D, `allkeys-lru`, persistence off). Пароль чарт читает из Secret
`managed-redis-credentials`, ключ `redis-password`.

**Что осталось проверить на стенде:**

- `terraform apply` создаёт кластер, `kubectl apply -f k8s/managed-redis-credentials.yaml` — Secret; до `helm upgrade` Secret должен существовать;
- failover: отказ зоны с master переключает его на реплику, Sentry переподключается сам, FQDN master не меняется;
- повторный нагрузочный тест (`scripts/test-nodestore-perf.sh`): на Managed Valkey потолок должен сдвинуться с Redis к ingest-consumer и ClickHouse.

**История:** раньше рассматривались варианты «отключить replicas в сабчарте» и
«включить Sentinel» — оба больше не актуальны, Redis внешний.
