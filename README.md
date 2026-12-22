# itone-pipeline

Мультирепозиторий из 6 Java/Kotlin микросервисов: пайплайн обработки файлов обмена
и запросов баланса. Собирается и запускается через Docker Compose.

```
generator-mock-files → shared_exchange → publisher (PG + Oracle, WAIT)
→ app-adapter (Kafka gru.balance.request) → app-changer (процедура в БД клиента)
→ Kafka gru.balance.response → app-adapter (GRU_VISTA_TAB / GRU_REJECT_TAB)
```

## Модули

| Модуль | Стек | Роль |
|---|---|---|
| `app-adapter` | Spring Boot 3.3.5, Java 21 | Мост Kafka ↔ Oracle: запрос баланса, обновление `GRU_VISTA_TAB` |
| `app-changer` | Quarkus 3.26.4, Java 25 (native) | Ядро обработки: вызов `changer_data_account` |
| `app-dispatcher` | Kotlin, Spring Boot 4.0.10, Java 25 | Реестр счетов и выдача JDBC-маршрутов |
| `generator-mock-files` | gRPC 1.62.2 | Генерация mock-файлов, регистрация счетов |
| `publisher-change-food-card` | Spring Boot 3.3.5, Java 21 | Приём файлов, парсинг, запись в PG + Oracle |
| `sys-config-server` | Quarkus 4.0.1, Java 25 | Конфиг-сервер: Git + Vault + Jasypt |

Все модули подключены как **git submodules**.

## Требования

- Docker Desktop (Windows/macOS — backend WSL2/HyperKit) или Docker Engine + Compose v2
- **≥ 12 ГБ RAM для Docker**: native-сборка `app-changer` пиково потребляет ~9 ГБ.
  На дефолтных 8 ГБ возможен OOM на этапе `native-image`.
- ~15 ГБ свободного диска (образы, Gradle-кэш внутри build-стадий, тома БД)
- Доступ в интернет: базовые образы, Gradle-зависимости, а в рантайме
  `sys-config-server` клонирует публичный `github.com/IlyaGurenko/config-server.git`
- Свободные порты: `8080`, `8081`–`8086`, `8090`, `9090`, `9092`, `3000`, `9091`, `9308`,
  `3100`, `12345`, `3200`, `4317`, `4318`, `1521`, `5432`, `8200`

## Быстрый старт

```bash
git clone --recurse-submodules -b config-server-from-mentor \
    https://github.com/IlyaGurenko/itone-pipeline.git
cd itone-pipeline

# внешняя сеть, compose её не создаёт (external: true)
docker network create food_bridge

# опционально: свои пароли и токены
cp .env.example .env

docker compose -f docker-compose-config.yaml up -d --build
```

Если репозиторий уже склонирован без сабмодулей:

```bash
git submodule update --init --recursive
```

Первый запуск занимает ~10 минут: нативная сборка `app-changer` ≈ 6 мин,
затем инициализация Oracle XE и Vault (init + unseal + seed секретов).

## Что поднимается

| Сервис | Контейнер | Порты на хосте |
|---|---|---|
| vault | `vault` | 8200 |
| sys-config-server | `sys-config-server` | 8086 → 8080 |
| postgres | `postgres-db` | 5432 |
| oracle | `oracle-db` | 1521 |
| kafka | `kafka` | 9092 |
| app-dispatcher | `app-dispatcher-t` | 8085 |
| app-changer | `app-changer-t` | 8083 → 8080 |
| generator-mock-files | `generator-mock-files-t` | 8080 |
| publisher | `publisher-change-food-card-t` | 8082 → 8081, gRPC 9090 |
| app-adapter | `app-adapter-t` | 8084 → 8082 |

`vault-init` — одноразовый контейнер (`Exited (0)` после работы): инициализирует
Vault, распечатывает его, включает KV v2 и засеивает `secret/itone/*`. Запускается
при каждом `up`, потому что Vault всегда стартует запечатанным. Удалять его из
compose нельзя.

Остальные compose-файлы: `docker-compose.yaml` — то же без конфиг-сервера и Vault
(локальные конфиги), `docker-compose.core.yaml` — только инфраструктура + changer + adapter,
`docker-compose-metrics.yaml` — overlay метрик (см. ниже), не меняет поведение стека
без профиля `metrics`, `docker-compose-logs.yaml` — overlay логов Loki + Alloy
(профиль `logs`), `docker-compose-tracing.yaml` — overlay трейсинга Grafana Tempo
(профиль `tracing`).

## Проверка

```bash
docker compose -f docker-compose-config.yaml ps     # 9 сервисов Up, 5 healthy

curl http://localhost:8084/actuator/health          # {"status":"UP"}
curl http://localhost:8086/api/v1/config/app-changer/docker
curl http://localhost:8085/check-register/<uuid>    # 401 без Basic Auth — норма

docker exec kafka kafka-topics --bootstrap-server kafka:29092 --list
# __consumer_offsets, gru.balance.request, gru.balance.response
```

Проверить, что конфиг реально тянется из GitHub:

```bash
docker exec sys-config-server sh -c "git -C /tmp/config-repo log -1 --format='%H %s'"
curl -s https://api.github.com/repos/IlyaGurenko/config-server/commits/main   # тот же sha
curl -X POST http://localhost:8086/api/v1/config/refresh                      # синк сейчас
```

## Наблюдаемость (Prometheus + Grafana)

Метрики поднимаются отдельным overlay-файлом поверх любого основного compose:

```bash
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml \
  --profile metrics up -d --build
```

| Сервис | Контейнер | Порты на хосте |
|---|---|---|
| Prometheus | `prometheus` | 9091 → 9090 (`9090` занят gRPC publisher) |
| Grafana | `grafana` | 3000 |
| kafka-exporter | `kafka-exporter` | 9308 |

Без `--profile metrics` overlay не запускает ничего и не влияет на текущий стек.

Grafana: <http://localhost:3000>, логин `admin`, пароль — `GRAFANA_ADMIN_PASSWORD`
(по умолчанию `admin`). Через provisioning автоматически создаются:

- datasource `Prometheus` (uid `prometheus`);
- папка `itone` с дашбордами `itone-overview`, `itone-jvm`, `itone-pipeline` («где рвётся»);
- правила алертов `ServiceDown`, `HighHttpErrorRate`, `KafkaConsumerLagHigh`, `JvmHeapHigh`
  (состояние — в Grafana → Alerting; Alertmanager не используется).

Что и откуда скрейпится:

| Сервис | Endpoint |
|---|---|
| app-adapter | `app-adapter-t:8082/actuator/prometheus` |
| publisher | `publisher-change-food-card-t:8081/actuator/prometheus` |
| app-dispatcher | `app-dispatcher-t:8085/actuator/prometheus` |
| app-changer | `app-changer-t:8080/q/metrics` |
| sys-config-server | `sys-config-server:8080/q/metrics` |
| generator-mock-files | `generator-mock-files-t:8090/actuator/prometheus` (management-порт, бизнес-API остаётся на 8080) |
| kafka-exporter | `kafka-exporter:9308/metrics` |

Важно: если сервис не входит в выбранный compose, его таргет будет `DOWN` — это ожидаемо.
Наборы метрик появляются по мере внедрения по модулям, полный план — в `metrices.md`.

## Логи (Grafana Alloy + Grafana Loki)

Централизованные логи поднимаются отдельным overlay-файлом `docker-compose-logs.yaml`
(профиль `logs`) и подключаются поверх основного compose и метрик:

```bash
docker compose -f docker-compose-config.yaml \
  -f docker-compose-metrics.yaml -f docker-compose-logs.yaml \
  --profile metrics --profile logs up -d
```

| Сервис | Контейнер | Порты на хосте |
|---|---|---|
| Loki | `loki` | 3100 → 3100 |
| Alloy | `alloy` | 12345 (UI и self-metrics) |

Как работает:

- **Alloy** монтирует `/var/run/docker.sock` (read-only), находит контейнеры
  `itone-pipeline` (`app-adapter-t`, `app-changer-t`, `app-dispatcher-t`,
  `generator-mock-files-t`, `publisher-change-food-card-t`, `sys-config-server`,
  `postgres-db`, `oracle-db`, `kafka`, `vault`), читает их stdout/stderr и
  отправляет строки в Loki `http://loki:3100/loki/api/v1/push`;
- метки потока: `job="itone-docker"`, `container`, `service`, `compose_project`,
  `stream`, а также `level` (DEBUG/INFO/WARN/ERROR), извлечённый из форматов logback и Quarkus;
- **Loki** хранит данные в томе `loki_data`, retention 7 дней, схема TSDB v13;
- **Grafana** при провижининге получает datasource `Loki` (uid `loki`) и дашборд
  `itone-logs` (папка `itone`) с выбором контейнера.

Проверка:

```bash
curl -s http://localhost:3100/ready
curl -s http://localhost:3100/loki/api/v1/labels
# UI Alloy: http://localhost:12345
# Grafana → Explore → Loki или дашборд itone / itone-logs
```

Без `--profile logs` Loki и Alloy не запускаются; datasource Loki в Grafana
остаётся настроенным, но недоступным, пока не поднят контейнер `loki`.

## Трейсинг (Grafana Tempo)

Распределённый трейсинг поднимается отдельным overlay-файлом `docker-compose-tracing.yaml`
(профиль `tracing`) поверх основного compose и метрик (Grafana нужна для просмотра):

```bash
docker compose -f docker-compose-config.yaml \
  -f docker-compose-metrics.yaml -f docker-compose-tracing.yaml \
  --profile metrics --profile tracing up -d --build
```

Полный стенд с метриками, логами и трейсами:

```bash
docker compose -f docker-compose-config.yaml \
  -f docker-compose-metrics.yaml -f docker-compose-logs.yaml -f docker-compose-tracing.yaml \
  --profile metrics --profile logs --profile tracing up -d --build
```

| Сервис | Контейнер | Порты на хосте |
|---|---|---|
| Tempo | `tempo` | 3200 (HTTP API/UI), 4317 (OTLP gRPC), 4318 (OTLP HTTP) |

Как работает:

- **Tempo** `grafana/tempo:2.6.1` — single-binary, хранит трейсы локально в томе `tempo_data`,
  retention 72 часа; принимает OTLP по gRPC (`4317`) и HTTP (`4318`), конфиг —
  `observability/tempo/tempo.yml`;
- микросервисы отправляют трейсы по OTLP:
  - Spring Boot (`app-adapter`, `publisher`, `app-dispatcher`) — `micrometer-tracing-bridge-otel`
    + `opentelemetry-exporter-otlp` (HTTP OTLP `http://tempo:4318/v1/traces`);
  - Quarkus (`app-changer`, `sys-config-server`) — расширение `quarkus-opentelemetry`
    (OTLP gRPC `http://tempo:4317`);
  - `generator-mock-files` — OpenTelemetry SDK + OTLP gRPC exporter, server-спаны HTTP-запросов
    и клиентские спаны отправки файлов;
- **Grafana** при провижининге получает datasource `Tempo` (uid `tempo`) с включёнными
  node graph и связками traces → logs (Loki) / traces → metrics (Prometheus);
- сквозной трейс запроса баланса: `app-adapter` (`kafka send gru.balance.request`) →
  `app-changer` (`kafka consume gru.balance.request` → `changer process transaction` →
  `POST dispatcher` → `db procedure changer_data_account` →
  `kafka send gru.balance.response`) → `app-adapter` (`kafka consume gru.balance.response`).
  Контекст между воркерами `app-changer` хранится по id транзакции, в Kafka передаётся через
  заголовки (`traceparent`/`tracestate`), в gRPC generator → publisher — через metadata.

Проверка:

```bash
curl -s http://localhost:3200/ready
curl -s http://localhost:3200/api/status/buildinfo
# Grafana → Explore → Tempo, либо http://localhost:3200
```

Без `--profile tracing` контейнер `tempo` не запускается; при остановленном Tempo сервисы
продолжают работать, а экспорт трейсов просто не доставляется (отключается переменной
`OTEL_SDK_DISABLED=true` / `TRACING_ENABLED=false`). Точка приёма OTLP переопределяется
переменными `OTEL_EXPORTER_OTLP_ENDPOINT` (Quarkus/generator) и
`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` (Spring Boot).

## Конфигурация

Значения по умолчанию уже прописаны в compose, `.env` не обязателен.
Файл `.env` в git не попадает (см. `.env.example`):

| Переменная | По умолчанию |
|---|---|
| `POSTGRES_PASSWORD` | `root` |
| `ORACLE_PASSWORD` | `root` |
| `JASYPT_ENCRYPTOR_PASSWORD` | `change-me` |
| `VAULT_SERVICE_TOKEN` | `itone-local-root-token-0001` |
| `CONFIG_SERVER_GIT_REPO_URL` | `https://github.com/IlyaGurenko/config-server.git` |
| `CONFIG_SERVER_GIT_BRANCH` | `main` |
| `CONFIG_SERVER_SECRETS_VAULT_TRANSIT_KEY` | `itone-config` |

## Секреты: Vault и Jasypt

В Git-репозитории конфигов **не хранят реальные пароли** — только ссылки, которые
`sys-config-server` разворачивает при выдаче конфига:

```yaml
db:
  password: "vault:secret/data/itone/app-adapter#db_password"   # из Vault
kafka:
  ssl:
    truststore-password: "ENC(ZYbIf15/n8SHKkdd...)"              # Jasypt
app:
  timeout-ms: 5000                                              # открытое значение
```

Режим задаётся переменной `CONFIG_SERVER_SECRETS_MODE` (в compose — `all`):
`all` — Vault + Jasypt, `vault` — только Vault, `jasypt` — только Jasypt, `none` — отдавать сырые значения.
При `CONFIG_SERVER_SECRETS_STRICT=false` (по умолчанию) ошибка разворачивания не роняет
выдачу: вернётся сырое значение, а в `docker logs sys-config-server` будет
`Failed to resolve secret ...`. С `strict=true` такой запрос падает с 500.

Важно: приоритет в рантайме — **env из compose > sys-config-server > локальные `config/`**.
Если пароль уже задан переменной окружения контейнера, значение из Git/Vault не применится.

### Vault (KV v2)

Vault в compose инициализируется контейнером `vault-init`: KV v2 смонтирован в `secret/`,
заведён сервисный токен и засеяны секреты `secret/itone/{common,app-adapter,app-changer,app-dispatcher,publisher}`.

Записать или обновить секрет (токен = `VAULT_SERVICE_TOKEN` из `.env`):

```bash
docker exec -e VAULT_TOKEN=itone-local-root-token-0001 vault \
  vault kv put secret/itone/app-adapter db_password=s3cr3t
```

Проверить:

```bash
docker exec -e VAULT_TOKEN=itone-local-root-token-0001 vault \
  vault kv get secret/itone/app-adapter
```

Ссылка в конфиге указывает **API-путь KV v2** — с `data` в середине, плюс `#поле`:

```yaml
db:
  password: "vault:secret/data/itone/app-adapter#db_password"
```

Кавычки обязательны: `#` в YAML начинает комментарий. После изменения секрета
нужно сбросить кэш — либо `curl -X POST http://localhost:8086/api/v1/config/refresh`,
либо подождать ≤30 с (очередная синхронизация с Git чистит кэш секретов).

Сами сервисы читают конфиг только при старте, поэтому после обновления секрета
их нужно перезапустить, чтобы они получили новое значение:

```bash
docker compose -f docker-compose-config.yaml restart app-changer-t app-adapter-t
```

### Vault Transit (шифртекст в Git)

Альтернатива Jasypt: значение шифруется ключом, который живёт в Vault, а в Git
коммитится шифртекст. Транзитный движок включает `vault-init` (движок `transit/`,
ключ `itone-config`, AES-256-GCM), отдельно ничего настраивать не нужно.

Зашифровать значение:

```bash
curl -X POST -H "Content-Type: text/plain" \
     --data "s3cr3t" \
     http://localhost:8086/api/v1/config/encrypt/vault

# vault-transit:vault:v1:eyJhZGRyZXNzIjoi...
```

Результат вставляется в конфиг целиком:

```yaml
db:
  password: "vault-transit:vault:v1:eyJhZGRyZXNzIjoi..."
```

При выдаче конфига такие значения расшифровываются через
`POST /v1/transit/decrypt/itone-config`, кэшируются и сбрасываются при git-синхронизации
и `POST /refresh` — так же, как KV-значения.

Чем отличаются три способа:

| Формат | Где лежит секрет | Что попадает в Git |
|---|---|---|
| `vault:secret/data/...#field` | только в Vault (KV) | ссылка на путь |
| `vault-transit:vault:v1:...` | в Vault только ключ | шифртекст |
| `ENC(...)` | в мастер-пароле Jasypt | шифртекст |

Важно: для `vault-transit:` при выдаче конфига нужен доступный Vault (как и для `vault:`).
Если Vault недоступен, при `strict=false` вернётся сырая строка `vault-transit:...`
и в лог уйдёт предупреждение. Имя ключа переопределяется через
`CONFIG_SERVER_SECRETS_VAULT_TRANSIT_KEY`.

### Jasypt

Пароль шифруется самим конфиг-сервером — тем же мастер-паролем, которым потом расшифровывается
(`JASYPT_ENCRYPTOR_PASSWORD`, по умолчанию `change-me`):

```bash
curl -X POST -H "Content-Type: text/plain" \
     --data "s3cr3t" \
     http://localhost:8086/api/v1/config/encrypt

# ENC(ZYbIf15/n8SHKkddMp9UjoC7OUkuMpTIN6iKKhKFa39vOHOa2EVIbT5Lbie8dqR0)
```

Полученную строку целиком (вместе с `ENC(...)`) вставляют в конфиг:

```yaml
kafka:
  ssl:
    truststore-password: "ENC(ZYbIf15/n8SHKkddMp9UjoC7OUkuMpTIN6iKKhKFa39vOHOa2EVIbT5Lbie8dqR0)"
```

Параметры шифрования: `PBEWithHMACSHA512AndAES_256`, 1000 итераций, случайные соль и IV,
выход в base64. Поэтому один и тот же пароль каждый раз даёт **разный** `ENC(...)` — это нормально,
сравнивать значения между собой нельзя.

Нюансы:

- мастер-пароль должен совпадать у того, кто шифрует, и у того, кто расшифровывает;
  менять `JASYPT_ENCRYPTOR_PASSWORD` после появления `ENC(...)` в конфигах нельзя — старые значения перестанут читаться;
- если `JASYPT_ENCRYPTOR_PASSWORD` пуст, `POST /encrypt` вернёт 500, а `ENC(...)` в конфиге останется неразвёрнутым;
- Jasypt защищает только содержимое Git-репозитория конфигов, сам мастер-пароль должен лежать вне Git (`.env`, CI-секрет).

### Проверка, что секрет развернулся

```bash
curl -s http://localhost:8086/api/v1/config/app-changer/docker
```

В ответе не должно быть строк `vault:...` и `ENC(...)` — вместо них реальные значения.
Если значение осталось сырым, смотреть `docker logs sys-config-server` (сообщение
`Failed to resolve secret for property ...`), чаще всего это опечатка в пути/поле Vault.

## Остановка и очистка

```bash
docker compose -f docker-compose-config.yaml down          # остановить, данные сохранить
docker compose -f docker-compose-config.yaml down -v       # + удалить тома БД/Kafka/Vault
```

## Частые проблемы

**`network food_bridge declared as external, but could not be found`**
Создать сеть: `docker network create food_bridge`.

**Сборка падает: пустые каталоги модулей**
Не инициализированы сабмодули: `git submodule update --init --recursive`.

**`Conflict. The container name "/kafka" is already in use`**
Имя занято контейнером другого проекта. Освободить имя, не теряя данные:
`docker rename kafka kafka-old` (или удалить остановленный контейнер).

**`bind: address already in use`**
Занят один из портов из списка выше — остановить конфликтующий процесс/контейнер.

**Ошибка сборки native-image / контейнер убит с кодом 137**
Не хватает памяти Docker. Увеличить лимит до 12+ ГБ в настройках Docker Desktop.

**Vault запечатан, `sys-config-server` не поднимается**
Проверить `docker logs vault-init`; перезапустить: `docker compose -f docker-compose-config.yaml up -d vault-init`.

**`ORA-02261: such unique or primary key already exists` / Liquibase ждёт lock**
Признак того, что контейнер был убит посреди миграции (DDL в Oracle коммитится сразу,
запись в `DATABASECHANGELOG` — нет). Для локальной БД проще полный сброс:
`docker compose -f docker-compose-config.yaml down -v && ... up -d --build`.

## Документация

Подробности — в `.ai-notes/`: `architecture.md`, `infrastructure.md`, `data-model.md`,
`contracts.md`, `risks.md`, `services/<module>.md`.
