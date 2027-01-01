#!/usr/bin/env bash
# Тест отказа зоны: выводит из строя одну зону и проверяет, что стенд Sentry
# переживает потерю. Сценарий разрушительный — только для стенда.
#
# Три способа отказа (`--method`):
#   stop (по умолчанию) — остановка ВМ узла (`yc compute instance stop`).
#     Гость гасится штатно, сокеты закрываются FIN/RST: проверяется «узел
#     пропал», managed node group пересоздаёт ВМ.
#   drop — iptables DROP на всех узлах зоны через DaemonSet
#     (k8s/chaos/zone-isolate-daemonset.yaml). Пакеты пропадают молча: клиент
#     висит до таймаута, kubelet теряет apiserver, узел уходит в NotReady.
#     Правила снимаются сами через `--drop-timeout`, поэтому восстановление
#     идёт по таймеру, а не по возврату ВМ.
#   nlb-disable — отключение зоны на Network Load Balancer Traefik
#     (`yc load-balancer nlb disable-zones`). Узлы и поды живы, гаснет только
#     доставка трафика на этом балансировщике: официальный способ учений
#     Yandex Cloud, без остановки ВМ и без firewall-мусора.
#
# Что делает:
#   1. снимает раскладку подов по зонам и состояние компонентов до отказа;
#   2. выводит зону из строя выбранным способом;
#   3. уводит мастер PostgreSQL и Valkey из отключаемой зоны (только stop:
#      iptables на узлах кластера хосты managed-БД не задевает);
#   4. ждёт `NotReady`, замеряет недоступность Sentry по HTTP, число живых
#      реплик ClickHouse, кворум Keeper и готовых брокеров Kafka;
#   5. ждёт восстановления (stop — узел возвращает managed node group;
#      drop — таймер снимает DROP, дальше узел возвращается сам), а затем —
#      стабилизации данных: ClickHouse 3/3, Kafka без under-replicated;
#   6. пишет report.md и report.json в artifacts/zone-failure-<время>/.
#
# Ни один режим не делает drain: поды не вытесняются, а теряют узел.
#
# Требования: kubectl с контекстом стенда, yc (только для stop), jq, curl,
# terraform (для URL Sentry). Стенд должен быть одноразовым.
#
# Использование:
#   ./scripts/test-zone-failure.sh --zone ru-central1-a
#   ./scripts/test-zone-failure.sh --zone ru-central1-f --yes
#   ./scripts/test-zone-failure.sh --zone ru-central1-d --no-restore --yes
#   ./scripts/test-zone-failure.sh --zone ru-central1-d --method drop --yes
#   ./scripts/test-zone-failure.sh --zone ru-central1-a --method nlb-disable --yes
#   ./scripts/test-zone-failure.sh --zone ru-central1-d --load-rps 5 --yes
#   ./scripts/test-zone-failure.sh --zone ru-central1-d --method drop \
#     --drop-timeout 600 --stabilize-timeout 600 --yes
#
# Переменные:
#   SENTRY_URL          — адрес Sentry (по умолчанию `terraform -chdir=terraform output -raw sentry_url`)
#   CH_CLUSTER          — имя кластера ClickHouse (по умолчанию sentry-cluster)
#   PG_CLUSTER          — имя кластера Managed PostgreSQL (по умолчанию sentry-pg-managed)
#   REDIS_CLUSTER       — имя кластера Managed Valkey (по умолчанию sentry-redis-managed)
#   ZONE_POLL_INTERVAL  — шаг опроса в секундах (по умолчанию 10)
#   ZONE_STABILIZE_TIMEOUT — сколько ждать стабилизации данных после возврата
#                          узла (по умолчанию 300)
#   ZONE_LOAD_RPS       — темп нагрузочной пробы, событий/с (по умолчанию 1;
#                          0 — выключить)
#   SENTRY_DSN_PERF     — DSN для пробы (иначе Secret demo-python/sentry-dsn-python)
set -euo pipefail

cd "$(dirname "$0")/.."

ZONE=""
NODE=""
METHOD="${ZONE_METHOD:-stop}"
DROP_TIMEOUT="${ZONE_DROP_TIMEOUT:-600}"
NLB=""
NLB_HOLD="${ZONE_NLB_HOLD:-180}"
WAIT_TIMEOUT="${ZONE_WAIT_TIMEOUT:-1800}"
POLL_INTERVAL="${ZONE_POLL_INTERVAL:-10}"
STABILIZE_TIMEOUT="${ZONE_STABILIZE_TIMEOUT:-300}"
ASSUME_YES=false
RESTORE=true
FORCE=false
ARTIFACTS_ROOT="${ZONE_FAILURE_ARTIFACTS_DIR:-artifacts}"
CH_CLUSTER="${CH_CLUSTER:-sentry-cluster}"
PG_CLUSTER="${PG_CLUSTER:-sentry-pg-managed}"
REDIS_CLUSTER="${REDIS_CLUSTER:-sentry-redis-managed}"
DB_FAILOVER_TIMEOUT="${DB_FAILOVER_TIMEOUT:-300}"
# Нагрузка «со стороны клиента»: события в Sentry с заданным темпом. Нужна,
# чтобы отчёт отвечал на вопрос «что увидел пользователь», а не только «что
# стало с подами»: без потока событий падение приёма не видно.
LOAD_RPS="${ZONE_LOAD_RPS:-1}"
LOAD_DSN="${SENTRY_DSN_PERF:-}"
LOAD_PID=""
LOAD_CSV=""

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --zone)
      ZONE="${2:-}"
      shift 2
      ;;
    --node)
      NODE="${2:-}"
      shift 2
      ;;
    --method)
      METHOD="${2:-}"
      shift 2
      ;;
    --drop-timeout)
      DROP_TIMEOUT="${2:-}"
      shift 2
      ;;
    --nlb)
      NLB="${2:-}"
      shift 2
      ;;
    --nlb-hold)
      NLB_HOLD="${2:-}"
      shift 2
      ;;
    --wait-timeout)
      WAIT_TIMEOUT="${2:-}"
      shift 2
      ;;
    --stabilize-timeout)
      STABILIZE_TIMEOUT="${2:-}"
      shift 2
      ;;
    --poll-interval)
      POLL_INTERVAL="${2:-}"
      shift 2
      ;;
    --artifacts-dir)
      ARTIFACTS_ROOT="${2:-}"
      shift 2
      ;;
    --load-rps)
      LOAD_RPS="${2:-}"
      shift 2
      ;;
    --load-dsn)
      LOAD_DSN="${2:-}"
      shift 2
      ;;
    --no-restore)
      RESTORE=false
      shift
      ;;
    --force)
      FORCE=true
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

need kubectl
need jq
need curl

if [[ "${METHOD}" != "stop" && "${METHOD}" != "drop" && "${METHOD}" != "nlb-disable" ]]; then
  die "неизвестный --method ${METHOD}: допустимы stop, drop и nlb-disable"
fi
if [[ "${METHOD}" == "drop" ]]; then
  need envsubst
  [[ "${DROP_TIMEOUT}" =~ ^[1-9][0-9]*$ ]] ||
    die "--drop-timeout должен быть целым числом больше 0, получено '${DROP_TIMEOUT}'"
fi
# yc нужен для stop (остановка ВМ) и nlb-disable (выключение зоны на NLB).
if [[ "${METHOD}" == "stop" || "${METHOD}" == "nlb-disable" ]]; then
  need yc
fi

kubectl cluster-info >/dev/null 2>&1 || die "kubectl не видит кластер (проверьте KUBECONFIG и доступность мастера)"

# --- выбор узла -------------------------------------------------------------

mapfile -t zones < <(
  kubectl get nodes -o json |
    jq -r '[.items[].metadata.labels["topology.kubernetes.io/zone"]] | unique | .[]'
)
if [[ ${#zones[@]} -eq 0 ]]; then
  die "у узлов нет метки topology.kubernetes.io/zone"
fi

if [[ -z "${ZONE}" ]]; then
  die "не задана зона. Доступны: ${zones[*]}; укажите --zone"
fi

found=false
for zone in "${zones[@]}"; do
  [[ "${zone}" == "${ZONE}" ]] && found=true
done
if [[ "${found}" != true ]]; then
  die "зоны ${ZONE} нет среди зон узлов: ${zones[*]}"
fi

mapfile -t zone_nodes < <(
  kubectl get nodes -l "topology.kubernetes.io/zone=${ZONE}" -o json |
    jq -r '.items[].metadata.name'
)
if [[ ${#zone_nodes[@]} -eq 0 ]]; then
  die "в зоне ${ZONE} нет узлов"
fi
if [[ -z "${NODE}" ]]; then
  if [[ "${METHOD}" == "stop" && ${#zone_nodes[@]} -gt 1 ]]; then
    die "в зоне ${ZONE} несколько узлов (${zone_nodes[*]}): укажите --node"
  fi
  NODE="${zone_nodes[0]}"
else
  matches=false
  for candidate in "${zone_nodes[@]}"; do
    [[ "${candidate}" == "${NODE}" ]] && matches=true
  done
  if [[ "${matches}" != true ]]; then
    die "узел ${NODE} не в зоне ${ZONE}"
  fi
fi

# instance_id нужен только для stop: в режиме drop ВМ не трогается, а
# изолируются все узлы зоны.
instance_id=""
if [[ "${METHOD}" == "stop" ]]; then
  provider_id="$(kubectl get node "${NODE}" -o jsonpath='{.spec.providerID}' || true)"
  instance_id="${provider_id#yandex://}"
  if [[ -z "${instance_id}" || "${instance_id}" == "${provider_id}" ]]; then
    die "не удалось получить id инстанса из providerID узла ${NODE}: '${provider_id}'"
  fi
fi

# --- сбор состояния ---------------------------------------------------------

sentry_url() {
  local url="${SENTRY_URL:-}" ip
  if [[ -z "${url}" ]]; then
    ip="$(terraform -chdir=terraform output -raw ingress_public_ip 2>/dev/null || true)"
    if [[ -z "${ip}" ]]; then
      ip="$(kubectl -n traefik get svc traefik \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    fi
    [[ -n "${ip}" ]] && url="http://sentry.${ip}.sslip.io"
  fi
  printf '%s' "${url}"
}

SENTRY_URL_RESOLVED="$(sentry_url)"
[[ -n "${SENTRY_URL_RESOLVED}" ]] || log "WARN: адрес Sentry не определён, HTTP-проверка будет пропущена"

# --- NLB -------------------------------------------------------------------

NLB_DISABLED=false
NLB_DISABLED_UNTIL=""

nlb_detect() {
  local host ip
  if [[ -n "${NLB}" ]]; then
    return 0
  fi
  [[ -n "${SENTRY_URL_RESOLVED}" ]] ||
    die "для --method nlb-disable нужен адрес Sentry (SENTRY_URL) или --nlb"
  host="${SENTRY_URL_RESOLVED#http://}"
  host="${host#https://}"
  host="${host%%/*}"
  ip="${host#*.}"
  ip="${ip%%.sslip.io*}"
  NLB="$(yc load-balancer nlb list --format json 2>/dev/null |
    jq -r --arg ip "${ip}" '
      .[] as $n
      | ($n.listeners // [])[]
      # В ответе API адрес лежит в listener.address; в некоторых версиях
      # yc — в listener.external_address_spec (объект или массив).
      | (if has("external_address_spec") then .external_address_spec else . end)
      | (if type == "array" then .[] else . end)
      | select((.address // "") == $ip)
      | $n.id' 2>/dev/null | head -1)"
  [[ -n "${NLB}" ]] || die "не нашёл NLB с внешним адресом ${ip}: укажите --nlb <id>"
  log "NLB для ${ip}: ${NLB}"
}

nlb_disabled_until() {
  yc load-balancer nlb get "${NLB}" --format json 2>/dev/null |
    jq -r --arg zone "${ZONE}" '
      [(.disable_zone_statuses // [])[]
       | select((.zone_id // .zoneId // .zone) == $zone)
       | (.disabled_until // .disabledUntil // empty)][0] // ""' 2>/dev/null || true
}

nlb_disable_zone() {
  local minutes
  minutes=$(((NLB_HOLD + 59) / 60))
  log "Отключаю зону ${ZONE} на NLB ${NLB} на ${minutes} мин"
  yc load-balancer nlb disable-zones "${NLB}" --zones="${ZONE}" \
    --duration="${minutes}m" >/dev/null 2>&1 ||
    die "yc load-balancer nlb disable-zones завершился ошибкой"
  NLB_DISABLED=true
  NLB_DISABLED_UNTIL="$(nlb_disabled_until)"
}

# Сколько зон с этим id сейчас в disable_zone_statuses: 0 — зона в балансировке.
nlb_zone_disabled() {
  yc load-balancer nlb get "${NLB}" --format json 2>/dev/null |
    jq -r --arg zone "${ZONE}" '
      [(.disable_zone_statuses // [])
       | .[]
       | select((.zone_id // .zoneId // .zone) == $zone)] | length' 2>/dev/null || echo "?"
}

nlb_enable_zone() {
  [[ "${NLB_DISABLED}" == true ]] || return 0
  log "Возвращаю зону ${ZONE} в балансировку NLB ${NLB}"
  local attempt disabled
  for attempt in 1 2 3; do
    if yc load-balancer nlb enable-zones "${NLB}" --zones="${ZONE}" >/dev/null 2>&1; then
      NLB_DISABLED=false
      restore_action="nlb_enabled"
      return 0
    fi
    # YC ограничивает изменение зон NLB одним вызовом в две минуты. Если
    # enable-zones не прошёл, но зона уже не в disable_zone_statuses, она
    # вернулась сама по --duration — это успех, а не ошибка восстановления.
    disabled="$(nlb_zone_disabled)"
    if [[ "${disabled}" == "0" ]]; then
      log "Зона уже в балансировке (истёк --duration или запрос применился)"
      NLB_DISABLED=false
      restore_action="nlb_enabled"
      return 0
    fi
    if [[ "${attempt}" -lt 3 ]]; then
      log "WARN: enable-zones не прошёл (зон в блокировке: ${disabled}), повтор через 130 с — лимит одно изменение зон в две минуты"
      sleep 130
    fi
  done
  log "WARN: не удалось вернуть зону ${ZONE} в балансировку — верните вручную: yc load-balancer nlb enable-zones ${NLB} --zones=${ZONE}"
  restore_action="nlb_enable_failed"
}

# trap: зона не должна остаться выключенной ни при ошибке, ни по Ctrl-C.
cleanup_on_exit() {
  command -v load_stop >/dev/null && load_stop
  nlb_enable_zone || true
}
trap cleanup_on_exit EXIT
# Без явного exit обработчик INT/TERM продолжал прогон: прерванный тест
# досчитывал отчёт и держал нагрузку. Сигнал должен завершать работу.
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "${METHOD}" == "nlb-disable" ]]; then
  nlb_detect
fi

# Раскладка подов: namespace, под, узел, зона, фаза.
pod_zone_table() {
  # JSON узлов передаётся файлом, а не аргументом: на восьми узлах он
  # больше 128 КиБ, и jq --argjson падает с "Argument list too long".
  local nodes_file
  nodes_file="$(mktemp)"
  kubectl get nodes -o json >"${nodes_file}"
  kubectl get pods -A -o json | jq -r --slurpfile nodes "${nodes_file}" '
    ($nodes[0].items | INDEX(.metadata.name)
     | map_values(.metadata.labels["topology.kubernetes.io/zone"])) as $zones
    | .items[]
    | select(.metadata.namespace != "kube-system")
    | select(.metadata.deletionTimestamp == null)
    | [.metadata.namespace, .metadata.name, (.spec.nodeName // "-"),
       ($zones[.spec.nodeName // ""] // "-"), .status.phase] | @tsv'
  rm -f "${nodes_file}"
}

zone_counts() {
  awk -F'\t' '{print $1 "\t" $4}' | sort | uniq -c |
    awk '{printf "%s/%s=%s ", $2, $3, $1} END {print ""}'
}

ch_pod() {
  kubectl -n clickhouse get pods -l clickhouse.altinity.com/chi=sentry-clickhouse -o json 2>/dev/null |
    jq -r --arg node "${NODE}" '
      .items[]
      | select(.status.phase == "Running")
      | select(.spec.nodeName != $node)
      | select(all(.status.containerStatuses[]?; .ready))
      | .metadata.name' 2>/dev/null | head -1
}

ch_query() {
  local pod
  pod="$(ch_pod)"
  [[ -n "${pod}" ]] || return 1
  kubectl -n clickhouse exec "${pod}" -c clickhouse -- \
    clickhouse-client --query "$1" 2>/dev/null
}

# Живые реплики шарда: сколько подов ClickHouse готово. Счётчик
# system.clusters.errors_count для этого не годится — он обновляется только
# после неудачных соединений, поэтому упавшую реплику показывает с задержкой.
ch_alive_replicas() {
  kubectl -n clickhouse get pods -l "clickhouse.altinity.com/cluster=${CH_CLUSTER}" -o json 2>/dev/null |
    jq '[.items[]
         | select(.status.phase == "Running")
         | select(all(.status.containerStatuses[]?; .ready))
         | select(.metadata.deletionTimestamp == null)] | length'
}

# Кворум Keeper: запрос к system.zookeeper проходит, только пока он есть.
keeper_ok() {
  local value
  value="$(ch_query "SELECT count() FROM system.zookeeper WHERE path = '/'")"
  [[ -n "${value}" ]]
}

# Поды остановленного узла вернулись: каждый либо снова Running, либо исчез
# (переехал под новым именем на другой узел или был удалён).
node_pods_recovered() {
  [[ ${#pods_before_node[@]} -eq 0 ]] && return 0
  local state name phase
  state="$(kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.phase}{"\n"}{end}')"
  for name in "${pods_before_node[@]}"; do
    phase="$(awk -v key="${name}" '$1 == key {print $2; exit}' <<<"${state}")"
    if [[ -n "${phase}" && "${phase}" != "Running" && "${phase}" != "Succeeded" ]]; then
      return 1
    fi
  done
  return 0
}

kafka_pool_ready() {
  local pool="$1"
  kubectl -n kafka get pods -l "strimzi.io/pool-name=${pool}" -o json 2>/dev/null |
    jq '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length'
}

# Pending-поды не различались по причине: «планировщик ищет место после
# отказа зоны» — норма, а «навсегда Pending из-за DoNotSchedule» — нет.
# Классифицируем по .status.conditions[type=PodScheduled].reason.
pending_reasons_json() {
  local keys_json
  keys_json="$(printf '%s\n' "${pods_before_node[@]}" 2>/dev/null | jq -R . | jq -s . 2>/dev/null || echo '[]')"
  kubectl get pods -A -o json 2>/dev/null | jq --argjson keys "${keys_json}" '
    [ .items[]
      | ("\(.metadata.namespace)/\(.metadata.name)") as $key
      | select($keys | index($key))
      | select(.status.phase == "Pending")
      | ([.status.conditions[]? | select(.type == "PodScheduled")][0] // {}) as $sched
      | {
          pod: $key,
          node: (.spec.nodeName // ""),
          reason: ($sched.reason // "Unknown"),
          message: ($sched.message // "")
        } ]' 2>/dev/null || echo '[]'
}

kafka_under_replicated() {
  local pod metrics
  pod="$(kubectl -n kafka get pods -l strimzi.io/pool-name=broker \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  [[ -n "${pod}" ]] || return 0
  metrics="$(kubectl get --raw \
    "/api/v1/namespaces/kafka/pods/${pod}:9404/proxy/metrics" 2>/dev/null || true)"
  [[ -n "${metrics}" ]] || return 0
  awk '/^kafka_server_replicamanager_underreplicatedpartitions/ {printf "%d", $2; exit}' <<<"${metrics}"
}

pg_hosts_json() {
  yc managed-postgresql hosts list --cluster-name "${PG_CLUSTER}" --format json 2>/dev/null || true
}

redis_hosts_json() {
  yc managed-redis hosts list --cluster-name "${REDIS_CLUSTER}" --format json 2>/dev/null || true
}

db_hosts_json() {
  case "$1" in
    pg) pg_hosts_json ;;
    redis) redis_hosts_json ;;
  esac
}

# "имя=зона/роль/состояние ..." — для snapshot и отчёта.
pg_hosts() {
  pg_hosts_json |
    jq -r '[.[] | "\(.name // .fqdn)=\(.zone_id // .zoneId // .zone // "?")/\(.role // "?")/\(.health // "?")"] | join(" ")' 2>/dev/null || true
}

redis_hosts() {
  redis_hosts_json |
    jq -r '[.[] | "\(.name // .fqdn)=\(.zone_id // .zoneId // .zone // "?")/\(.role // "?")/\(.health // "?")"] | join(" ")' 2>/dev/null || true
}

# Зона текущего мастера; пусто, если кластер не отвечает или роль не видна.
db_master_zone() {
  db_hosts_json "$1" |
    jq -r '[.[] | select(((.role // "") | ascii_upcase) == "MASTER") | (.zone_id // .zoneId // .zone // "")][0] // ""' 2>/dev/null || true
}

db_hosts_in_zone() {
  db_hosts_json "$1" |
    jq -r --arg zone "$2" '[.[] | select((.zone_id // .zoneId // .zone // "") == $zone) | (.name // .fqdn // empty)] | join(",")' 2>/dev/null || true
}

# Узел успевает уйти в NotReady и вернуться, пока скрипт ждёт failover
# managed-БД: основной цикл опроса стартует только после него. Наблюдения
# фиксируются здесь, иначе отчёт теряет и отказ, и возврат узла.
observe_node_transition() {
  local now state status
  now="$(elapsed)"
  state="$(node_ready_state)"
  if [[ -n "${state}" && "${state}" != "True" ]]; then
    t_notready="${t_notready:-${now}}"
  fi
  if [[ "${state}" == "True" && -n "${t_notready:-}" && -z "${t_node_ready:-}" ]]; then
    t_node_ready="${now}"
    if [[ -z "${restore_action:-}" ]]; then
      status="$(instance_status)"
      if [[ "${status}" == "RUNNING" ]]; then
        restore_action="started_by_node_group"
      elif [[ -z "${status}" ]]; then
        restore_action="recreated_by_node_group"
      fi
    fi
  fi
}

wait_master_out_of_zone() {
  local service="$1" label zone deadline
  case "${service}" in
    pg) label="PostgreSQL" ;;
    redis) label="Valkey" ;;
    *) label="${service}" ;;
  esac
  deadline=$(($(date +%s) + DB_FAILOVER_TIMEOUT))
  while [[ $(date +%s) -lt ${deadline} ]]; do
    zone="$(db_master_zone "${service}")"
    if [[ -n "${zone}" && "${zone}" != "${ZONE}" ]]; then
      log "${label}: мастер теперь в ${zone}"
      return 0
    fi
    observe_node_transition
    sleep 5
  done
  log "WARN: ${label}: мастер не вышел из ${ZONE} за ${DB_FAILOVER_TIMEOUT} с"
  return 1
}

# Мастер managed-БД живёт на отдельной ВМ и вместе с узлом зоны не падает.
# Похостовой остановки в API нет, поэтому мастер принудительно уводится в
# живую зону: PostgreSQL — start-failover с явной репликой, Valkey —
# switch-from-hostnames.
failover_db_masters() {
  local master_zone replica hosts

  master_zone="$(db_master_zone pg)"
  if [[ "${master_zone}" != "${ZONE}" ]]; then
    log "PostgreSQL: мастер в ${master_zone:-неизвестной зоне}, уводить не нужно"
  else
    replica="$(pg_hosts_json | jq -r --arg zone "${ZONE}" '
      [.[] | select(((.role // "") | ascii_upcase) == "REPLICA")
       | select((.zone_id // .zoneId // .zone // "") != $zone)
       | select(((.health // "ALIVE") | ascii_upcase) == "ALIVE")
       | (.name // .fqdn // empty)][0] // empty' 2>/dev/null || true)"
    if [[ -z "${replica}" ]]; then
      log "WARN: PostgreSQL: мастер в ${ZONE}, но живой реплики вне зоны нет"
    else
      log "PostgreSQL: мастер в ${ZONE}, перевожу на ${replica}"
      if yc managed-postgresql cluster start-failover \
        --name "${PG_CLUSTER}" --host "${replica}" >/dev/null 2>&1; then
        wait_master_out_of_zone pg || true
      else
        log "WARN: PostgreSQL: start-failover завершился ошибкой"
      fi
    fi
  fi

  master_zone="$(db_master_zone redis)"
  if [[ "${master_zone}" != "${ZONE}" ]]; then
    log "Valkey: мастер в ${master_zone:-неизвестной зоне}, уводить не нужно"
  else
    hosts="$(db_hosts_in_zone redis "${ZONE}")"
    if [[ -z "${hosts}" ]]; then
      log "WARN: Valkey: мастер в ${ZONE}, но имя хоста не найдено"
    else
      log "Valkey: мастер в ${ZONE}, перевожу с хоста ${hosts}"
      if yc managed-redis cluster start-failover --name "${REDIS_CLUSTER}" \
        --failover-type switch-from-hostnames --hostnames "${hosts}" >/dev/null 2>&1; then
        wait_master_out_of_zone redis || true
      else
        log "WARN: Valkey: start-failover завершился ошибкой"
      fi
    fi
  fi
}

instance_status() {
  yc compute instance get --id "${instance_id}" --format json 2>/dev/null |
    jq -r '.status // empty' 2>/dev/null || true
}

# Узел мог быть пересоздан группой узлов под другим именем, поэтому ждём
# Ready-узел в зоне, а не конкретный node.
zone_ready_nodes() {
  kubectl get nodes -l "topology.kubernetes.io/zone=${ZONE}" -o json 2>/dev/null |
    jq '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' 2>/dev/null ||
    echo 0
}

# Состояние именно остановленного узла: True/False, пусто — узел исчез.
# Отказ зоны по «в зоне не осталось Ready-узлов» не годится: в зоне может
# быть несколько узлов, и остановка одного её не обнуляет.
node_ready_state() {
  kubectl get node "${NODE}" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | select(.type == "Ready") | .status' 2>/dev/null ||
    true
}

zone_node_names() {
  kubectl get nodes -l "topology.kubernetes.io/zone=${ZONE}" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true
}

sentry_code() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${SENTRY_URL_RESOLVED}/" 2>/dev/null)" || true
  printf '%s' "${code:-000}"
}

sentry_status() {
  [[ -n "${SENTRY_URL_RESOLVED}" ]] || {
    printf 'skip'
    return 0
  }
  [[ "${SENTRY_BASELINE_OK}" == true ]] || {
    printf 'skip'
    return 0
  }
  sentry_code
}

sentry_ok() {
  local code
  code="$(sentry_status)"
  [[ "${code}" == "200" || "${code}" == "301" || "${code}" == "302" ]]
}

# Если Sentry не отвечает ещё до опыта, ждать его восстановления бессмысленно:
# проверка помечается skip, чтобы прогон не висел до таймаута.
SENTRY_BASELINE_OK=false
if [[ -n "${SENTRY_URL_RESOLVED}" ]]; then
  if [[ "$(sentry_code)" == "200" || "$(sentry_code)" == "301" || "$(sentry_code)" == "302" ]]; then
    SENTRY_BASELINE_OK=true
  else
    log "WARN: Sentry ${SENTRY_URL_RESOLVED} не отвечает до теста — HTTP-проверка пропускается"
  fi
fi

# --- нагрузочная проба ------------------------------------------------------

# DSN берём из Secret демо-клиента; переменная SENTRY_DSN_PERF важнее, чтобы
# можно было стрелять в отдельный проект, не трогая демо.
load_dsn_resolve() {
  if [[ -n "${LOAD_DSN}" ]]; then
    printf '%s' "${LOAD_DSN}"
    return 0
  fi
  kubectl -n demo-python get secret sentry-dsn-python \
    -o jsonpath='{.data.dsn}' 2>/dev/null | base64 -d 2>/dev/null || true
}

load_start() {
  local dsn
  if [[ "${LOAD_RPS}" == "0" ]]; then
    log "Нагрузка отключена (--load-rps 0), в отчёте будет load.enabled=false"
    return 0
  fi
  command -v python3 >/dev/null 2>&1 ||
    {
      log "WARN: нет python3 — нагрузочная проба пропущена"
      return 0
    }
  dsn="$(load_dsn_resolve)"
  if [[ -z "${dsn}" ]]; then
    log "WARN: нет DSN (Secret demo-python/sentry-dsn-python или SENTRY_DSN_PERF) — нагрузочная проба пропущена"
    return 0
  fi
  LOAD_CSV="${REPORT_DIR}/load.csv"
  python3 scripts/sentry-load-probe.py --dsn "${dsn}" --rate "${LOAD_RPS}" \
    --out "${LOAD_CSV}" >"${REPORT_DIR}/load-probe.log" 2>&1 &
  LOAD_PID=$!
  sleep 2
  if ! kill -0 "${LOAD_PID}" 2>/dev/null; then
    log "WARN: нагрузочная проба не запустилась — см. load-probe.log"
    LOAD_PID=""
    return 0
  fi
  # Проба на неверный DSN или на чужой порт получает 403/404 и пишет их как
  # обычные ответы: в сводке это «0 принято и 0 ошибок», то есть тихий ноль.
  # Поэтому первый ответ проверяем сразу и говорим, что видим.
  sleep 3
  local first_status
  first_status="$(sed -n '2p' "${LOAD_CSV}" 2>/dev/null | cut -d, -f2)"
  if [[ -n "${first_status}" && "${first_status}" != 2* ]]; then
    log "WARN: проба получает HTTP ${first_status} вместо 2xx — проверьте DSN и порт (write в load.csv)"
  fi
  log "Нагрузка: ${LOAD_RPS} событий/с, лог в ${LOAD_CSV}"
}

load_stop() {
  [[ -n "${LOAD_PID}" ]] || return 0
  kill -TERM "${LOAD_PID}" 2>/dev/null || true
  # Ждём не больше 15 с: проба спит шагами по 0.2 с и завершается сразу.
  for _ in $(seq 1 75); do
    kill -0 "${LOAD_PID}" 2>/dev/null || break
    sleep 0.2
  done
  wait "${LOAD_PID}" 2>/dev/null || true
  LOAD_PID=""
}

# Сводка по фазам «до / во время / после». Границы — абсолютные epoch-секунды.
load_summary_json() {
  local before_end during_end after_end
  [[ -n "${LOAD_CSV}" && -s "${LOAD_CSV}" ]] || {
    echo '{"enabled": false}'
    return 0
  }
  before_end=$((START_EPOCH + ${t_isolated:-0}))
  during_end=$((START_EPOCH + ${t_data_stabilized:-${t_node_ready:-${t_sentry_ok:-$(elapsed)}}}))
  after_end="$(tail -1 "${LOAD_CSV}" | cut -d, -f1)"
  python3 scripts/load-summary.py "${LOAD_CSV}" \
    --before-end "${before_end}" \
    --during-start "${before_end}" \
    --during-end "${during_end}" \
    --after-end "${after_end}" 2>/dev/null |
    jq --argjson target "${LOAD_RPS}" '. + {enabled: true, target_rps: $target}' 2>/dev/null ||
    echo '{"enabled": false}'
}

# --- алерты vmalert ---------------------------------------------------------

# Что видит дежурный: какие алерты открылись и закрылись за время теста.
# Алeрты читаются с vmalert через API сервиса; если vmalert недоступен, шаг
# пропускается — отчёт не должен падать из-за мониторинга.
ALERTS_LOG=""
alerts_poll() {
  [[ -n "${ALERTS_LOG}" ]] || return 0
  local svc port payload names
  svc="$(kubectl -n vmks get svc -o json 2>/dev/null |
    jq -r '[.items[].metadata.name | select(test("vmalert"))][0] // empty')"
  [[ -n "${svc}" ]] || return 0
  port="$(kubectl -n vmks get svc "${svc}" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)"
  [[ -n "${port}" ]] || return 0
  payload="$(kubectl get --raw \
    "/api/v1/namespaces/vmks/services/${svc}:${port}/proxy/api/v1/alerts" 2>/dev/null || true)"
  [[ -n "${payload}" ]] || return 0
  names="$(jq -r '[.data.alerts[]? | select(.state == "firing") | .labels.alertname]
                  | unique | join(",")' <<<"${payload}" 2>/dev/null || true)"
  printf '%s\t%s\n' "$(date +%s)" "${names}" >>"${ALERTS_LOG}" 2>/dev/null || true
}

# Сводка: имя алерта, когда впервые и последний раз видели firing, открылся ли
# он до изоляции зоны (то есть был шумом стенда, а не следствием отказа) и
# закрылся ли за прогон. Алерт, который был firing на последнем опросе,
# закрытия не дождался — окно теста кончилось раньше.
alerts_json() {
  [[ -n "${ALERTS_LOG}" && -s "${ALERTS_LOG}" ]] || {
    echo '[]'
    return 0
  }
  awk -F'\t' -v start="${START_EPOCH}" -v isolated="${t_isolated:-0}" '
    { last_poll = $1
      for (i = 1; i <= split($2, a, ","); i++) {
        if (a[i] == "") continue
        if (!(a[i] in first)) first[a[i]] = $1
        last[a[i]] = $1
      } }
    END {
      printf "["
      sep = ""
      for (name in first) {
        pre = (first[name] - start < isolated) ? "true" : "false"
        active = (last[name] >= last_poll) ? "true" : "false"
        printf "%s{\"name\":\"%s\",\"first_s\":%d,\"last_s\":%d,\"pre_existing\":%s,\"active_at_end\":%s}", sep, name, first[name] - start, last[name] - start, pre, active
        sep = ","
      }
      printf "]"
    }' "${ALERTS_LOG}"
}

snapshot() {
  local file="$1"
  {
    echo "### $(date -u +%FT%TZ)"
    echo
    echo "Sentry: ${SENTRY_URL_RESOLVED:-n/a} -> HTTP $(sentry_status)"
    echo
    echo "Реплики ClickHouse (живых из 3): $(ch_alive_replicas || echo n/a)"
    echo "Кворум Keeper: $(keeper_ok && echo ok || echo fail)"
    echo "Брокеры Kafka (Ready из 3): $(kafka_pool_ready broker || echo n/a)"
    echo "Контроллеры Kafka (Ready из 3): $(kafka_pool_ready controller || echo n/a)"
    echo "Kafka under-replicated partitions: $(kafka_under_replicated || echo n/a)"
    echo "PostgreSQL: $(pg_hosts || echo n/a)"
    echo "Valkey: $(redis_hosts || echo n/a)"
    echo
    echo "Поды по зонам (namespace/зона=количество):"
    pod_zone_table | zone_counts
    echo
    echo "Поды зоны ${ZONE}:"
    pod_zone_table | awk -F'\t' -v zone="${ZONE}" '$4 == zone {printf "- %s/%s %s\n", $1, $2, $5}'
    echo
  } >>"${file}"
}

# Раскладка одного набора подов по зонам: "ru-central1-a=1 ru-central1-d=1 ..."
spread_counts() {
  local namespace="$1" selector="$2" nodes_file
  nodes_file="$(mktemp)"
  kubectl get nodes -o json >"${nodes_file}" 2>/dev/null
  kubectl -n "${namespace}" get pods -l "${selector}" -o json 2>/dev/null |
    jq -r --slurpfile nodes "${nodes_file}" '
      ($nodes[0].items | INDEX(.metadata.name)
       | map_values(.metadata.labels["topology.kubernetes.io/zone"])) as $zones
      | [.items[] | ($zones[.spec.nodeName // ""] // "?")]
      | group_by(.) | map("\(.[0])=\(length)") | join(" ")' 2>/dev/null || true
  rm -f "${nodes_file}"
}

warn_spread() {
  local namespace="$1" selector="$2" name="$3" counts zones
  counts="$(spread_counts "${namespace}" "${selector}")"
  if [[ -z "${counts}" ]]; then
    log "WARN: не удалось определить раскладку ${name}"
    return 0
  fi
  if grep -Eq '=[2-9]|=[1-9][0-9]' <<<"${counts}"; then
    log "WARN: ${name} разложен не 1/1/1 (${counts}): отказ зоны с двумя подами может уронить кворум"
  else
    log "${name} по зонам: ${counts}"
  fi
}

# Preflight-гейт: на топологии не 1/1/1 тест бессмысленен. Отказ зоны с
# двумя подами ClickHouse/Keeper/Kafka роняет кворум, и отчёт покажет «стенд
# не пережил», хотя проверялась не та раскладка. Поэтому по умолчанию
# прогон останавливается до каких-либо действий, а --force оставляет только
# WARN для осознанных экспериментов.
SPREAD_FAILURES=()
check_spread() {
  local namespace="$1" selector="$2" name="$3" counts zones total
  counts="$(spread_counts "${namespace}" "${selector}")"
  if [[ -z "${counts}" ]]; then
    SPREAD_FAILURES+=("${name}: не удалось определить раскладку")
    return 0
  fi
  if grep -Eq '=[2-9]|=[1-9][0-9]' <<<"${counts}"; then
    SPREAD_FAILURES+=("${name}: не 1/1/1 (${counts})")
    return 0
  fi
  if grep -Eq '(^| )\?=' <<<"${counts}"; then
    SPREAD_FAILURES+=("${name}: есть под без зоны (${counts})")
    return 0
  fi
  zones="$(tr ' ' '\n' <<<"${counts}" | sed -n 's/^\([^=]*\)=1$/\1/p' | sort -u)"
  total="$(grep -c . <<<"${zones}")"
  if [[ "${total}" -ne 3 ]]; then
    SPREAD_FAILURES+=("${name}: поды в ${total} зонах, а не в трёх (${counts})")
    return 0
  fi
  log "${name} по зонам: ${counts}"
}

check_spread clickhouse clickhouse.altinity.com/chi=sentry-clickhouse ClickHouse
check_spread clickhouse clickhouse-keeper.altinity.com/chk=clickhouse-keeper Keeper
check_spread kafka strimzi.io/pool-name=broker "Kafka broker"
check_spread kafka strimzi.io/pool-name=controller "Kafka controller"
check_spread vmks app.kubernetes.io/name=vmstorage "VMCluster vmstorage"

if [[ ${#SPREAD_FAILURES[@]} -gt 0 ]]; then
  printf 'Preflight: раскладка не 1/1/1:\n' >&2
  printf '  - %s\n' "${SPREAD_FAILURES[@]}" >&2
  if [[ "${FORCE}" != true ]]; then
    die "отказ зоны на такой топологии проверяет не то. Исправьте раскладку или запустите с --force"
  fi
  log "WARN: --force: продолжаю на топологии не 1/1/1"
fi

if [[ "${ASSUME_YES}" != true ]]; then
  if [[ "${METHOD}" == "stop" ]]; then
    cat >&2 <<EOF
Будет остановлен узел зоны ${ZONE}:
  node:  ${NODE}
  ВМ:    ${instance_id}

Поды этой зоны потеряют узел. Возврат узла делает managed node group.
EOF
  elif [[ "${METHOD}" == "nlb-disable" ]]; then
    cat >&2 <<EOF
Зона ${ZONE} будет выключена на NLB ${NLB} на ${NLB_HOLD} с:
  yc load-balancer nlb disable-zones ${NLB} --zones=${ZONE}

Узлы и поды остаются живы — гаснет только доставка внешнего трафика на этом
балансировщике. Зона вернётся в балансировку по trap и в конце прогона.
EOF
  else
    cat >&2 <<EOF
Будет изолирована зона ${ZONE} через iptables DROP на ${DROP_TIMEOUT} с:
  узлы: ${zone_nodes[*]}

Пакеты пропадут молча: kubelet потеряет apiserver, узел уйдёт в NotReady.
Снять изоляцию досрочно нельзя — правила снимет таймер.
EOF
  fi
  if [[ -t 0 ]]; then
    read -r -p "Продолжить? [y/N] " answer
    [[ "${answer}" == "y" || "${answer}" == "Y" ]] || die "отменено"
  else
    die "нужен флаг --yes (нет TTY для подтверждения)"
  fi
fi

# --- отчёт ------------------------------------------------------------------

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
REPORT_DIR="${ARTIFACTS_ROOT}/zone-failure-${RUN_ID}"
mkdir -p "${REPORT_DIR}"
REPORT_MD="${REPORT_DIR}/report.md"
REPORT_JSON="${REPORT_DIR}/report.json"
LOG="${REPORT_DIR}/snapshot.log"
ALERTS_LOG="${REPORT_DIR}/alerts.tsv"

: >"${LOG}"
STARTED_AT="$(date -u +%FT%TZ)"
START_EPOCH="$(date +%s)"
elapsed() {
  echo "$(($(date +%s) - START_EPOCH))"
}

log "Отчёт: ${REPORT_DIR}"
log "Снимаю состояние до отказа"
snapshot "${LOG}"
alerts_poll

ch_before="$(ch_alive_replicas || true)"
pg_before="$(pg_hosts || true)"
redis_before="$(redis_hosts || true)"
brokers_before="$(kafka_pool_ready broker || true)"
pods_in_zone_before="$(pod_zone_table | awk -F'\t' -v zone="${ZONE}" '$4 == zone && $5 == "Running"' | wc -l)"

nodes_in_zone_before="$(zone_ready_nodes)"

# Поды, которые стоят именно на отключаемых узлах: по ним проверяем
# восстановление. Считать поды всей зоны нельзя — часть из них после отказа
# переезжает в другую зону, и порог «как было» в зоне уже не достигается.
# В режиме stop это один узел, в режиме drop — все узлы зоны.
if [[ "${METHOD}" == "stop" ]]; then
  pods_source_nodes=("${NODE}")
elif [[ "${METHOD}" == "drop" ]]; then
  pods_source_nodes=("${zone_nodes[@]}")
else
  # nlb-disable не трогает узлы: поды зоны остаются Running, проверять
  # «вернулись ли они» нечего.
  pods_source_nodes=()
fi
mapfile -t pods_before_node < <(
  for source_node in "${pods_source_nodes[@]}"; do
    kubectl get pods -A --field-selector "spec.nodeName=${source_node}" -o json |
      jq -r '.items[]
             | select(.metadata.namespace != "kube-system")
             | "\(.metadata.namespace)/\(.metadata.name)"'
  done | sort -u
)

# Нагрузка стартует до изоляции: окно «до» нужно как база, чтобы просадка
# приёма на отказе была видна относительно неё, а не абсолютных чисел.
load_start

# --- изоляция зоны через iptables -------------------------------------------

ZONE_ISOLATE_NS="chaos"
ZONE_ISOLATE_DS="zone-isolate"
ZONE_ISOLATE_LABEL="chaos.patsevanton/zone-isolate"

# Поднимает DaemonSet на узлах зоны. Как только контейнер стартовал, он сразу
# ставит DROP, и узел пропадает из API, поэтому подтвердить «готовность» пода
# на изолированном узле нельзя: считаем успехом появление подов на всех узлах.
apply_zone_drop() {
  local node deadline pods=0
  kubectl get namespace "${ZONE_ISOLATE_NS}" >/dev/null 2>&1 ||
    kubectl create namespace "${ZONE_ISOLATE_NS}" >/dev/null ||
    die "не удалось создать namespace ${ZONE_ISOLATE_NS}"
  # DROP_TIMEOUT в манифесте — плейсхолдер ${DROP_TIMEOUT}: подставляем
  # значение из --drop-timeout, иначе таймер снимет DROP через 600 с.
  DROP_TIMEOUT="${DROP_TIMEOUT}" envsubst "\${DROP_TIMEOUT}" \
    <k8s/chaos/zone-isolate-daemonset.yaml |
    kubectl apply -f - >/dev/null ||
    die "не удалось применить k8s/chaos/zone-isolate-daemonset.yaml"
  # Метка включает nodeSelector: без неё DaemonSet никуда не встанет.
  for node in "${zone_nodes[@]}"; do
    kubectl label node "${node}" "${ZONE_ISOLATE_LABEL}=true" --overwrite >/dev/null ||
      die "не удалось пометить узел ${node}"
  done
  deadline=$(($(date +%s) + 120))
  while [[ $(date +%s) -lt ${deadline} ]]; do
    pods="$(kubectl -n "${ZONE_ISOLATE_NS}" get pods \
      -l app.kubernetes.io/name="${ZONE_ISOLATE_DS}" -o json 2>/dev/null |
      jq -r '[.items[] | select(.spec.nodeName != null)] | length' 2>/dev/null || echo 0)"
    [[ "${pods:-0}" -ge ${#zone_nodes[@]} ]] && return 0
    sleep 2
  done
  [[ "${pods:-0}" -gt 0 ]] ||
    die "DaemonSet изоляции не появился на узлах зоны ${ZONE}"
  log "WARN: подтверждено ${pods} под(ов) изоляции из ${#zone_nodes[@]} — узел мог пропасть из API раньше"
}

cleanup_zone_drop() {
  local node
  for node in "${zone_nodes[@]}"; do
    kubectl label node "${node}" "${ZONE_ISOLATE_LABEL}-" >/dev/null 2>&1 || true
  done
  kubectl -n "${ZONE_ISOLATE_NS}" delete ds "${ZONE_ISOLATE_DS}" --ignore-not-found >/dev/null 2>&1 || true
}

# --- отказ ------------------------------------------------------------------

# В режимах drop и nlb-disable зона изолируется на заданное время, поэтому
# общий таймаут ожидания должен быть заведомо больше.
if [[ "${METHOD}" == "drop" && "${WAIT_TIMEOUT}" -le "${DROP_TIMEOUT}" ]]; then
  WAIT_TIMEOUT=$((DROP_TIMEOUT + 600))
  log "WAIT_TIMEOUT поднят до ${WAIT_TIMEOUT} с: изоляция держится ${DROP_TIMEOUT} с"
fi
if [[ "${METHOD}" == "nlb-disable" && "${WAIT_TIMEOUT}" -le "${NLB_HOLD}" ]]; then
  WAIT_TIMEOUT=$((NLB_HOLD + 600))
  log "WAIT_TIMEOUT поднят до ${WAIT_TIMEOUT} с: зона выключена на ${NLB_HOLD} с"
fi

t_isolated="$(elapsed)"
# Объявлен до ветки stop: в остальных режимах ВМ не останавливается.
t_stopped=""
# Кто вернёт узел, решается в цикле; значение читается в отчёте.
restore_action=""
nlb_deadline=0
if [[ "${METHOD}" == "stop" ]]; then
  log "Останавливаю ВМ ${instance_id} (узел ${NODE}, зона ${ZONE})"
  yc compute instance stop --id "${instance_id}" >/dev/null 2>&1 ||
    die "yc compute instance stop завершился ошибкой — проверьте ВМ ${instance_id}"
  # stop синхронный: к этому моменту ВМ уже STOPPED. Иначе, пока идёт
  # failover managed-БД, группа узлов успевает поднять ВМ, и опрос в цикле
  # видит её снова RUNNING — в отчёте остаётся «ВМ остановлена —».
  t_stopped="$(elapsed)"

  log "Увожу мастер PostgreSQL и Valkey из зоны ${ZONE}"
  failover_db_masters
elif [[ "${METHOD}" == "nlb-disable" ]]; then
  nlb_disable_zone
  nlb_deadline=$(($(date +%s) + NLB_HOLD))
else
  log "Изолирую зону ${ZONE} через iptables DROP на ${DROP_TIMEOUT} с (узлы: ${zone_nodes[*]})"
  apply_zone_drop
fi

# Значения могли быть сняты во время failover managed-БД — не затираем.
t_notready="${t_notready:-}"
t_sentry_fail=""
t_ch_degraded=""
t_node_ready="${t_node_ready:-}"
t_pods_running=""
t_sentry_ok=""
t_kafka_degraded=""
t_kafka_ok=""
t_urfz_positive=""
t_urfz_zero=""
t_data_stabilized=""
ur_peak=0

# В режиме drop мастер managed-БД не трогается: iptables на узлах кластера
# хосты managed-сервиса не задевает.
t_db_failover=""
if [[ "${METHOD}" == "stop" ]]; then
  t_db_failover="$(elapsed)"
fi

deadline=$(($(date +%s) + WAIT_TIMEOUT))
while [[ $(date +%s) -lt ${deadline} ]]; do
  now="$(elapsed)"

  # nlb-disable: узлы и поды живы, поэтому «восстановления» нет — держим
  # зону выключенной NLB_HOLD секунд и возвращаем в балансировку.
  if [[ "${METHOD}" == "nlb-disable" && "${nlb_deadline}" -gt 0 &&
    $(date +%s) -ge ${nlb_deadline} ]]; then
    nlb_enable_zone
    nlb_deadline=0
    t_node_ready="${t_node_ready:-${now}}"
    t_pods_running="${t_pods_running:-${now}}"
    [[ -n "${t_sentry_fail}" ]] ||
      log "Внешний адрес не терялся, пока зона была выключена на NLB"
  fi

  zone_ready="$(zone_ready_nodes)"
  node_state="$(node_ready_state)"
  if [[ "${node_state}" != "True" && -z "${t_notready}" ]]; then
    t_notready="${now}"
  fi

  if [[ -z "${t_stopped:-}" && "${METHOD}" == "stop" ]]; then
    status="$(instance_status)"
    # Пустой статус — ВМ уже удалена и пересоздаётся группой узлов.
    if [[ "${status}" == "STOPPED" || -z "${status}" ]]; then
      t_stopped="${now}"
    fi
  fi

  # Узел поднялся раньше первого опроса (failover занял больше времени, чем
  # перезапуск ВМ): отказа мы не видели, но прогон должен завершиться, а не
  # ждать --wait-timeout.
  if [[ "${METHOD}" == "stop" && -z "${t_notready}" && "${node_state}" == "True" ]]; then
    log "WARN: узел снова Ready до первого опроса — NotReady не наблюдался"
    t_notready="${now}"
    t_node_ready="${t_node_ready:-${now}}"
  fi

  code="$(sentry_status)"
  if [[ "${code}" != "200" && "${code}" != "301" && "${code}" != "302" && -z "${t_sentry_fail}" && "${code}" != "skip" ]]; then
    t_sentry_fail="${now}"
  fi
  if sentry_ok && [[ -z "${t_sentry_ok}" ]] &&
    { [[ -n "${t_notready}" ]] || [[ "${METHOD}" == "nlb-disable" ]]; }; then
    t_sentry_ok="${now}"
  fi

  replicas_now="$(ch_alive_replicas || true)"
  if [[ -n "${replicas_now}" && "${replicas_now}" -lt 3 && -z "${t_ch_degraded}" ]]; then
    t_ch_degraded="${now}"
  fi

  # Меньше двух готовых брокеров — кворум записи потерян. Возврат к двум
  # фиксируем только после этой просадки, иначе в отчёт попадает момент
  # старта, когда брокеры ещё целы и узел только объявили NotReady.
  brokers_now="$(kafka_pool_ready broker || echo 0)"
  if [[ "${brokers_now}" -lt 2 && -z "${t_kafka_degraded}" ]]; then
    t_kafka_degraded="${now}"
  fi
  if [[ -n "${t_kafka_degraded}" && "${brokers_now}" -ge 2 && -z "${t_kafka_ok}" ]]; then
    t_kafka_ok="${now}"
  fi

  # «Поды вернулись» считается только после того, как отказ уже зафиксирован:
  # в режиме drop до eviction поды зоны ещё Running, и без этой проверки
  # отчёт показывал восстановление раньше отказа.
  if [[ -n "${t_node_ready}" && "${zone_ready}" -ge 1 && -z "${t_pods_running}" ]] &&
    node_pods_recovered; then
    t_pods_running="${now}"
  fi
  alerts_poll
  # Узел вернулся сам или его пересоздала группа узлов под тем же именем;
  # если имя сменилось, считаем зону восстановленной, когда в ней снова
  # столько же Ready-узлов, сколько было до отказа.
  if [[ -z "${t_node_ready}" && -n "${t_notready}" ]] &&
    { [[ "${node_state}" == "True" ]] || [[ "${zone_ready}" -ge "${nodes_in_zone_before}" ]]; }; then
    t_node_ready="${now}"
    # Кто вернул узел: в stop это делает node group. Тот же instance id со
    # статусом RUNNING — ВМ запустили заново, пустой статус — пересоздали.
    if [[ "${METHOD}" == "stop" && -z "${restore_action}" ]]; then
      status="$(instance_status)"
      if [[ "${status}" == "RUNNING" ]]; then
        restore_action="started_by_node_group"
      elif [[ -z "${status}" ]]; then
        restore_action="recreated_by_node_group"
      fi
    fi
  fi

  ur="$(kafka_under_replicated || true)"
  # UR=0 фиксируем только после того, как видели UR>0: на первых опросах
  # брокер ещё не заметил потерю реплики и отдаёт 0, и отчёт показывал
  # «восстановилось через 30 с» вместо реального догона ISR.
  if [[ -n "${ur}" && "${ur}" -gt 0 ]]; then
    t_urfz_positive="${t_urfz_positive:-${now}}"
    if ((ur > ur_peak)); then
      ur_peak="${ur}"
    fi
  fi
  if [[ -n "${ur}" && "${ur}" == "0" && -n "${t_urfz_positive}" && -z "${t_urfz_zero}" ]]; then
    t_urfz_zero="${now}"
  fi

  if [[ -n "${t_node_ready}" && -n "${t_pods_running}" && -z "${t_sentry_fail}" ]] ||
    [[ -n "${t_node_ready}" && -n "${t_pods_running}" && -n "${t_sentry_ok}" ]]; then
    if [[ "${SENTRY_BASELINE_OK}" == true ]]; then
      log "Восстановление полное: узел Ready, поды зоны Running, Sentry отвечает"
    else
      log "Восстановление полное: узел Ready, поды зоны Running (Sentry не проверялся)"
    fi
    break
  fi
  if [[ "${RESTORE}" != true && "${METHOD}" == "stop" && -n "${t_notready}" && "${now}" -ge 60 ]]; then
    log "--no-restore: замер отказа снят, ждать возврата узла не буду"
    break
  fi

  sleep "${POLL_INTERVAL}"
done

# Если группа узлов не пересоздала ВМ, возвращаем её сами: иначе стенд
# останется без зоны до ручного вмешательства. В режиме drop ВМ не трогается —
# узел возвращается сам, когда таймер контейнера снимает правила DROP.
pre_restore_action="${restore_action:-}"
restore_action="none"
if [[ "${METHOD}" == "nlb-disable" ]]; then
  if [[ "${NLB_DISABLED}" == true ]]; then
    nlb_enable_zone
  fi
  restore_action="${pre_restore_action:-nlb_enabled}"
elif [[ "${RESTORE}" == true && -z "${t_node_ready}" ]]; then
  if [[ "${METHOD}" == "drop" ]]; then
    log "Жду, пока таймер изоляции (${DROP_TIMEOUT} с) снимет DROP и узел вернётся"
    restore_action="drop_timeout"
  else
    status="$(instance_status)"
    if [[ "${status}" == "STOPPED" ]]; then
      log "Узел сам не вернулся, запускаю ВМ ${instance_id}"
      if yc compute instance start --id "${instance_id}" >/dev/null 2>&1; then
        restore_action="started"
      else
        restore_action="start_failed"
      fi
    elif [[ -z "${status}" ]]; then
      restore_action="recreated_by_node_group"
    else
      restore_action="${status}"
    fi
  fi
  restore_deadline=$(($(date +%s) + 600))
  while [[ $(date +%s) -lt ${restore_deadline} ]]; do
    if [[ "$(zone_ready_nodes)" -ge 1 ]]; then
      t_node_ready="${t_node_ready:-$(elapsed)}"
      break
    fi
    sleep "${POLL_INTERVAL}"
  done
else
  # Узел вернулся сам (stop — группа узлов, drop — таймер изоляции).
  if [[ "${METHOD}" == "drop" && -n "${t_node_ready}" ]]; then
    restore_action="drop_timeout"
  else
    restore_action="${pre_restore_action:-none}"
  fi
fi

# После возврата узла данные ещё догоняют: рестартнувшая реплика ClickHouse
# не Ready, Kafka пересчитывает ISR. Снимок «после» сразу после Ready-узла
# показывал переходное состояние (2 живые реплики, UR>0) и выглядел как
# непережитый отказ. Ждём стабилизации с ограничением по времени.
if [[ -n "${t_node_ready}" ]]; then
  log "Жду стабилизации данных: ClickHouse 3/3, Kafka UR=0 (до ${STABILIZE_TIMEOUT} с)"
  stabilize_deadline=$(($(date +%s) + STABILIZE_TIMEOUT))
  ch_now=""
  ur_now=""
  brokers_now=""
  while [[ $(date +%s) -lt ${stabilize_deadline} ]]; do
    ch_now="$(ch_alive_replicas || true)"
    ur_now="$(kafka_under_replicated || true)"
    brokers_now="$(kafka_pool_ready broker || true)"
    if [[ -n "${ur_now}" && "${ur_now}" -gt "${ur_peak}" ]]; then
      ur_peak="${ur_now}"
    fi
    if [[ "${ch_now:-0}" -ge 3 && "${ur_now:-1}" == "0" && "${brokers_now:-0}" -ge 2 ]]; then
      t_data_stabilized="$(elapsed)"
      # В nlb-disable данные не деградируют: не пишем «UR вернулся к нулю»,
      # если under-replicated вообще не поднимались.
      if [[ -n "${t_urfz_positive}" ]]; then
        t_urfz_zero="${t_urfz_zero:-${t_data_stabilized}}"
      fi
      log "Данные стабилизировались: ClickHouse ${ch_now}/3, Kafka UR=0, брокеров ${brokers_now}"
      break
    fi
    sleep "${POLL_INTERVAL}"
  done
  if [[ -z "${t_data_stabilized}" ]]; then
    log "WARN: за ${STABILIZE_TIMEOUT} с данные не стабилизировались (ClickHouse ${ch_now:-?}/3, Kafka UR=${ur_now:-?}); в отчёте будет переходное состояние"
  fi
fi

# Окно «после» должно быть непустым: держим нагрузку ещё 30 с после
# стабилизации данных, затем останавливаем пробу.
if [[ -n "${LOAD_PID}" ]]; then
  log "Нагрузка после восстановления: жду 30 с, затем останавливаю пробу"
  sleep 30
  load_stop
fi

# Снимаем метки и DaemonSet сразу: в режиме drop к этому моменту таймер уже
# вернул правила, в режиме stop они и не ставились.
if [[ "${METHOD}" == "drop" ]]; then
  cleanup_zone_drop
fi
node_names_after="$(zone_node_names)"

log "Снимаю состояние после отказа"
snapshot "${LOG}"

code_after="$(sentry_status)"
ch_after="$(ch_alive_replicas || true)"
pg_after="$(pg_hosts || true)"
redis_after="$(redis_hosts || true)"
brokers_after="$(kafka_pool_ready broker || true)"
controllers_after="$(kafka_pool_ready controller || true)"
zone_running_after="$(pod_zone_table | awk -F'\t' -v zone="${ZONE}" '$4 == zone && $5 == "Running"' | wc -l)"
ur_after="$(kafka_under_replicated || true)"
keeper_after="$(keeper_ok && echo ok || echo fail)"
sentry_ok_after=false
sentry_ok && sentry_ok_after=true
pending_reasons="$(pending_reasons_json)"
pending_count="$(jq 'length' <<<"${pending_reasons}" 2>/dev/null || echo 0)"
if [[ "${pending_count:-0}" -gt 0 && -n "${t_node_ready}" ]]; then
  log "WARN: после возврата узла остались Pending-поды (${pending_count}); причины — в отчёте"
fi
pending_md="$(jq -r '.[] | "| `\(.pod)` | \(.reason) | \(.message | gsub("\\|"; "/")) |"' <<<"${pending_reasons}" 2>/dev/null || true)"
[[ -n "${pending_md}" ]] || pending_md="| — | — | — |"
load_json="$(load_summary_json)"
alerts_timeline="$(alerts_json)"
alerts_md="$(jq -r 'if length == 0 then "| — | — | — | — |" else (.[] | "| `\(.name)` | \(.first_s) | \(if .active_at_end then "не закрылся за прогон" else "\(.last_s)" end) | \(if .pre_existing then "да" else "нет" end) |") end' <<<"${alerts_timeline}" 2>/dev/null || echo '| — | — | — | — |')"
load_md="$(jq -r 'if .enabled then
  "| До отказа | \(.before.accepted_rps) | \(.before.p99_ms) | \(.before.share_429) | \(.before.share_errors) |\n| Во время отказа | \(.during.accepted_rps) | \(.during.p99_ms) | \(.during.share_429) | \(.during.share_errors) |\n| После восстановления | \(.after.accepted_rps) | \(.after.p99_ms) | \(.after.share_429) | \(.after.share_errors) |"
else "| — | — | — | — | — |" end' <<<"${load_json}" 2>/dev/null || echo '| — | — | — | — |')"
finished_at="$(date -u +%FT%TZ)"
duration="$(elapsed)"

cat >"${REPORT_JSON}" <<EOF
{
  "run": {
    "started_at": "${STARTED_AT}",
    "finished_at": "${finished_at}",
    "zone": "${ZONE}",
    "method": "${METHOD}",
    "drop_timeout_s": ${DROP_TIMEOUT},
    "node": "${NODE}",
    "zone_nodes": "${zone_nodes[*]}",
    "nodes_in_zone_after": "${node_names_after}",
    "instance_id": "${instance_id}",
    "wait_timeout_s": ${WAIT_TIMEOUT},
    "restore_action": "${restore_action}",
    "sentry_baseline_ok": ${SENTRY_BASELINE_OK},
    "restore_waited": ${RESTORE},
    "nlb": {
      "id": "${NLB}",
      "hold_s": ${NLB_HOLD},
      "disabled_until": "${NLB_DISABLED_UNTIL}"
    }
  },
  "pending_reasons": ${pending_reasons},
  "load": ${load_json},
  "alerts": ${alerts_timeline},
  "timings_s": {
    "not_ready": ${t_notready:-null},
    "instance_stopped": ${t_stopped:-null},
    "db_master_failover": ${t_db_failover:-null},
    "sentry_unavailable": ${t_sentry_fail:-null},
    "clickhouse_replicas_below_3": ${t_ch_degraded:-null},
    "node_ready": ${t_node_ready:-null},
    "pods_in_zone_running": ${t_pods_running:-null},
    "sentry_back": ${t_sentry_ok:-null},
    "kafka_brokers_below_2": ${t_kafka_degraded:-null},
    "kafka_two_brokers": ${t_kafka_ok:-null},
    "kafka_under_replicated_zero": ${t_urfz_zero:-null},
    "data_stabilized": ${t_data_stabilized:-null},
    "duration": ${duration}
  },
  "before": {
    "clickhouse_alive_replicas": ${ch_before:-null},
    "postgresql_hosts": "${pg_before}",
    "valkey_hosts": "${redis_before}",
    "kafka_brokers_ready": ${brokers_before:-null},
    "pods_running_in_zone": ${pods_in_zone_before}
  },
  "after": {
    "sentry_http": "${code_after}",
    "sentry_ok": ${sentry_ok_after},
    "clickhouse_alive_replicas": ${ch_after:-null},
    "postgresql_hosts": "${pg_after}",
    "valkey_hosts": "${redis_after}",
    "kafka_brokers_ready": ${brokers_after:-null},
    "kafka_controllers_ready": ${controllers_after:-null},
    "kafka_under_replicated": "${ur_after:-n/a}",
    "kafka_under_replicated_peak": ${ur_peak},
    "keeper_quorum": "${keeper_after}",
    "pods_running_in_zone": ${zone_running_after}
  }
}
EOF

fmt() {
  [[ -z "${1:-}" ]] && printf '—' || printf '%s' "$1"
}

case "${METHOD}" in
  drop)
    method_desc="iptables DROP на ${DROP_TIMEOUT} с"
    ;;
  nlb-disable)
    method_desc="зона выключена на NLB ${NLB} на ${NLB_HOLD} с (disabled_until: ${NLB_DISABLED_UNTIL:-n/a})"
    ;;
  *)
    method_desc="остановка ВМ узла"
    ;;
esac

cat >"${REPORT_MD}" <<EOF
# Тест отказа зоны ${ZONE}

- Начало: ${STARTED_AT}, конец: ${finished_at}
- Способ отказа: ${method_desc}
- Узлы зоны: ${zone_nodes[*]}
- Узел замера: \`${NODE}\`${instance_id:+, ВМ: \`${instance_id}\`}
- Узлы зоны после: ${node_names_after:-нет}
- Возврат узла: ${restore_action}
- Sentry: ${SENTRY_URL_RESOLVED:-n/a}$([[ "${SENTRY_BASELINE_OK}" == true ]] || echo ' (HTTP-проверка пропущена)')

## Тайминги

| Событие | С, от отказа |
|---|---|
| Изоляция включена | $(fmt "${t_isolated}") |
| ВМ остановлена | $(fmt "${t_stopped}") |
| Мастер PostgreSQL и Valkey уведён из зоны | $(fmt "${t_db_failover}") |
| Узел \`NotReady\` | $(fmt "${t_notready}") |
| Sentry не отвечает | $(fmt "${t_sentry_fail}") |
| Реплик ClickHouse меньше 3 | $(fmt "${t_ch_degraded}") |
| Узел \`Ready\` снова | $(fmt "${t_node_ready}") |
| Поды зоны \`Running\` | $(fmt "${t_pods_running}") |
| Sentry отвечает | $(fmt "${t_sentry_ok}") |
| Готовых брокеров Kafka меньше двух | $(fmt "${t_kafka_degraded}") |
| Два брокера Kafka готовы снова | $(fmt "${t_kafka_ok}") |
| Under-replicated partitions = 0 | $(fmt "${t_urfz_zero}") |
| ClickHouse 3/3 и Kafka UR=0 | $(fmt "${t_data_stabilized}") |
| Полное восстановление | ${duration} |

## Состояние

| Показатель | До | После |
|---|---|---|
| Живых реплик ClickHouse | $(fmt "${ch_before}") | $(fmt "${ch_after}") |
| Кворум Keeper | — | ${keeper_after} |
| Брокеров Kafka Ready | $(fmt "${brokers_before}") | $(fmt "${brokers_after}") |
| Контроллеров Kafka Ready | — | $(fmt "${controllers_after}") |
| Under-replicated partitions | — | $(fmt "${ur_after}") |
| Under-replicated partitions (пик за прогон) | — | ${ur_peak} |
| Подов зоны Running | ${pods_in_zone_before} | ${zone_running_after} |
| Sentry HTTP | — | ${code_after} |
| PostgreSQL (хост=зона/роль/состояние) | $(fmt "${pg_before:-n/a}") | $(fmt "${pg_after:-n/a}") |
| Valkey (хост=зона/роль/состояние) | $(fmt "${redis_before:-n/a}") | $(fmt "${redis_after:-n/a}") |

Сырые снимки состояния — в [snapshot.log](snapshot.log).

## Влияние на приём событий

Нагрузочная проба шлёт события в Sentry с заданным темпом и считает ответы
ingest-endpoint: 2xx — событие принято, 429 — rate limit, 0/5xx — ошибка или
обрыв. Это то, что видит клиент, в отличие от состояния подов.

| Фаза | Принято, соб/с | p99, мс | Доля 429 | Доля ошибок |
|---|---|---|---|---|
${load_md}

## Pending-поды после возврата узла

Поды, которые были на отключаемых узлах, но остались в \`Pending\`. Причина
берётся из \`.status.conditions[type=PodScheduled].reason\`: \`Unschedulable\`
с topology spread / anti-affinity / нехваткой ресурсов означает, что стенд
сам не восстановится, а ожидание планировщика — нормальный переезд.

| Под | Причина | Сообщение |
|---|---|---|
${pending_md}

## Алерты за прогон

Алерты читаются с vmalert \`/api/v1/alerts\` на каждом опросе. Пустая таблица —
за прогон не было ни одного firing-алерта; это тоже результат: просадка
приёма, не поднявшая алерт, остаётся незамеченной для дежурного.

Колонка «до изоляции» отделяет шум стенда от следствия отказа: \`InfoInhibitor\`
и \`RecordingRulesNoData\` поднимаются сами по себе и в отчёте не должны
читаться как реакция на потерю зоны. «Не закрылся за прогон» значит, что алерт
был firing на последнем опросе — тест кончился раньше, чем он закрылся.

| Алерт | Открылся, с от старта | Закрылся, с от старта | Был firing до изоляции |
|---|---|---|---|
${alerts_md}

## Вывод

$(if [[ -n "${t_pods_running}" && "${sentry_ok_after}" == true ]]; then
  if [[ -n "${t_data_stabilized}" ]]; then
    echo "Стенд пережил потерю зоны: узел вернулся, поды зоны снова Running, Sentry отвечает, данные догнались (ClickHouse 3/3, Kafka UR=0). Подробности о том, что именно деградировало в окне отказа, — в snapshot.log."
  else
    echo "Стенд пережил потерю зоны: узел вернулся, поды зоны снова Running, Sentry отвечает. Данные за ${STABILIZE_TIMEOUT} с не стабилизировались — проверьте snapshot.log."
  fi
else
  echo "Полного восстановления за ${WAIT_TIMEOUT} с не зафиксировано: проверьте snapshot.log и состояние узла ${NODE}."
fi)
EOF

cat "${REPORT_MD}"
echo
log "Отчёт: ${REPORT_MD}"

if [[ "${RESTORE}" != true ]]; then
  echo
  echo "Узел оставлен как есть (--no-restore)."
  if [[ "${METHOD}" == "drop" ]]; then
    echo "Изоляция снимется таймером (${DROP_TIMEOUT} с от старта). Метки и DaemonSet остались:"
    echo "  kubectl label node -l chaos.patsevanton/zone-isolate chaos.patsevanton/zone-isolate-"
    echo "  kubectl -n chaos delete ds zone-isolate"
  else
    echo "Если ВМ ещё существует: yc compute instance start --id ${instance_id}"
    echo "Если её уже пересоздала группа узлов, дождитесь Ready:"
    echo "  kubectl get nodes -l topology.kubernetes.io/zone=${ZONE}"
  fi
fi
