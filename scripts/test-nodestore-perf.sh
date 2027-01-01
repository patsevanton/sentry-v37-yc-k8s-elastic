#!/usr/bin/env bash
# Нагрузочный тест nodestore: прямой S3 (PUT/GET) и события через Sentry.
#
# Что делает:
#   1. проверяет, что Sentry реально работает на S3-nodestore (configmap
#      sentry-sentry и env подов), что бакет и ключи доступны;
#   2. снимает Kafka lag группы `ingest-consumer`, поды и их рестарты;
#   3. запускает Job s3bench: PUT (и GET) объектов того же размера и с той же
#      раскладкой ключей, что у плагина sentry-nodestore-s3;
#   4. запускает Job'ы loadgen (один или несколько шардов): события и
#      транзакции через Sentry SDK с заданным RPS, считает принятые события,
#      latency и разницу числа объектов в бакете до/после;
#   5. сводит отчёты шардов в один loadgen.json;
#   6. пишет report.md и сырые логи в artifacts/nodestore-perf-<время>/.
#
# Тест не меняет конфигурацию Sentry. События идут в проект demo-python (или
# DSN из --dsn/--dsns) и остаются в бакете до истечения lifecycle.
#
# Важно про партиции: Sentry кладёт событие в партицию `events` по ключу
# проекта, поэтому один DSN — это одна партиция. Для профилей от сотен
# событий/с задавайте несколько проектов (`--projects 12`), иначе весь поток событий
# уходит в один брокер и замер показывает потолок одной партиции.
#
# Требования: kubectl с контекстом стенда, jq, curl, envsubst (пакет
# gettext-base). Образы Job'ов (python:3.12-slim) качаются из интернета,
# пакеты ставятся при старте.
#
# Использование:
#   ./scripts/test-nodestore-perf.sh --yes
#   ./scripts/test-nodestore-perf.sh --rps 50 --duration 600 --yes
#   ./scripts/test-nodestore-perf.sh --rps 300 --duration 900 --shards 4 \
#     --workers 8 --ramp 120 --transaction-ratio 0.1 \
#     --projects 12 --s3-objects 5000 --s3-concurrency 32 --yes
#   ./scripts/test-nodestore-perf.sh --skip-s3bench --no-bucket-stat --yes
#   ./scripts/test-nodestore-perf.sh --rps 900 --duration 420 --shards 12 \
#     --dsns "$(paste -sd, dsns.txt)" --note "compression=zstd" --yes
#
# Переменные:
#   SENTRY_NAMESPACE             — namespace Sentry (по умолчанию sentry)
#   SENTRY_DSN_PERF              — DSN для нагрузки (иначе Secret demo-python)
#   SENTRY_DSNS_PERF             — несколько DSN через запятую (перекрывает
#                                  SENTRY_DSN_PERF и --dsn)
#   S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY — ключи (иначе значение из Secret)
#   NODESTORE_PERF_ARTIFACTS_DIR — каталог отчётов (по умолчанию artifacts)
set -euo pipefail

cd "$(dirname "$0")/.."

NAMESPACE="${SENTRY_NAMESPACE:-sentry}"
RPS=20
DURATION=300
WARMUP=30
SETTLE=60
WORKERS=4
EVENT_BYTES=12000
SHARDS=1
RAMP=0
TRANSACTION_RATIO=0
S3_OBJECTS=1000
S3_CONCURRENCY=16
RUN_S3BENCH=true
STAT_BUCKET=true
ASSUME_YES=false
KEEP=false
DSN="${SENTRY_DSN_PERF:-}"
DSNS="${SENTRY_DSNS_PERF:-}"
PROJECTS=0
NOTE=""
ARTIFACTS_ROOT="${NODESTORE_PERF_ARTIFACTS_DIR:-artifacts}"

usage() {
  sed -n '2,40p' "$0" | sed -n 's/^# \{0,1\}//p'
}

log() {
  printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "не найдена утилита $1"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rps)
      RPS="${2:-}"
      shift 2
      ;;
    --duration)
      DURATION="${2:-}"
      shift 2
      ;;
    --warmup)
      WARMUP="${2:-}"
      shift 2
      ;;
    --settle)
      SETTLE="${2:-}"
      shift 2
      ;;
    --workers)
      WORKERS="${2:-}"
      shift 2
      ;;
    --event-bytes)
      EVENT_BYTES="${2:-}"
      shift 2
      ;;
    --shards)
      SHARDS="${2:-}"
      shift 2
      ;;
    --ramp)
      RAMP="${2:-}"
      shift 2
      ;;
    --transaction-ratio)
      TRANSACTION_RATIO="${2:-}"
      shift 2
      ;;
    --s3-objects)
      S3_OBJECTS="${2:-}"
      shift 2
      ;;
    --s3-concurrency)
      S3_CONCURRENCY="${2:-}"
      shift 2
      ;;
    --dsn)
      DSN="${2:-}"
      shift 2
      ;;
    --dsns)
      DSNS="${2:-}"
      shift 2
      ;;
    --projects)
      PROJECTS="${2:-}"
      shift 2
      ;;
    --note)
      NOTE="${2:-}"
      shift 2
      ;;
    --skip-s3bench)
      RUN_S3BENCH=false
      shift
      ;;
    --no-bucket-stat)
      STAT_BUCKET=false
      shift
      ;;
    --artifacts-dir)
      ARTIFACTS_ROOT="${2:-}"
      shift 2
      ;;
    --keep)
      KEEP=true
      shift
      ;;
    --yes)
      ASSUME_YES=true
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: неизвестный аргумент: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

need kubectl
need jq
need curl
need base64

[[ "$RPS" =~ ^[0-9]+$ ]] || die "--rps должен быть целым числом"
[[ "$DURATION" =~ ^[0-9]+$ ]] || die "--duration должен быть целым числом"
[[ "$WARMUP" =~ ^[0-9]+$ ]] || die "--warmup должен быть целым числом"
[[ "$SETTLE" =~ ^[0-9]+$ ]] || die "--settle должен быть целым числом"
if ! [[ "$SHARDS" =~ ^[0-9]+$ ]] || ((SHARDS < 1 || SHARDS > 32)); then
  die "--shards должен быть целым числом от 1 до 32"
fi
[[ "$RAMP" =~ ^[0-9]+$ ]] || die "--ramp должен быть целым числом секунд"
[[ "$TRANSACTION_RATIO" =~ ^(0(\.[0-9]+)?|1(\.0+)?)$ ]] ||
  die "--transaction-ratio должен быть числом от 0 до 1"

kubectl cluster-info >/dev/null 2>&1 ||
  die "kubectl не видит кластер (проверьте KUBECONFIG и доступность мастера)"
kubectl -n "$NAMESPACE" get deployment sentry-web >/dev/null 2>&1 ||
  die "в namespace $NAMESPACE нет deployment/sentry-web"

conf="$(kubectl -n "$NAMESPACE" get configmap sentry-sentry \
  -o jsonpath='{.data.sentry\.conf\.py}' 2>/dev/null || true)"
[[ -n "$conf" ]] || die "не найден configmap sentry-sentry в namespace $NAMESPACE"

if ! grep -q 'SENTRY_NODESTORE = "sentry_nodestore_s3' <<<"$conf"; then
  die "Sentry не на S3-nodestore: в sentry.conf.py нет SENTRY_NODESTORE = sentry_nodestore_s3.*.
Примените Terraform (nodestore-бакет и значения) и обновите Helm-релиз."
fi

bucket="$(sed -n 's/.*"bucket_name": "\([^"]*\)".*/\1/p' <<<"$conf" | head -1)"
[[ -n "$bucket" ]] || die "не удалось разобрать bucket_name из sentry.conf.py"

S3_ACCESS_KEY_ID="${S3_ACCESS_KEY_ID:-}"
S3_SECRET_ACCESS_KEY="${S3_SECRET_ACCESS_KEY:-}"
if [[ -z "$S3_ACCESS_KEY_ID" || -z "$S3_SECRET_ACCESS_KEY" ]]; then
  S3_ACCESS_KEY_ID="$(kubectl -n "$NAMESPACE" get secret sentry-sentry-env \
    -o jsonpath='{.data.NODESTORE_S3_ACCESS_KEY_ID}' 2>/dev/null | base64 -d || true)"
  S3_SECRET_ACCESS_KEY="$(kubectl -n "$NAMESPACE" get secret sentry-sentry-env \
    -o jsonpath='{.data.NODESTORE_S3_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d || true)"
fi
[[ -n "$S3_ACCESS_KEY_ID" && -n "$S3_SECRET_ACCESS_KEY" ]] ||
  die "нет ключей nodestore S3: задайте S3_ACCESS_KEY_ID/S3_SECRET_ACCESS_KEY
или проверьте Secret sentry-sentry-env (ключи рендерит чарт из values)."

# Несколько проектов: один DSN — одна партиция `events`, поэтому для
# серьёзных профилей нужен список DSN. `--projects N` создаёт perf-1..perf-N
# и берёт их DSN автоматически.
if [[ -z "$DSNS" && "$PROJECTS" -gt 0 ]]; then
  [[ "$PROJECTS" =~ ^[0-9]+$ && "$PROJECTS" -ge 1 ]] ||
    die "--projects должен быть целым числом >= 1"
  SENTRY_URL_IN="${SENTRY_URL:-$(terraform -chdir=terraform output -raw sentry_url 2>/dev/null || true)}"
  [[ -n "$SENTRY_URL_IN" ]] || die "--projects требует SENTRY_URL (или terraform -chdir=terraform output sentry_url)"
  # DSN берём прямо из stdout, без промежуточного файла: раньше он писался
  # в /tmp/opencode/perf-dsns.txt, а такого каталога на машине может не быть.
  DSNS="$(SENTRY_URL="${SENTRY_URL_IN%/}" \
    bash scripts/bootstrap-perf-projects.sh "$PROJECTS" | paste -sd,)" ||
    die "не удалось создать perf-проекты"
  [[ -n "$DSNS" ]] || die "bootstrap-perf-projects.sh не вернул DSN"
fi

if [[ -z "$DSNS" && -z "$DSN" ]]; then
  DSN="$(kubectl -n demo-python get secret sentry-dsn-python \
    -o jsonpath='{.data.dsn}' 2>/dev/null | base64 -d || true)"
fi
[[ -n "$DSNS" || -n "$DSN" ]] ||
  die "нет DSN: задайте --dsn/--dsns, --projects или разверните демо-клиенты (./scripts/deploy-demo.sh)"

if [[ "$ASSUME_YES" != true ]]; then
  echo "Будет создана нагрузка ${RPS} событий/с на ${DURATION} с (${SHARDS} шард(ов) по ${WORKERS} threads, ${EVENT_BYTES} байт на событие)."
  echo "Бакет: ${bucket}. События попадут в Sentry и останутся до lifecycle."
  read -r -p "Продолжить? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || exit 1
fi

TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="${ARTIFACTS_ROOT}/nodestore-perf-${TIMESTAMP}"
mkdir -p "${RUN_DIR}/raw"
log "отчёты: ${RUN_DIR}"

kubectl config view --minify >"${RUN_DIR}/raw/kube-context.txt" 2>&1 || true
{
  echo "namespace=${NAMESPACE}"
  echo "rps=${RPS}"
  echo "duration=${DURATION}"
  echo "warmup=${WARMUP}"
  echo "settle=${SETTLE}"
  echo "workers=${WORKERS}"
  if [[ -n "$DSNS" ]]; then
    echo "projects=$(tr ',' '\n' <<<"$DSNS" | grep -c . || true)"
  else
    echo "projects=1"
  fi
  echo "event_bytes=${EVENT_BYTES}"
  echo "shards=${SHARDS}"
  echo "ramp=${RAMP}"
  echo "transaction_ratio=${TRANSACTION_RATIO}"
  echo "bucket=${bucket}"
  echo "s3bench=${RUN_S3BENCH}"
  echo "stat_bucket=${STAT_BUCKET}"
} >"${RUN_DIR}/raw/params.txt"

lag() {
  # VMCluster: лаг читается из vmselect, а Prometheus API живёт под
  # префиксом /select/<tenant>/prometheus.
  local port=18428
  local api="http://127.0.0.1:${port}/select/0/prometheus/api/v1/query"
  kubectl -n vmks port-forward svc/vmselect-vmks-victoria-metrics-k8s-stack "${port}:8481" \
    >/dev/null 2>&1 &
  local pf_pid=$!
  local ready=false
  for _ in $(seq 1 20); do
    if curl -sfG "${api}" --data-urlencode 'query=1' >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 0.5
  done
  if [[ "$ready" != true ]]; then
    kill "$pf_pid" >/dev/null 2>&1 || true
    return 1
  fi
  curl -sfG "${api}" \
    --data-urlencode 'query=sum(kafka_consumergroup_lag{consumergroup="ingest-consumer",topic="ingest-events"})' |
    jq -r '.data.result[0].value[1] // empty'
  kill "$pf_pid" >/dev/null 2>&1 || true
}

wait_job() {
  local job="$1" timeout="$2"
  if ! kubectl -n "$NAMESPACE" wait --for=condition=complete --timeout="${timeout}s" "job/${job}"; then
    kubectl -n "$NAMESPACE" describe "job/${job}" >"${RUN_DIR}/raw/${job}-describe.txt" 2>&1 || true
    kubectl -n "$NAMESPACE" logs "job/${job}" --tail=300 >"${RUN_DIR}/raw/${job}-logs.txt" 2>&1 || true
    die "job ${job} не завершился; см. ${RUN_DIR}/raw/${job}-describe.txt"
  fi
}

report_json() {
  local file="$1"
  grep -o 'REPORT_JSON: .*' "$file" | tail -1 | sed 's/^REPORT_JSON: //'
}

# Рестарты контейнеров и поды вне Running: на высоком RPS важны не только
# 429 и лаг, но и незаметные OOMKilled/перезапуски консьюмеров, relay и snuba.
pod_restarts() {
  kubectl -n "$NAMESPACE" get pods -o json 2>/dev/null |
    jq -r '.items[] | .metadata.name as $p
        | .status.containerStatuses[]?
        | select((.restartCount // 0) > 0)
        | "\($p):\(.name)=\(.restartCount)"' 2>/dev/null || true
}

pods_not_running() {
  kubectl -n "$NAMESPACE" get pods -o json 2>/dev/null |
    jq -r '[.items[] | select(.status.phase != "Running" and .status.phase != "Succeeded")] | length' 2>/dev/null || echo 0
}

# Рестарты именно за прогон: restartCount в поде накопительный, и без вычитания
# в отчёт попадают перезапуски, случившиеся до теста (например, от прошлой
# аварии кластера). На вход — списки «pod:container=count» до и после.
restart_delta() {
  awk -F= '
    NR == FNR { before[$1] = $2; next }
    { if ($2 > before[$1]) printf "%s=%d\n", $1, $2 - before[$1] }
  ' <(printf '%s\n' "$1") <(printf '%s\n' "$2")
}

kubectl apply -f k8s/nodestore-perf/configmap.yaml >/dev/null

kubectl -n "$NAMESPACE" create secret generic nodestore-perf-env \
  --from-literal=SENTRY_DSN="$DSN" \
  --from-literal=SENTRY_DSNS="$DSNS" \
  --from-literal=S3_BUCKET="$bucket" \
  --from-literal=S3_ENDPOINT="https://storage.yandexcloud.net" \
  --from-literal=S3_REGION="ru-central1" \
  --from-literal=S3_PREFIX="nodestore/" \
  --from-literal=S3_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID" \
  --from-literal=S3_SECRET_ACCESS_KEY="$S3_SECRET_ACCESS_KEY" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "снимаю состояние до теста"
lag_before="$(lag || echo 'n/a')"
kubectl -n "$NAMESPACE" get pods -o wide >"${RUN_DIR}/raw/pods-before.txt"
echo "$lag_before" >"${RUN_DIR}/raw/kafka-lag-before.txt"
restarts_before="$(pod_restarts)"
echo "${restarts_before:-нет}" >"${RUN_DIR}/raw/pod-restarts-before.txt"

# Манифесты Job'ов рендерятся envsubst: в файлах стоят ${ИМЯ}, а здесь
# перечислены переменные, которые подставляются. Список нужен, чтобы
# envsubst не трогал ничего другого; переменная, забытая здесь, останется в
# манифесте как есть и всплывёт на kubectl apply.
s3bench_vars="\${JOB_NAME} \${ACTIVE_DEADLINE} \${MODE} \${OBJECTS} \${OBJECT_BYTES} \${CONCURRENCY}"
loadgen_vars="\${JOB_NAME} \${ACTIVE_DEADLINE} \${RPS} \${DURATION} \${WARMUP} \${SETTLE}"
loadgen_vars+=" \${WORKERS} \${EVENT_BYTES} \${SHARD_COUNT} \${SHARD_INDEX} \${RAMP}"
loadgen_vars+=" \${TRANSACTION_RATIO} \${STAT_BUCKET}"

s3_report=""
if [[ "$RUN_S3BENCH" == true ]]; then
  log "прямой замер S3: ${S3_OBJECTS} объектов по ${EVENT_BYTES} байт, concurrency ${S3_CONCURRENCY}"
  s3job="nodestore-perf-s3bench-${TIMESTAMP,,}"
  JOB_NAME="$s3job" ACTIVE_DEADLINE=1800 MODE=mixed \
    OBJECTS="$S3_OBJECTS" OBJECT_BYTES="$EVENT_BYTES" CONCURRENCY="$S3_CONCURRENCY" \
    envsubst "$s3bench_vars" <k8s/nodestore-perf/s3bench-job.yaml | kubectl apply -f - >/dev/null
  wait_job "$s3job" 1800
  kubectl -n "$NAMESPACE" logs "job/${s3job}" >"${RUN_DIR}/raw/s3bench.log" 2>&1 || true
  s3_report="$(report_json "${RUN_DIR}/raw/s3bench.log" || true)"
fi

log "нагрузка: ${RPS} событий/с, ${DURATION} с, прогрев ${WARMUP} с, ramp ${RAMP} с, ${SHARDS} шард(ов)"
load_jobs=()
active_deadline=$((WARMUP + RAMP + SETTLE + DURATION + 600))
for ((shard = 0; shard < SHARDS; shard++)); do
  job="nodestore-perf-loadgen-${TIMESTAMP,,}-s${shard}"
  shard_stat_bucket="$STAT_BUCKET"
  if [[ "$SHARDS" -gt 1 && "$shard" -ne 0 ]]; then
    shard_stat_bucket=false
  fi
  JOB_NAME="$job" ACTIVE_DEADLINE="$active_deadline" RPS="$RPS" \
    DURATION="$DURATION" WARMUP="$WARMUP" SETTLE="$SETTLE" WORKERS="$WORKERS" \
    EVENT_BYTES="$EVENT_BYTES" SHARD_COUNT="$SHARDS" SHARD_INDEX="$shard" \
    RAMP="$RAMP" TRANSACTION_RATIO="$TRANSACTION_RATIO" \
    STAT_BUCKET="$shard_stat_bucket" \
    envsubst "$loadgen_vars" <k8s/nodestore-perf/loadgen-job.yaml | kubectl apply -f - >/dev/null
  load_jobs+=("$job")
done

for job in "${load_jobs[@]}"; do
  wait_job "$job" "$((active_deadline + 120))"
  kubectl -n "$NAMESPACE" logs "job/${job}" >"${RUN_DIR}/raw/${job}.log" 2>&1 || true
  report="$(report_json "${RUN_DIR}/raw/${job}.log" || true)"
  [[ -n "$report" ]] || die "в логах ${job} нет REPORT_JSON; см. ${RUN_DIR}/raw/${job}.log"
  jq . <<<"$report" >"${RUN_DIR}/shard-${job##*-s}.json"
done

load_report="$(jq -s '{
  rps_target: (map(.rps_per_shard) | add),
  shards: length,
  shard_rps: .[0].rps_per_shard,
  duration_seconds: .[0].duration_seconds,
  warmup_seconds: .[0].warmup_seconds,
  ramp_seconds: .[0].ramp_seconds,
  settle_seconds: .[0].settle_seconds,
  workers_per_shard: .[0].workers,
  transaction_ratio: .[0].transaction_ratio,
  event_bytes: .[0].event_bytes,
  elapsed_seconds: (map(.elapsed_seconds) | max),
  submitted: (map(.submitted) | add),
  submitted_transactions: (map(.submitted_transactions) | add),
  rate_limited: (map(.rate_limited) | add),
  errors: (map(.errors) | add),
  actual_rps: ((map(.submitted) | add) / ((map(.elapsed_seconds) | max) | if . == 0 then 1 else . end)),
  capture_latency_ms: {
    p50: (map(.capture_latency_ms.p50) | max),
    p95: (map(.capture_latency_ms.p95) | max),
    p99: (map(.capture_latency_ms.p99) | max),
    p99_9: (map(.capture_latency_ms.p99_9) | max),
    max: (map(.capture_latency_ms.max) | max)
  },
  bucket_before: (map(select(.bucket_before.objects != null)) | .[0].bucket_before // null),
  bucket_after: (map(select(.bucket_after.objects != null)) | .[0].bucket_after // null),
  bucket_delta: (map(select(.bucket_delta != null)) | .[0].bucket_delta // null)
} | if .bucket_delta != null and .submitted > 0 then
      .objects_per_event = (.bucket_delta.objects / .submitted)
    else . end' "${RUN_DIR}"/shard-*.json)"
jq . <<<"$load_report" >"${RUN_DIR}/loadgen.json"

log "снимаю состояние после теста"
lag_after="$(lag || echo 'n/a')"
kubectl -n "$NAMESPACE" get pods -o wide >"${RUN_DIR}/raw/pods-after.txt"
echo "$lag_after" >"${RUN_DIR}/raw/kafka-lag-after.txt"
restarts_after="$(pod_restarts)"
echo "${restarts_after:-нет}" >"${RUN_DIR}/raw/pod-restarts-after.txt"
restarts_delta="$(restart_delta "$restarts_before" "$restarts_after")"
not_running_after="$(pods_not_running)"

if [[ -n "$s3_report" ]]; then
  jq . <<<"$s3_report" >"${RUN_DIR}/s3bench.json"
fi

accepted="$(jq -r '.submitted' <<<"$load_report")"
limited="$(jq -r '.rate_limited' <<<"$load_report")"
client_errors="$(jq -r '.errors' <<<"$load_report")"
actual_rps="$(jq -r '.actual_rps' <<<"$load_report")"
objects_per_event="$(jq -r '.objects_per_event // "n/a"' <<<"$load_report")"
delta_objects="$(jq -r '.bucket_delta.objects // "n/a"' <<<"$load_report")"
delta_bytes="$(jq -r '.bucket_delta.bytes // "n/a"' <<<"$load_report")"
expected=$((RPS * DURATION))

warnings=()
if [[ "$limited" -gt 0 ]]; then
  warnings+=("SDK получил rate limit: ${limited} событий отброшено. Для этого RPS результат невалиден.")
fi
if [[ "$client_errors" -gt 0 ]]; then
  warnings+=("Ошибок отправки: ${client_errors}.")
fi
if awk -v a="$actual_rps" -v t="$RPS" 'BEGIN { exit !(a < t * 0.9) }'; then
  warnings+=("Фактический темп ${actual_rps}/с ниже целевого ${RPS}/с — упирается генератор или транспорт.")
fi
if [[ "$lag_after" != "n/a" && "$lag_before" != "n/a" ]]; then
  if awk -v a="$lag_after" -v b="$lag_before" 'BEGIN { exit !(a - b > 5000) }'; then
    warnings+=("Лаг ingest-consumer вырос с ${lag_before} до ${lag_after}: консьюмер не успевает.")
  fi
fi
if [[ "$objects_per_event" != "n/a" ]] && awk -v v="$objects_per_event" 'BEGIN { exit !(v < 1 || v > 10) }'; then
  warnings+=("Объектов на событие ${objects_per_event} — вне ожидаемого диапазона 1–10; проверьте, что бакет не общий с другими тестами.")
fi

p99="$(jq -r '.capture_latency_ms.p99' <<<"$load_report")"
if awk -v v="$p99" 'BEGIN { exit !(v > 5000) }'; then
  warnings+=("p99 capture_event ${p99} мс — SDK больше 5 с ждёт ответа ingest; проверьте relay и Kafka.")
fi
if [[ -n "$restarts_delta" ]]; then
  warnings+=("Рестарты контейнеров за прогон: $(echo "$restarts_delta" | tr '\n' ' '). Смотрите ${RUN_DIR}/raw/pod-restarts-after.txt, OOMKilled и liveness.")
fi
if [[ "${not_running_after:-0}" -gt 0 ]]; then
  warnings+=("После теста ${not_running_after} под(ов) вне Running — конвейер не разгрёб хвост.")
fi

{
  echo "# Нагрузочный тест nodestore"
  echo
  echo "- Дата: $(date -u +'%Y-%m-%dT%H:%M:%SZ')"
  echo "- Namespace: \`${NAMESPACE}\`, бакет: \`${bucket}\`"
  echo "- Цель: ${RPS} событий/с, ${DURATION} с, прогрев ${WARMUP} с, ramp ${RAMP} с, ${EVENT_BYTES} байт/событие"
  echo "- Генераторы: ${SHARDS} шард(ов) по ${WORKERS} threads, транзакций в thread: ${TRANSACTION_RATIO}"
  if [[ -n "${NOTE}" ]]; then
    echo "- Заметка: ${NOTE}"
  fi
  echo
  echo "## События через Sentry"
  echo
  echo "| Показатель | Значение |"
  echo "|---|---|"
  echo "| Принято клиентом | ${accepted} из ${expected} |"
  echo "| Из них транзакций | $(jq -r '.submitted_transactions' <<<"$load_report") |"
  echo "| Фактический темп | ${actual_rps}/с |"
  echo "| Rate limited (429) | ${limited} |"
  echo "| Ошибки отправки | ${client_errors} |"
  echo "| Latency capture p50 / p99 / p99.9, мс | $(jq -r '.capture_latency_ms | "\(.p50) / \(.p99) / \(.p99_9)"' <<<"$load_report") |"
  echo "| Прирост объектов в бакете | ${delta_objects} |"
  echo "| Прирост байт в бакете | ${delta_bytes} |"
  echo "| Объектов на событие | ${objects_per_event} |"
  echo "| Kafka lag до / после | ${lag_before} / ${lag_after} |"
  echo "| Поды вне Running после теста | ${not_running_after} |"
  echo "| Контейнеры с рестартами за прогон | $(if [[ -n "$restarts_delta" ]]; then echo "${restarts_delta}" | wc -l; else echo 0; fi) |"
  echo "| Контейнеры с рестартами до прогона | $(if [[ -n "$restarts_before" ]]; then echo "${restarts_before}" | wc -l; else echo 0; fi) |"
  echo
  echo '```json'
  jq . <<<"$load_report"
  echo '```'
  if [[ -n "$s3_report" ]]; then
    echo
    echo "## Прямой замер Object Storage"
    echo
    echo '```json'
    jq . <<<"$s3_report"
    echo '```'
  fi
  echo
  echo "## Выводы"
  echo
  if [[ ${#warnings[@]} -eq 0 ]]; then
    echo "Предупреждений нет: события приняты, лаг не вырос, число объектов на событие в ожидаемом диапазоне."
  else
    for warning in "${warnings[@]}"; do
      echo "- ${warning}"
    done
  fi
  echo
  echo "Сырые логи: \`${RUN_DIR}/raw/\`."
} >"${RUN_DIR}/report.md"

log "готово: ${RUN_DIR}/report.md"
sed -n '1,40p' "${RUN_DIR}/report.md"

if [[ "$KEEP" != true ]]; then
  for load_job in "${load_jobs[@]}"; do
    kubectl -n "$NAMESPACE" delete job "$load_job" --ignore-not-found >/dev/null 2>&1 || true
  done
  if [[ -n "${s3job:-}" ]]; then
    kubectl -n "$NAMESPACE" delete job "$s3job" --ignore-not-found >/dev/null 2>&1 || true
  fi
fi
