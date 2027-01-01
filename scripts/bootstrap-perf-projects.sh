#!/usr/bin/env bash
# Создаёт проекты `perf-N` и печатает их DSN по одному в строке.
#
# Зачем это нужно. Sentry выбирает партицию топика `events` по ключу
# проекта, поэтому весь поток событий одного DSN уходит в одну партицию.
# Тогда ни партиции, ни консьюмеры не дают ничего: один брокер-лидер пишет всю
# нагрузку, его лог растёт на десятки гигабайт в час, `retention` не успевает
# удалять сегменты, ISR схлопывается и продюсеры получают
# `Timed out ProduceRequest`. Генератор берёт по DSN на thread, поэтому
# несколько проектов распределяют нагрузку по партициям.
#
# Переменные:
#   SENTRY_URL        — адрес Sentry (обязателен);
#   SENTRY_ORG        — организация (по умолчанию sentry);
#   SENTRY_TEAM       — команда (по умолчанию sentry);
#   SENTRY_AUTH_TOKEN — токен с правом создавать проекты; если не задан,
#                       читается из Secret sentry-demo-token, затем
#                       sentry-auth-token в namespace sentry.
#
# Использование:
#   ./scripts/bootstrap-perf-projects.sh 24                 # DSN построчно
#   ./scripts/bootstrap-perf-projects.sh 24 | paste -sd,    # одной строкой
set -euo pipefail

NAMESPACE="${SENTRY_NAMESPACE:-sentry}"
SENTRY_ORG="${SENTRY_ORG:-sentry}"
SENTRY_TEAM="${SENTRY_TEAM:-sentry}"
COUNT="${1:-24}"

SENTRY_URL="${SENTRY_URL:-}"
if [[ -z "${SENTRY_URL}" ]]; then
  echo "ERROR: не задан SENTRY_URL" >&2
  exit 1
fi
SENTRY_URL="${SENTRY_URL%/}"

if ! [[ "${COUNT}" =~ ^[0-9]+$ ]] || ((COUNT < 1)); then
  echo "ERROR: количество проектов должно быть целым числом >= 1" >&2
  exit 2
fi

if [[ -z "${SENTRY_AUTH_TOKEN:-}" ]]; then
  for key in sentry-demo-token sentry-auth-token; do
    SENTRY_AUTH_TOKEN="$(kubectl -n "${NAMESPACE}" get secret "${key}" \
      -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    [[ -n "${SENTRY_AUTH_TOKEN}" ]] && break
  done
fi
[[ -n "${SENTRY_AUTH_TOKEN:-}" ]] ||
  {
    echo "ERROR: нет токена: задайте SENTRY_AUTH_TOKEN" >&2
    exit 1
  }

auth=(-H "Authorization: Bearer ${SENTRY_AUTH_TOKEN}" -H "Content-Type: application/json")

ensure_project() {
  local slug="$1"
  if curl -sfS "${auth[@]}" \
    "${SENTRY_URL}/api/0/teams/${SENTRY_ORG}/${SENTRY_TEAM}/projects/" |
    jq -e --arg slug "$slug" '.[] | select(.slug == $slug)' >/dev/null; then
    return
  fi
  curl -sfS "${auth[@]}" -X POST \
    "${SENTRY_URL}/api/0/teams/${SENTRY_ORG}/${SENTRY_TEAM}/projects/" \
    -d "{\"name\":\"Perf ${slug#perf-}\",\"slug\":\"${slug}\",\"platform\":\"python\"}" >/dev/null
  echo "project created: ${slug}" >&2
}

ensure_dsn() {
  local slug="$1" dsn
  dsn="$(curl -sfS "${auth[@]}" \
    "${SENTRY_URL}/api/0/projects/${SENTRY_ORG}/${slug}/keys/" |
    jq -r 'first(.[]?.dsn.public // empty)')"
  if [[ -z "${dsn}" ]]; then
    dsn="$(curl -sfS "${auth[@]}" -X POST \
      "${SENTRY_URL}/api/0/projects/${SENTRY_ORG}/${slug}/keys/" \
      -d '{"name":"auto-generated"}' | jq -r '.dsn.public')"
  fi
  [[ -n "${dsn}" && "${dsn}" != "null" ]] ||
    {
      echo "ERROR: не удалось получить DSN проекта ${slug}" >&2
      exit 1
    }
  printf '%s\n' "${dsn}"
}

for i in $(seq 1 "${COUNT}"); do
  slug="perf-${i}"
  ensure_project "${slug}"
  ensure_dsn "${slug}"
done
