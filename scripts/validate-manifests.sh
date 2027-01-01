#!/usr/bin/env bash
# Проверка манифестов k8s/ и demo/ без кластера: kubeconform по схемам
# Kubernetes и CRD плюс yamllint. Кластер не нужен — ловит опечатку в
# apiVersion, kind или полях манифеста до `kubectl apply`.
#
# Что делает:
#   1. рендерит все манифесты k8s/ и demo/ через envsubst: в шаблонах
#      k8s/nodestore-perf/*-job.yaml и demo/ стоят ${ИМЯ}, их подставляют
#      scripts/test-nodestore-perf.sh и scripts/deploy-demo.sh, для проверки
#      подставляются образцовые значения из блока ниже;
#   2. гоняет kubeconform со схемами Kubernetes 1.35 (версия стенда, см.
#      k8s.tf) и CRD из datreeio/CRDs-catalog: Strimzi
#      Kafka/KafkaNodePool/KafkaUser, Altinity
#      ClickHouseInstallation/ClickHouseKeeperInstallation, KEDA
#      ScaledObject, VM-operator VMServiceScrape/VMPodScrape;
#   3. гоняет yamllint по исходным файлам с правилами из .yamllint.
#
# Ресурсы, для которых в CRDs-catalog нет схемы, по умолчанию считаются
# ошибкой (`-ignore-missing-schemas` не используем): иначе опечатка в kind или
# apiVersion молча уходит в `Skipped`, а вместе с ней и весь смысл проверки.
# Известный пробел — Chaos Mesh: его CRD в CRDs-catalog не публикуются, поэтому
# три используемых вида (и CustomResourceDefinition) прописаны в -skip ниже. Если добавляете новый CR Chaos
# Mesh, добавьте его в этот список (или принесите JSON-схему) — иначе проверка
# упадёт с `could not find schema`.
#
# Требования: kubeconform, yamllint, envsubst (пакет gettext-base).
#   go install github.com/yannh/kubeconform/cmd/kubeconform@v0.8.0
#   # или бинарник с https://github.com/yannh/kubeconform/releases
#   pip install yamllint
#
# Использование:
#   ./scripts/validate-manifests.sh

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

kubernetes_version=1.35.0
crds_catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

die() {
  echo "ошибка: $*" >&2
  exit 1
}

command -v kubeconform >/dev/null || die "kubeconform не найден в PATH"
command -v yamllint >/dev/null || die "yamllint не найден в PATH"
command -v envsubst >/dev/null || die "envsubst не найден в PATH (пакет gettext-base)"

# Образцовые значения для переменных шаблонов k8s/nodestore-perf/*-job.yaml:
# имена и значения задаются здесь один раз, список переменных для envsubst
# собирается из них же. Значения подобраны так, чтобы проходить схемы: имя —
# валидный DNS-label, activeDeadlineSeconds — целое.
template_samples=(
  JOB_NAME=validate-manifests
  ACTIVE_DEADLINE=3600
  MODE=mixed
  OBJECTS=1000
  OBJECT_BYTES=2048
  CONCURRENCY=4
  RPS=20
  DURATION=300
  WARMUP=60
  SETTLE=60
  WORKERS=4
  EVENT_BYTES=2048
  SHARD_COUNT=1
  SHARD_INDEX=0
  RAMP=60
  TRANSACTION_RATIO=0.1
  STAT_BUCKET=false
  DEMO_NAMESPACE_PYTHON=demo-python
  DEMO_NAMESPACE_NODE=demo-nodejs
)
template_vars=""
for sample in "${template_samples[@]}"; do
  template_vars+=" \${${sample%%=*}}"
done

mapfile -t files < <(find k8s demo -name '*.yaml' | sort)
((${#files[@]} > 0)) || die "манифесты k8s/ и demo/ не найдены"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

for file in "${files[@]}"; do
  mkdir -p "$tmp/$(dirname "$file")"
  env "${template_samples[@]}" envsubst "$template_vars" <"$file" >"$tmp/$file"
done

echo "== yamllint: ${#files[@]} файлов"
yamllint -c .yamllint -f parsable "${files[@]}"

echo "== kubeconform: Kubernetes ${kubernetes_version} + CRDs-catalog"
# Chaos Mesh: схем нет в CRDs-catalog, используемые виды прописаны явно (см.
# шапку). kubeconform принимает список в одном -skip через запятую: повторный
# -skip перекрывает предыдущий, а не дополняет его.
chaos_kinds=(Schedule NetworkChaos StressChaos)
chaos_skip_parts=()
for kind in "${chaos_kinds[@]}"; do
  chaos_skip_parts+=("chaos-mesh.org/v1alpha1/${kind}")
done
chaos_skip="$(
  IFS=,
  echo "${chaos_skip_parts[*]}"
)"

# kubeconform запускается из каталога с рендером, чтобы в сообщениях об
# ошибках были те же пути, что и в репозитории. Каталог кэша схем задаём
# явно: между прогонами он не переиспользуется, зато не пишет в $HOME.
mkdir -p "$tmp/.cache"
status=0
(
  cd "$tmp"
  kubeconform \
    -strict \
    -summary \
    -kubernetes-version "$kubernetes_version" \
    -skip "CustomResourceDefinition,${chaos_skip}" \
    -cache "$tmp/.cache" \
    -schema-location default \
    -schema-location "$crds_catalog" \
    "${files[@]}"
) || status=$?

if ((status != 0)); then
  die "kubeconform нашёл невалидные манифесты (см. вывод выше)"
fi
