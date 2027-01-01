#!/usr/bin/env bash
# Preflight по квотам облака перед `terraform -chdir=terraform apply`.
#
# Зачем: `terraform -chdir=terraform apply` идёт 15–20 минут, создаёт сеть, кластер Kubernetes
# и Managed PostgreSQL, и только на Valkey падает с `not enough quota`. К тому
# моменту половина стенда уже создана и занимает квоту, а причина видна лишь
# в последней строке лога. Скрипт проверяет те квоты, в которые стенд упирается
# по расчёту, до создания ресурсов.
#
# Считаются квоты уровня облака (resource-manager.cloud): `mdb.*` — общие для
# всех managed-баз, `compute.instanceCores.count.<zone>` и
# `compute.instanceMemory.size.<zone>` — по зонам.
#
# Расчёт под текущие значения репозитория:
#   Managed PostgreSQL s2.small (4 vCPU, 16 GiB, 32 GiB SSD) × 3 хоста;
#   Valkey hm3-c4-m16 (4 vCPU, 16 GiB, 32 GiB SSD) × 3 хоста;
#   узлы по 16 vCPU / 64 GiB / 50 GiB boot: до 4 в A и D, 2 в F — квота
#   compute.instanceCores.count.ru-central1-f = 32 vCPU, запросы на 36, 48 и
#   64 vCPU отклонены quota-manager; после увеличения квоты поставить 4 и для F;
#   тома на зону сверх boot-дисков — 175 GiB: Kafka broker 100 GiB,
#   контроллер Kafka 10 GiB, реплика ClickHouse 40 GiB, Keeper 10 GiB,
#   vmstorage 10 GiB, vmselect 1 GiB, Alertmanager 1 GiB, Grafana 1 GiB,
#   taskbroker 1 GiB, symbolicator 1 GiB.
# Если меняете пресеты или max узлов в terraform/k8s.tf — правьте константы ниже.
#
# Использование:
#   ./scripts/check-quotas.sh                # квота папки из yc config
#   YC_FOLDER_ID=b1g... ./scripts/check-quotas.sh
#
# Переменные:
#   YC_FOLDER_ID  — папка, в которой будет развёрнут стенд
set -euo pipefail

FOLDER_ID="${YC_FOLDER_ID:-$(yc config get folder-id 2>/dev/null || true)}"
[[ -n "${FOLDER_ID}" ]] || {
  echo "ERROR: не задан YC_FOLDER_ID и нет folder-id в yc config" >&2
  exit 1
}
command -v jq >/dev/null 2>&1 || {
  echo "ERROR: не найден jq" >&2
  exit 1
}

# Требования стенда. vCPU и GiB — целые, байты считаются из GiB.
MDB_CPU_NEED=24
MDB_MEMORY_GIB_NEED=96
MDB_SSD_GIB_NEED=192
MDB_CLUSTERS_NEED=2

declare -A ZONE_NODES=([ru - central1 - a]=4 [ru - central1 - d]=4 [ru - central1 - f]=2)
NODE_VCPU=16
NODE_MEMORY_GIB=64
NODE_BOOT_GIB=50
# Тома в каждой зоне (PVC по одному на зону у реплицированных сервисов):
# Kafka broker 100 + контроллер Kafka 10 + реплика ClickHouse 40 + Keeper 10 +
# vmstorage 10 + vmselect 1 + Alertmanager 1 + Grafana 1 + taskbroker 1 +
# symbolicator 1 = 175 GiB.
ZONE_VOLUMES_GIB=175

CLOUD_ID="$(yc resource-manager folder get "${FOLDER_ID}" --format json 2>/dev/null | jq -r '.cloud_id // empty')"
[[ -n "${CLOUD_ID}" ]] || {
  echo "ERROR: не удалось определить cloud_id для папки ${FOLDER_ID}" >&2
  exit 1
}

limits_json() {
  yc quota-manager quota-limit list --resource-id "${CLOUD_ID}" \
    --resource-type resource-manager.cloud --service "$1" --format json 2>/dev/null
}

# free(quota_id) = limit - usage, в единицах квоты (vCPU, байты, штуки).
free_of() {
  jq -r --arg q "$2" '[(.quota_limits // [])[] | select(.quota_id == $q) | (.limit - .usage)][0] // "missing"' <<<"$1"
}

failures=()
rows=()

check() { # check <service> <quota_id> <need> <unit>
  local service="$1" quota="$2" need="$3" unit="$4" free
  free="$(free_of "${LIMITS[$service]}" "${quota}")"
  if [[ "${free}" == "missing" ]]; then
    failures+=("${quota}: квота не найдена в облаке ${CLOUD_ID}")
    rows+=("$(printf '%-46s %12s %12s %12s %s' "${quota}" "—" "—" "${need}" "нет квоты")")
    return
  fi
  local status="ok"
  if ((free < need)); then
    status="КОРОТКО"
    failures+=("${quota}: свободно ${free}, нужно ${need} ${unit}")
  fi
  rows+=("$(printf '%-46s %12s %12s %12s %s' "${quota}" "${free}" "${need}" "${unit}" "${status}")")
}

declare -A LIMITS=()
LIMITS[mdb]="$(limits_json mdb)"
LIMITS[compute]="$(limits_json compute)"

check mdb "mdb.clusters.count" "$((MDB_CLUSTERS_NEED))" "шт"
check mdb "mdb.cpu.count" "$((MDB_CPU_NEED))" "vCPU"
check mdb "mdb.memory.size" "$((MDB_MEMORY_GIB_NEED * 1024 * 1024 * 1024))" "байт"
check mdb "mdb.ssd.size" "$((MDB_SSD_GIB_NEED * 1024 * 1024 * 1024))" "байт"

for zone in "${!ZONE_NODES[@]}"; do
  nodes="${ZONE_NODES[$zone]}"
  check compute "compute.instanceCores.count.${zone}" "$((nodes * NODE_VCPU))" "vCPU"
  check compute "compute.instanceMemory.size.${zone}" \
    "$((nodes * NODE_MEMORY_GIB * 1024 * 1024 * 1024))" "байт"
  check compute "compute.ssdDisks.size.${zone}" \
    "$(((nodes * NODE_BOOT_GIB + ZONE_VOLUMES_GIB) * 1024 * 1024 * 1024))" "байт"
done

printf 'Квота | Свободно | Нужно | Единица | Итог\n'
printf '%s\n' "${rows[@]}"

if [[ ${#failures[@]} -gt 0 ]]; then
  echo
  echo "Квот не хватает:" >&2
  printf '  - %s\n' "${failures[@]}" >&2
  echo
  echo "Поднимите квоты в облаке ${CLOUD_ID} или уменьшите пресеты/узлы." >&2
  echo "Без этого terraform -chdir=terraform apply упадёт в середине и оставит половину стенда." >&2
  exit 1
fi

echo
echo "Квот достаточно: стенд укладывается в свободные лимиты облака ${CLOUD_ID}."
