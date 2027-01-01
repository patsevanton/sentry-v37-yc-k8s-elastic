#!/usr/bin/env bash
# Разворачивает демо-клиенты Sentry (Python и Node.js) на живом стенде.
#
# Что делает:
#   1. берёт Sentry auth token из Secret sentry-auth-token; если его нет —
#      создаёт API-токен через `sentry shell` в поде sentry-web;
#   2. запускает scripts/bootstrap-sentry-projects.sh: создаёт проекты
#      demo-python/demo-node и K8S-секреты с DSN;
#   3. применяет Deployment и Service демо-клиентов;
#   4. ждёт rollout и проверяет, что события доходят до Sentry.
#
# Требования: kubectl с контекстом стенда, namespace sentry с запущенным
# sentry-web, собранные images в ghcr.io (см. .github/workflows/docker.yml).
#
# Использование:
#   ./scripts/deploy-demo.sh
#   SENTRY_URL=http://sentry.1.2.3.4.sslip.io ./scripts/deploy-demo.sh
#
# Переменные:
#   SENTRY_URL        — адрес Sentry (по умолчанию `terraform -chdir=terraform output -raw sentry_url`)
#   SENTRY_ORG        — организация в Sentry (по умолчанию sentry)
#   SENTRY_TEAM       — команда в Sentry (по умолчанию sentry)
#   DEMO_NAMESPACE_*  — переопределение namespace'ов демо-клиентов
set -euo pipefail

cd "$(dirname "$0")/.."

NAMESPACE="${SENTRY_NAMESPACE:-sentry}"
SENTRY_ORG="${SENTRY_ORG:-sentry}"
SENTRY_TEAM="${SENTRY_TEAM:-sentry}"
PYTHON_NAMESPACE="${DEMO_NAMESPACE_PYTHON:-demo-python}"
NODE_NAMESPACE="${DEMO_NAMESPACE_NODE:-demo-nodejs}"
command -v envsubst >/dev/null 2>&1 || {
  echo "ERROR: не найден envsubst (пакет gettext-base)" >&2
  exit 1
}

SENTRY_URL="${SENTRY_URL:-$(terraform -chdir=terraform output -raw sentry_url 2>/dev/null || true)}"
if [[ -z "${SENTRY_URL}" ]]; then
  echo "ERROR: не задан SENTRY_URL и terraform -chdir=terraform output sentry_url пуст" >&2
  exit 1
fi
SENTRY_URL="${SENTRY_URL%/}"

if ! kubectl -n "${NAMESPACE}" get deploy sentry-web >/dev/null 2>&1; then
  echo "ERROR: в namespace ${NAMESPACE} нет deployment/sentry-web — сначала установите Sentry" >&2
  exit 1
fi

# --- 1. Sentry auth token -----------------------------------------------------
# Демо-скрипту нужны write-скоупы. В README §6 шаг с экспортёром кладёт в
# sentry-auth-token read-only токен: на нём создание проектов падает с 403.
# Поэтому у демо отдельный Secret — sentry-demo-token. Старый
# sentry-auth-token читается как fallback для стендов, где он ещё write.
token_from_secret() {
  local key token
  for key in sentry-demo-token sentry-auth-token; do
    token="$(kubectl -n "${NAMESPACE}" get secret "${key}" \
      -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    if [[ -n "${token}" ]]; then
      printf '%s' "${token}"
      return
    fi
  done
}

token_can_write() {
  local access
  access="$(curl -s -H "Authorization: Bearer ${SENTRY_AUTH_TOKEN}" --max-time 30 \
    "${SENTRY_URL}/api/0/organizations/${SENTRY_ORG}/" | jq -r '.access // [] | join(" ")')"
  [[ " ${access} " == *" project:write "* && " ${access} " == *" org:write "* ]]
}

create_token() {
  # Токен создаётся прямо в базе Sentry, без похода в UI.
  kubectl -n "${NAMESPACE}" exec deploy/sentry-web -- sentry shell -c "
from django.contrib.auth import get_user_model
from sentry.models.apitoken import ApiToken

user = get_user_model().objects.filter(is_superuser=True).order_by('id').first()
if user is None:
    raise SystemExit('no superuser in Sentry yet, run the install again')
token = ApiToken.objects.create(
    user=user,
    name='demo-deploy',
    scope_list=[
        'org:read', 'org:write',
        'project:read', 'project:write', 'project:releases',
        'event:read', 'event:write',
    ],
)
print(token.token)
" 2>/dev/null | grep -oE '^[0-9a-f]{64}$' | tail -1
}

SENTRY_AUTH_TOKEN="${SENTRY_AUTH_TOKEN:-$(token_from_secret)}"

if [[ -n "${SENTRY_AUTH_TOKEN}" ]] && ! token_can_write; then
  echo "==> найденный токен без прав на запись (read-only токен экспортёра), выпускаю отдельный"
  SENTRY_AUTH_TOKEN=""
fi

if [[ -z "${SENTRY_AUTH_TOKEN}" ]]; then
  echo "==> выпускаю write-токен для демо через sentry shell"
  SENTRY_AUTH_TOKEN="$(create_token)"
  if [[ -z "${SENTRY_AUTH_TOKEN}" ]]; then
    echo "ERROR: не удалось создать API-токен Sentry" >&2
    exit 1
  fi
  kubectl -n "${NAMESPACE}" create secret generic sentry-demo-token \
    --from-literal=token="${SENTRY_AUTH_TOKEN}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "==> токен сохранён в Secret ${NAMESPACE}/sentry-demo-token"
fi

if [[ "$(curl -s -o /dev/null -w '%{http_code}' \
  -H "Authorization: Bearer ${SENTRY_AUTH_TOKEN}" \
  --max-time 30 "${SENTRY_URL}/api/0/organizations/${SENTRY_ORG}/")" != "200" ]]; then
  echo "ERROR: токен не принимается ${SENTRY_URL}/api/0/organizations/${SENTRY_ORG}/" >&2
  exit 1
fi

# --- 2. Проекты, DSN и Secret'ы ----------------------------------------------
echo "==> создаю проекты и DSN в Sentry"
SENTRY_URL="${SENTRY_URL}" \
  SENTRY_ORG="${SENTRY_ORG}" \
  SENTRY_TEAM="${SENTRY_TEAM}" \
  SENTRY_AUTH_TOKEN="${SENTRY_AUTH_TOKEN}" \
  DEMO_NAMESPACE_PYTHON="${PYTHON_NAMESPACE}" \
  DEMO_NAMESPACE_NODE="${NODE_NAMESPACE}" \
  bash scripts/bootstrap-sentry-projects.sh

# --- 3. Демо-клиенты ---------------------------------------------------------
echo "==> применяю манифесты демо-клиентов"
# Namespace'ы в манифестах — плейсхолдеры ${DEMO_NAMESPACE_*}; подставляем
# значения, иначе kubectl применит их в demo-python/demo-nodejs.
render_demo() {
  DEMO_NAMESPACE_PYTHON="${PYTHON_NAMESPACE}" \
    DEMO_NAMESPACE_NODE="${NODE_NAMESPACE}" \
    envsubst "\${DEMO_NAMESPACE_PYTHON} \${DEMO_NAMESPACE_NODE}" <"$1"
}
render_demo demo/demo-python/deployment-python.yaml | kubectl apply -f -
render_demo demo/demo-python/service.yaml | kubectl apply -f -
render_demo demo/demo-nodejs/deployment-node.yaml | kubectl apply -f -
render_demo demo/demo-nodejs/service.yaml | kubectl apply -f -

kubectl -n "${PYTHON_NAMESPACE}" rollout status deploy/sentry-demo-python --timeout=600s
kubectl -n "${NODE_NAMESPACE}" rollout status deploy/sentry-demo-node --timeout=600s

# --- 4. Проверка -------------------------------------------------------------
echo "==> проверяю, что события доходят до Sentry"
sleep 20
for project in demo-python demo-node; do
  count="$(curl -s --max-time 30 \
    -H "Authorization: Bearer ${SENTRY_AUTH_TOKEN}" \
    "${SENTRY_URL}/api/0/projects/${SENTRY_ORG}/${project}/issues/" |
    python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null || echo 0)"
  echo "    ${project}: issues=${count}"
done

echo
echo "Готово. Дальше:"
echo "  kubectl -n ${PYTHON_NAMESPACE} get pods"
echo "  kubectl -n ${NODE_NAMESPACE} get pods"
echo "  curl http://sentry-demo-python.${PYTHON_NAMESPACE}.svc.cluster.local:8080/demo/message  # изнутри кластера"
echo "  ${SENTRY_URL}/organizations/${SENTRY_ORG}/issues/"
