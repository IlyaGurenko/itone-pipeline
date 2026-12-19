#!/bin/sh
# Инициализация, распечатывание (unseal) и наполнение секретами HashiCorp Vault
# в файловом режиме. Скрипт идемпотентен: безопасно запускать при каждом старте.
set -eu

VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
export VAULT_ADDR

INIT_DIR="${VAULT_INIT_DIR:-/vault/init}"
SERVICE_TOKEN="${VAULT_SERVICE_TOKEN:-itone-local-root-token-0001}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-root}"
ORACLE_PASSWORD="${ORACLE_PASSWORD:-root}"
GENERATOR_DISPATCHER_PASSWORD="${GENERATOR_DISPATCHER_PASSWORD:-12345678}"

mkdir -p "$INIT_DIR"

echo "[vault-init] waiting for Vault at $VAULT_ADDR"
attempts=0
while :; do
  if vault status >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi
  # 0 — распечатан, 2 — запечатан, 1 — сервер недоступен.
  if [ "$rc" -ne 1 ]; then
    break
  fi
  attempts=$((attempts + 1))
  if [ "$attempts" -ge 60 ]; then
    echo "[vault-init] Vault is not reachable at $VAULT_ADDR" >&2
    exit 1
  fi
  sleep 2
done

if vault operator init -status >/dev/null 2>&1; then
  echo "[vault-init] Vault already initialized"
else
  echo "[vault-init] initializing Vault"
  vault operator init -key-shares=1 -key-threshold=1 -format=json > "$INIT_DIR/init.json"
  chmod 600 "$INIT_DIR/init.json" 2>/dev/null || true
fi

if [ ! -f "$INIT_DIR/init.json" ]; then
  echo "[vault-init] $INIT_DIR/init.json not found; cannot unseal Vault" >&2
  exit 1
fi

FLAT_JSON=$(tr -d '\n' < "$INIT_DIR/init.json")
# Vault печатает JSON с отступами, поэтому после удаления переводов строк
# между '[' и '"' остаются пробелы — допускаем любые пробельные символы.
UNSEAL_KEY=$(printf '%s' "$FLAT_JSON" | sed -n 's/.*"unseal_keys_b64":[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p')
INIT_ROOT_TOKEN=$(printf '%s' "$FLAT_JSON" | sed -n 's/.*"root_token":[[:space:]]*"\([^"]*\)".*/\1/p')

if [ -z "$UNSEAL_KEY" ]; then
  echo "[vault-init] cannot extract unseal key from init.json" >&2
  exit 1
fi

if vault status >/dev/null 2>&1; then
  echo "[vault-init] Vault is already unsealed"
else
  echo "[vault-init] unsealing Vault"
  vault operator unseal "$UNSEAL_KEY" >/dev/null
fi

ADMIN_TOKEN="${INIT_ROOT_TOKEN:-$SERVICE_TOKEN}"

# KV v2 монтируется в свежем файловом Vault только вручную.
if ! VAULT_TOKEN="$ADMIN_TOKEN" vault secrets list -format=json 2>/dev/null | grep -q '"secret/"'; then
  echo "[vault-init] enabling KV v2 at secret/"
  VAULT_TOKEN="$ADMIN_TOKEN" vault secrets enable -path=secret -version=2 kv >/dev/null
fi

# Vault Transit: ключ для шифрования значений, которые лежат в Git.
# Ссылка в конфиге: vault-transit:vault:v1:...
TRANSIT_KEY="${VAULT_TRANSIT_KEY:-itone-config}"
if ! VAULT_TOKEN="$ADMIN_TOKEN" vault secrets list -format=json 2>/dev/null | grep -q '"transit/"'; then
  echo "[vault-init] enabling transit engine"
  VAULT_TOKEN="$ADMIN_TOKEN" vault secrets enable transit >/dev/null
fi
if ! VAULT_TOKEN="$ADMIN_TOKEN" vault read "transit/keys/$TRANSIT_KEY" >/dev/null 2>&1; then
  echo "[vault-init] creating transit key $TRANSIT_KEY"
  VAULT_TOKEN="$ADMIN_TOKEN" vault write -f "transit/keys/$TRANSIT_KEY" type=aes256-gcm96 >/dev/null
fi

# Детерминированный токен для сервисов, чтобы VAULT_TOKEN=root в compose был рабочим.
if ! VAULT_TOKEN="$ADMIN_TOKEN" vault token lookup "$SERVICE_TOKEN" >/dev/null 2>&1; then
  echo "[vault-init] creating service token"
  VAULT_TOKEN="$ADMIN_TOKEN" vault token create -id="$SERVICE_TOKEN" -policy=root -orphan >/dev/null
fi

seed() {
  name="$1"
  shift
  VAULT_TOKEN="$SERVICE_TOKEN" vault kv put "secret/itone/$name" "$@" >/dev/null
  echo "[vault-init] seeded secret/itone/$name"
}

seed common postgres_password="$POSTGRES_PASSWORD" oracle_password="$ORACLE_PASSWORD"
seed app-adapter db_password="$POSTGRES_PASSWORD" oracle_password="$ORACLE_PASSWORD"
seed app-changer db_password="$POSTGRES_PASSWORD"
seed app-dispatcher db_password="$POSTGRES_PASSWORD"
seed generator-mock-files db_password="$ORACLE_PASSWORD" pg_password="$POSTGRES_PASSWORD" dispatcher_password="$GENERATOR_DISPATCHER_PASSWORD"
seed publisher postgres_password="$POSTGRES_PASSWORD" oracle_password="$ORACLE_PASSWORD"

echo "[vault-init] done"
