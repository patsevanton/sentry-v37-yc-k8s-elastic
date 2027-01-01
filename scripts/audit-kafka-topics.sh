#!/usr/bin/env bash
# Аудит топиков Kafka: RF, ISR и недореплицированные партиции.
#
# Зачем: `auto.create.topics.enable: true` и дефолт `num.partitions` означают,
# что топик может появиться с числом партиций и RF, которых никто не выбирал.
# Sentry рассчитывает на `replication.factor=3` и `min.insync.replicas=2`:
# при RF=1 потеря зоны уносит данные партиции, а при ISR<2 запись с acks=all
# встаёт. Скрипт читает метрики Kafka Exporter (контейнер в поде брокера) и
# падает, если хотя бы у одного топика RF < 3, ISR < 2 или есть
# under-replicated партиции.
#
# Использование:
#   ./scripts/audit-kafka-topics.sh
#   EXPECTED_RF=3 MIN_ISR=2 ./scripts/audit-kafka-topics.sh
#
# Переменные:
#   KAFKA_NAMESPACE  — namespace Kafka (по умолчанию kafka)
#   EXPECTED_RF      — ожидаемый replication factor (по умолчанию 3)
#   MIN_ISR          — минимальный in-sync replicas (по умолчанию 2)
set -euo pipefail

KAFKA_NAMESPACE="${KAFKA_NAMESPACE:-kafka}"
EXPECTED_RF="${EXPECTED_RF:-3}"
MIN_ISR="${MIN_ISR:-2}"

need() { command -v "$1" >/dev/null 2>&1 || {
  echo "ERROR: не найдена утилита $1" >&2
  exit 1
}; }
need kubectl
need awk
need jq

pod="$(kubectl -n "${KAFKA_NAMESPACE}" get pods -l app.kubernetes.io/name=kafka-exporter \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
[[ -n "${pod}" ]] || {
  echo "ERROR: нет Running-пода kafka-exporter в namespace ${KAFKA_NAMESPACE}" >&2
  exit 1
}

# Порт берём из спецификации пода: у Kafka Exporter он называется
# `tcp-prometheus`, и это не тот 9404, на котором JMX Exporter брокера отдаёт
# kafka_* метрики — RF и ISR публикует именно Kafka Exporter.
port="$(kubectl -n "${KAFKA_NAMESPACE}" get pod "${pod}" -o json 2>/dev/null |
  jq -r '[.spec.containers[].ports[]? | select(.name == "tcp-prometheus") | .containerPort][0] // empty')"
[[ -n "${port}" ]] || {
  echo "ERROR: у ${pod} нет порта tcp-prometheus" >&2
  exit 1
}

metrics="$(kubectl get --raw "/api/v1/namespaces/${KAFKA_NAMESPACE}/pods/${pod}:${port}/proxy/metrics" 2>/dev/null || true)"
[[ -n "${metrics}" ]] || {
  echo "ERROR: метрики Kafka Exporter недоступны на ${pod}:${port}" >&2
  exit 1
}

# topic -> минимальный RF и минимальный ISR по партициям.
tmp="$(mktemp)"
trap 'rm -f "${tmp}"' EXIT
printf '%s\n' "${metrics}" | awk '
  /^kafka_topic_partition_replicas\{/ { match($0, /topic="[^"]+"/); t=substr($0,RSTART+7,RLENGTH-8); if ($2+0 < minrf[t] || minrf[t] == "") minrf[t]=$2+0 }
  /^kafka_topic_partition_in_sync_replica\{/ { match($0, /topic="[^"]+"/); t=substr($0,RSTART+7,RLENGTH-8); if ($2+0 < minisr[t] || minisr[t] == "") minisr[t]=$2+0 }
  /^kafka_topic_partition_under_replicated_partition\{/ && $2+0 > 0 { match($0, /topic="[^"]+"/); t=substr($0,RSTART+7,RLENGTH-8); ur[t]++ }
  END { for (t in minrf) printf "%s %d %d %d\n", t, minrf[t], (t in minisr ? minisr[t] : 0), (t in ur ? ur[t] : 0) }
' >"${tmp}"

if [[ ! -s "${tmp}" ]]; then
  echo "ERROR: в метриках нет kafka_topic_partition_replicas — проверьте, что Kafka Exporter включён" >&2
  exit 1
fi

bad=0
printf '%-48s %3s %3s %s\n' "Топик" "RF" "ISR" "Under-replicated партиций"
while read -r topic rf isr ur; do
  status=""
  [[ "${rf}" -lt "${EXPECTED_RF}" ]] && {
    status="RF<${EXPECTED_RF}"
    bad=1
  }
  [[ "${isr}" -lt "${MIN_ISR}" ]] && {
    status="${status:+${status}, }ISR<${MIN_ISR}"
    bad=1
  }
  [[ "${ur}" -gt 0 ]] && {
    status="${status:+${status}, }UR=${ur}"
    bad=1
  }
  printf '%-48s %3d %3d %d %s\n' "${topic}" "${rf}" "${isr}" "${ur}" "${status:+<- ${status}}"
done < <(sort "${tmp}")

if [[ "${bad}" -ne 0 ]]; then
  echo
  echo "Аудит не пройден: ожидались RF=${EXPECTED_RF}, ISR>=${MIN_ISR}, UR=0." >&2
  exit 1
fi

echo
echo "Аудит пройден: у всех топиков RF=${EXPECTED_RF}, ISR>=${MIN_ISR}, under-replicated партиций нет."
