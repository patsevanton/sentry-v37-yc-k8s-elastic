# Проверки манифестов без кластера

Манифесты `k8s/**` и `demo/**` применяются через `kubectl apply`, поэтому их
проверка не требует кластера и запускается до применения:

```bash
./scripts/validate-manifests.sh
```

Скрипт делает две вещи:

- `kubeconform -strict` со схемами Kubernetes 1.35 (версия стенда, см.
  `terraform/k8s.tf`) и CRD из [datreeio/CRDs-catalog](https://github.com/datreeio/CRDs-catalog):
  Strimzi `Kafka`/`KafkaNodePool`/`KafkaUser`, Altinity
  `ClickHouseInstallation`/`ClickHouseKeeperInstallation`, KEDA `ScaledObject`,
  VM-operator `VMServiceScrape`/`VMPodScrape`;
- `yamllint` по тем же файлам с правилами из
  [`.yamllint`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/.yamllint).

Ловится то, что иначе всплывёт на `kubectl apply` уже на стенде: опечатка в
`apiVersion`/`kind`, лишнее или неверно типизированное поле, битая табуляция,
дубли ключей. Гейт — код возврата скрипта: `kubeconform` вызывается с
`-strict` и `-summary`, при ненулевом статусе скрипт завершается ошибкой
(строку `Invalid:` он только печатает в выводе).

Ограничения, о которых надо знать:

- схемы Chaos Mesh в CRDs-catalog не публикуются, поэтому `Schedule`,
  `NetworkChaos` и `StressChaos` перечислены в `-skip` в скрипте (там же
  пропущен `CustomResourceDefinition`: его проверка не входит в задачу); новый
  вид Chaos Mesh надо добавить туда же, иначе проверка упадёт с `could not
  find schema`;
- перед проверкой скрипт рендерит через `envsubst` все файлы `k8s/` и
  `demo/`: в `k8s/nodestore-perf/loadgen-job.yaml`, `s3bench-job.yaml` и
  манифестах демо-клиентов стоят `${ИМЯ}` (образцовые значения заданы в
  `scripts/validate-manifests.sh`, например `DEMO_NAMESPACE_PYTHON` и
  `DEMO_NAMESPACE_NODE`), а `scripts/test-nodestore-perf.sh` и
  `scripts/deploy-demo.sh` подставляют те же переменные своими значениями;
- отсутствие `spec.containers` у `Pod` схема Kubernetes не считает ошибкой —
  kubeconform проверяет поля, но не обязательность таких блоков.

Ту же проверку запускает CI —
[`.github/workflows/checks.yml`](https://github.com/patsevanton/sentry-v37-yc-k8s-elastic/blob/main/.github/workflows/checks.yml)
на `pull_request` и `push`.

Утилиты локально:

```bash
sudo apt install gettext-base yamllint   # envsubst и линтер
# kubeconform — бинарник с https://github.com/yannh/kubeconform/releases
```
