#!/usr/bin/env bash
# Run from an extracted source package, separate from /opt/mantra.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(pwd -P)" == /opt/mantra || "$(pwd -P)" == /opt/mantra/* ]]; then
    echo 'Run validation from an isolated source directory.' >&2
    exit 1
fi
scratch=$(mktemp -d /tmp/mantra-validate-XXXXXXXX)
env_file="$scratch/validation.env"
project="mantra-validation-$(basename "$scratch" | tr '[:upper:]' '[:lower:]')"
compose() { docker compose -p "$project" --env-file "$env_file" "$@"; }
cleanup() {
    if [ -f "$env_file" ]; then
        compose down --volumes --remove-orphans || true
    fi
    rm -f "$env_file" "$scratch/platform-backup.sql"
    rmdir "$scratch"
}
trap cleanup EXIT
python3 - "$env_file" "$project" "${MANTRA_VALIDATION_REUSE_IMAGES:-0}" <<'PY'
from pathlib import Path
import secrets
import subprocess
import sys
web_password = secrets.token_hex(24)
password_hash = subprocess.run(
    ['docker', 'run', '--rm', 'caddy:2.11.7-alpine', 'caddy', 'hash-password', '--plaintext', web_password],
    check=True, capture_output=True, text=True,
).stdout.strip()
values = {
    'IKI_API_KEY': secrets.token_hex(32),
    'POSTGRES_PASSWORD': secrets.token_hex(24),
    'GRAFANA_ADMIN_PASSWORD': secrets.token_hex(24),
    'IKI_S3_BUCKET': 'mantra-platform-validation',
    'IKI_STORAGE_BACKEND': 'local',
    'MANTRA_BIND_ADDRESS': '127.0.0.1',
    'MANTRA_HTTP_PORT': '18080',
    'MANTRA_HTTPS_PORT': '18443',
    'MANTRA_PROMETHEUS_PORT': '19090',
    'MANTRA_GRAFANA_PORT': '13000',
    'MANTRA_ALERTMANAGER_PORT': '19093',
    'MANTRA_SITE_ADDRESS': ':80',
    'MANTRA_ACME_EMAIL': 'operator@example.com',
    'MANTRA_BACKEND_IMAGE': 'mantra-backend:platform-validation' if sys.argv[3] == '1' else f'mantra-backend:{sys.argv[2]}',
    'MANTRA_WEB_USER': 'mantra',
    'MANTRA_WEB_PASSWORD': web_password,
    'MANTRA_WEB_PASSWORD_HASH': password_hash,
}
path = Path(sys.argv[1])
path.touch(mode=0o600, exist_ok=False)
path.write_text(''.join(f"{key}='{value}'\n" for key, value in values.items()))
PY
compose config --quiet
if [ "${MANTRA_VALIDATION_REUSE_IMAGES:-0}" = 1 ]; then
    # Only for rerunning checks against images already built from this checkout.
    docker image inspect mantra-backend:platform-validation mantra-platform-verify-frontend >/dev/null
    docker image tag mantra-platform-verify-frontend "$project-frontend"
else
    compose build backend frontend
fi
compose run --rm --no-deps -e IKI_ENVIRONMENT=test -e IKI_REQUIRE_API_KEY=false -e IKI_REPOSITORY_BACKEND=memory -e IKI_REDIS_URL= -e IKI_STORAGE_BACKEND=local -e IKI_LOCAL_STORAGE_PATH=/tmp/test-storage -v "$PWD/tests:/tests:ro" backend python -m pytest /tests -q -p no:cacheprovider
compose run --rm --no-deps --entrypoint promtool prometheus check config /etc/prometheus/prometheus.yml
compose run --rm --no-deps --entrypoint amtool alertmanager check-config /etc/alertmanager/alertmanager.yml
compose run --rm --no-deps --entrypoint caddy gateway validate --config /etc/caddy/Caddyfile
compose up -d --wait db redis
compose run --rm --no-deps backend alembic upgrade head
compose up -d --no-build
for attempt in {1..30}; do
    if curl --fail --silent http://127.0.0.1:18080/ready >/dev/null; then break; fi
    sleep 2
done
curl --fail --silent http://127.0.0.1:18080/ready
python3 - "$env_file" "$project" <<'PY'
from pathlib import Path
from urllib.request import Request, urlopen
from urllib.error import HTTPError
import json
import base64
import subprocess
import sys
import time
from uuid import uuid4

env_file, project = sys.argv[1:]
env = dict(line.split('=', 1) for line in Path(env_file).read_text().splitlines())
env = {key: value.strip("'") for key, value in env.items()}
base = 'http://127.0.0.1:18080'
authorization = 'Basic ' + base64.b64encode((env['MANTRA_WEB_USER'] + ':' + env['MANTRA_WEB_PASSWORD']).encode()).decode()
for route in ['/', '/client-side-route', '/api/health']:
    assert urlopen(Request(base + route, headers={'Authorization': authorization})).status == 200, route
try:
    urlopen(base + '/api/documents')
    raise AssertionError('Unauthenticated API request succeeded')
except HTTPError as exc:
    assert exc.code == 401, exc.code
for route in ['/docs', '/openapi.json', '/redoc']:
    try:
        urlopen(base + route)
        raise AssertionError(f'Unauthenticated documentation request succeeded: {route}')
    except HTTPError as exc:
        assert exc.code == 401, (route, exc.code)
    response = urlopen(Request(base + route, headers={'Authorization': authorization}))
    if route == '/openapi.json':
        assert '/api/copilot/ask' in json.load(response)['paths']
    else:
        assert b'Industrial Knowledge Intelligence API' in response.read(), route
print('Swagger, OpenAPI and ReDoc are authenticated and routed to FastAPI')
request = Request(base + '/api/documents', headers={'Authorization': authorization})
assert isinstance(json.load(urlopen(request)), list)
print('Gateway, SPA routing, authenticated API and unauthorized rejection passed')

def request(path, data=None, content_type='application/json'):
    headers = {'Authorization': authorization, 'Content-Type': content_type}
    with urlopen(Request(base + path, data=data, headers=headers), timeout=15) as response:
        return response.read()

payload = b'Pump P-205B exhibited bearing wear and vibration. Maintenance replaced the bearing and inspected lubrication.'
boundary = uuid4().hex
multipart = (
    f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="release-check.txt"\r\n'
    'Content-Type: text/plain\r\n\r\n'
).encode() + payload + f'\r\n--{boundary}--\r\n'.encode()
document = json.loads(request('/api/documents/upload', multipart, f'multipart/form-data; boundary={boundary}'))
doc_id = document['id']
assert document['status'] == 'indexed'
subprocess.run(['docker', 'compose', '-p', project, '--env-file', env_file,
                'up', '-d', '--no-deps', '--no-build', '--force-recreate', 'backend'], check=True)
for attempt in range(30):
    try:
        assert json.loads(request('/ready'))['status'] == 'ready'
        break
    except (OSError, AssertionError):
        if attempt == 29:
            raise
        time.sleep(2)
assert request(f'/api/documents/{doc_id}/raw') == payload
answer = json.loads(request('/api/copilot/ask', json.dumps({'question': 'What repair did pump P-205B need?'}).encode()))
assert any(item['document_id'] == doc_id for item in answer['citations'])
print('Synthetic document bytes and citations survived backend container recreation')

# The gateway must replace client-supplied forwarding headers, so rotating
# spoofed X-Forwarded-For addresses cannot evade the configured per-client limit.
limited = False
for index in range(125):
    try:
        urlopen(Request(base + '/api/documents', headers={'Authorization': authorization, 'X-Forwarded-For': f'192.0.2.{index + 1}'}))
    except HTTPError as exc:
        assert exc.code == 429, exc.code
        assert exc.headers['Retry-After'] == '60'
        limited = True
        break
assert limited, 'Proxy-backed application rate limit was bypassed'
print('Rate limit enforced through the real gateway despite spoofed forwarding headers')
PY
compose exec -T db psql -v ON_ERROR_STOP=1 -U mantra_user -d mantra_db -Atc "SELECT extversion FROM pg_extension WHERE extname='vector';"
compose exec -T redis redis-cli ping
compose stop redis
test "$(curl --silent -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/ready)" = 503
compose start redis
compose stop db
test "$(curl --silent -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/ready)" = 503
compose start db
for attempt in {1..20}; do
    if curl --fail --silent http://127.0.0.1:18080/ready >/dev/null; then break; fi
    sleep 2
done
curl --fail --silent http://127.0.0.1:18080/ready
compose exec -T db pg_dump -U mantra_user mantra_db > "$scratch/platform-backup.sql"
compose exec -T db createdb -U mantra_user mantra_restore_test
compose exec -T db psql -v ON_ERROR_STOP=1 -U mantra_user -d mantra_restore_test < "$scratch/platform-backup.sql" >/dev/null
test "$(compose exec -T db psql -U mantra_user -d mantra_restore_test -Atc "SELECT count(*) FROM documents WHERE filename = 'release-check.txt'")" = 1
rm -f "$scratch/platform-backup.sql"
compose exec -T db dropdb -U mantra_user mantra_restore_test
for attempt in {1..20}; do
    targets=$(compose exec -T prometheus wget -qO- http://localhost:9090/api/v1/targets)
    if printf '%s' "$targets" | python3 -c 'import json,sys; data=json.load(sys.stdin); sys.exit(0 if len(data["data"]["activeTargets"]) == 2 and all(t["health"] == "up" for t in data["data"]["activeTargets"]) else 1)'; then break; fi
    sleep 2
done
printf '%s' "$targets" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert all(t["health"] == "up" for t in data["data"]["activeTargets"]); print("Prometheus scrape targets UP")'
compose ps --format json | python3 -c 'import json,sys; rows=[json.loads(line) for line in sys.stdin if line.strip()]; assert len(rows)==8; assert all(row["State"] == "running" for row in rows); assert all(not p.get("PublishedPort",0) or p.get("URL") == "127.0.0.1" for row in rows if row["Service"] != "gateway" for p in (row.get("Publishers") or [])); print("All eight services running; monitoring ports are loopback-only")'
echo 'Container validation, dependency failure probes and database restore passed.'
