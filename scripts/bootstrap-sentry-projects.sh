#!/usr/bin/env bash
set -euo pipefail

: "${SENTRY_URL:?missing SENTRY_URL}"
: "${SENTRY_ORG:?missing SENTRY_ORG}"
: "${SENTRY_TEAM:?missing SENTRY_TEAM}"
: "${SENTRY_AUTH_TOKEN:?missing SENTRY_AUTH_TOKEN}"

PYTHON_NAMESPACE="${DEMO_NAMESPACE_PYTHON:-demo-python}"
NODE_NAMESPACE="${DEMO_NAMESPACE_NODE:-demo-nodejs}"
command -v envsubst >/dev/null 2>&1 || {
  echo "ERROR: не найден envsubst (пакет gettext-base)" >&2
  exit 1
}

auth=(-H "Authorization: Bearer ${SENTRY_AUTH_TOKEN}" -H "Content-Type: application/json")

ensure_project() {
  local slug="$1"
  local name="$2"
  local platform="$3"

  if curl -sfS "${auth[@]}" \
    "${SENTRY_URL}/api/0/teams/${SENTRY_ORG}/${SENTRY_TEAM}/projects/" \
    | jq -e --arg slug "$slug" '.[] | select(.slug == $slug)' >/dev/null; then
    echo "project exists: ${slug}"
    return
  fi

  curl -sfS "${auth[@]}" -X POST \
    "${SENTRY_URL}/api/0/teams/${SENTRY_ORG}/${SENTRY_TEAM}/projects/" \
    -d "{\"name\":\"${name}\",\"slug\":\"${slug}\",\"platform\":\"${platform}\"}" >/dev/null
  echo "project created: ${slug}"
}

ensure_dsn() {
  local project_slug="$1"

  local dsn
  dsn="$(curl -sfS "${auth[@]}" \
    "${SENTRY_URL}/api/0/projects/${SENTRY_ORG}/${project_slug}/keys/" \
    | jq -r 'first(.[]?.dsn.public // empty)')"

  if [[ -z "${dsn}" ]]; then
    dsn="$(curl -sfS "${auth[@]}" -X POST \
      "${SENTRY_URL}/api/0/projects/${SENTRY_ORG}/${project_slug}/keys/" \
      -d '{"name":"auto-generated"}' \
      | jq -r '.dsn.public')"
  fi

  printf '%s\n' "${dsn}"
}

# Projects used in demo
ensure_project "demo-node" "Demo Node" "node"
ensure_project "demo-python" "Demo Python" "python"

# Projects used in examples
ensure_project "native" "Native Debug Sample" "native"
ensure_project "sourcemap-upload" "Sourcemap Upload" "javascript"

NODE_DSN="$(ensure_dsn "demo-node")"
PYTHON_DSN="$(ensure_dsn "demo-python")"

render_ns() {
  DEMO_NAMESPACE_PYTHON="${PYTHON_NAMESPACE}" \
  DEMO_NAMESPACE_NODE="${NODE_NAMESPACE}" \
    envsubst "\${DEMO_NAMESPACE_PYTHON} \${DEMO_NAMESPACE_NODE}" <"$1"
}
render_ns demo/demo-nodejs/namespace.yaml | kubectl apply -f -
render_ns demo/demo-python/namespace.yaml | kubectl apply -f -
kubectl -n "${NODE_NAMESPACE}" create secret generic sentry-dsn-node \
  --from-literal=dsn="${NODE_DSN}" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "${PYTHON_NAMESPACE}" create secret generic sentry-dsn-python \
  --from-literal=dsn="${PYTHON_DSN}" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "done:"
echo "  demo-node dsn: ${NODE_DSN}"
echo "  demo-python dsn: ${PYTHON_DSN}"
echo "for examples use:"
echo "  export SENTRY_PROJECT=native"
echo "  export SENTRY_PROJECT=sourcemap-upload"
