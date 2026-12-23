# itone-pipeline

Пайплайн обработки файлов обмена и запросов изменения баланса из 6 Java/Kotlin микросервисов.
Сервисы подключены как Git submodules и оркестрируются через Docker Compose.

## Архитектура

```text
app-generator (8080, metrics 8090)
  |-- файлы в shared_exchange / HTTP / gRPC --> app-publisher (8082->8081, gRPC 9090)
  |-- регистрация счетов (HTTP) --------------> app-dispatcher (8085)
                                                      ^
app-publisher -> Oracle (GRU_VISTA_TAB, WAIT)         | маршрутизация счетов
                      |                               |
                      v                               |
app-adapter (8084->8082) -- Kafka (gru.balance.request) --> app-changer (8083->8080)
       ^                                                          |
       |                                              вызов changer_data_account в БД
       +---------- Kafka (gru.balance.response) ------------------+
       |
       +--> Oracle (GRU_VISTA_TAB / GRU_REJECT_TAB)

sys-config-server (8086->8080) <-- Git (config-server) + Vault (8200) + Jasypt
```

## Сервисы

| Сервис | Контейнер | Стек | Порты на хосте | Назначение |
|---|---|---|---|---|
| `app-generator` | `app-generator-i` | Java 21, HttpServer, gRPC, Shadow JAR | `8080`, `8090` (метрики) | Генерация тестовых файлов, наполнение БД, регистрация счетов в `app-dispatcher` |
| `app-publisher` | `app-publisher-i` | Java 21, Spring Boot 3.3.5, gRPC | `8082 -> 8081`, `9090` (gRPC) | Приём файлов (директория, HTTP Multipart/Chunked, gRPC), валидация, запись в PostgreSQL и Oracle |
| `app-adapter` | `app-adapter-i` | Java 21, Spring Boot 3.3.5, MyBatis | `8084 -> 8082` | Чтение батчей из Oracle, отправка запросов в Kafka, приём ответов и обновление `GRU_VISTA_TAB` / `GRU_REJECT_TAB` |
| `app-changer` | `app-changer-i` | Java 25, Quarkus 3.26.4 (native) | `8083 -> 8080` | Обработка запросов из Kafka, маршрутизация через `app-dispatcher`, выполнение процедуры `changer_data_account` |
| `app-dispatcher` | `app-dispatcher-i` | Kotlin, Java 25, Spring Boot 4.0.10 | `8085` | Реестр счетов и выдача JDBC-параметров целевых баз данных |
| `sys-config-server` | `sys-config-server` | Java 25, Quarkus 4.0.1 | `8086 -> 8080` | Централизованная выдача YAML-конфигураций из Git с расшифровкой секретов Vault и Jasypt |

Инфраструктурные контейнеры:

| Компонент | Контейнер | Порты на хосте |
|---|---|---|
| PostgreSQL 16 | `postgres-db` | `5432` |
| Oracle XE 11 | `oracle-db` | `1521` |
| Apache Kafka (KRaft) | `kafka` | `9092` |
| HashiCorp Vault 1.15 | `vault` (`vault-init` — одноразовая инициализация) | `8200` |
| Prometheus | `prometheus` | `9091 -> 9090` |
| Grafana | `grafana` | `3000` |
| Kafka Exporter | `kafka-exporter` | `9308` |
| Grafana Loki | `loki` | `3100` |
| Grafana Alloy | `alloy` | `12345` |
| Grafana Tempo | `tempo` | `3200`, `4317` (OTLP gRPC), `4318` (OTLP HTTP) |

## Требования

- Docker Desktop (WSL2 на Windows) или Docker Engine + Compose v2
- От 10-12 ГБ RAM для Docker (нативная сборка `app-changer` требует ~8-9 ГБ пиковой памяти)
- Свободные порты: `1521`, `3000`, `3100`, `3200`, `4317`, `4318`, `5432`, `8080`, `8082`-`8086`, `8090`, `8200`, `9090`-`9092`, `9308`, `12345`

## Подготовка

```bash
git clone --recurse-submodules https://github.com/IlyaGurenko/itone-pipeline.git
cd itone-pipeline

# Внешняя сеть (compose её не создаёт)
docker network create food_bridge

# Опционально: переопределение паролей и параметров
cp .env.example .env
```

Если репозиторий уже клонирован без сабмодулей:

```bash
git submodule update --init --recursive
```

## Варианты запуска

### 1. Полный стенд (Vault + конфиг-сервер + все сервисы + метрики + логи + трейсинг)

```bash
docker compose \
  -f docker-compose-config.yaml \
  -f docker-compose-metrics.yaml \
  -f docker-compose-logs.yaml \
  -f docker-compose-tracing.yaml \
  --profile metrics --profile logs --profile tracing \
  up -d --build
```

### 2. Централизованная конфигурация (Vault + `sys-config-server` + все сервисы)

```bash
docker compose -f docker-compose-config.yaml up -d --build
```

### 3. Централизованная конфигурация + метрики (Prometheus + Grafana)

```bash
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml --profile metrics up -d --build
```

### 4. Облегчённый `core`-стенд (без Vault, шифрование Jasypt: инфра + `sys-config-server` + `app-changer` + `app-adapter`)

```bash
docker compose -f docker-compose.core.yaml --profile infra up -d --build
```

При необходимости добавить метрики: `-f docker-compose-metrics.yaml --profile metrics`.

### 5. Базовый стенд без Vault и `sys-config-server` (только локальные файлы `config/`)

```bash
docker compose -f docker-compose.yaml up -d --build
```

### 6. Только инфраструктура (для локального запуска сервисов из IDE)

```bash
docker compose -f docker-compose.yaml up -d postgres oracle kafka
```

### Полезные команды

```bash
# Остановка стека (данные в томах сохраняются)
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml -f docker-compose-logs.yaml -f docker-compose-tracing.yaml --profile metrics --profile logs --profile tracing down --remove-orphans

# Полная очистка вместе с томами БД, Kafka, Vault и наблюдаемости
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml -f docker-compose-logs.yaml -f docker-compose-tracing.yaml --profile metrics --profile logs --profile tracing down -v --remove-orphans

# Пересборка одного сервиса без перезапуска остальных
docker compose -f docker-compose-config.yaml up -d --build --no-deps app-dispatcher-i

# Обновление сабмодулей
git submodule foreach "git pull"
```

## Конфигурация и секреты

Приоритет применения настроек: `environment` в compose > `sys-config-server` > локальные файлы `config/<service>/`.

`sys-config-server` периодически (раз в 30 секунд) синхронизирует Git-репозиторий `IlyaGurenko/config-server` (ветка задаётся переменной `CONFIG_SERVER_GIT_BRANCH`, по умолчанию `main`) и разворачивает секреты трёх типов:

| Формат | Хранилище | Что лежит в Git |
|---|---|---|
| `vault:secret/data/itone/<service>#<field>` | HashiCorp Vault KV v2 | Ссылка на путь и поле |
| `vault-transit:vault:v1:...` | Ключ в Vault Transit (`itone-config`) | Шифртекст |
| `ENC(...)` | Мастер-пароль `JASYPT_ENCRYPTOR_PASSWORD` | Шифртекст |

Переменная `CONFIG_SERVER_SECRETS_MODE` задаёт режим: `all` (Vault + Jasypt), `vault`, `jasypt` или `none`.

Контейнер `vault-init` запускается при каждом `up` (идемпотентно): инициализирует и распечатывает Vault, включает KV v2 и Transit, создаёт сервисный токен и записывает секреты `secret/itone/{common,app-adapter,app-changer,app-dispatcher,app-generator,app-publisher}`.

Основные переменные окружения (значения по умолчанию в `.env.example`):

| Переменная | По умолчанию |
|---|---|
| `POSTGRES_PASSWORD` | `root` |
| `ORACLE_PASSWORD` | `root` |
| `GENERATOR_DISPATCHER_PASSWORD` | `12345678` |
| `JASYPT_ENCRYPTOR_PASSWORD` | `change-me` |
| `VAULT_SERVICE_TOKEN` | `itone-local-root-token-0001` |
| `CONFIG_SERVER_GIT_REPO_URL` | `https://github.com/IlyaGurenko/config-server.git` |
| `CONFIG_SERVER_GIT_BRANCH` | `main` |
| `CONFIG_SERVER_SECRETS_VAULT_TRANSIT_KEY` | `itone-config` |

## Наблюдаемость

### Метрики (Prometheus + Grafana + kafka-exporter)

Подключается через `-f docker-compose-metrics.yaml --profile metrics`.

- **Prometheus**: `http://localhost:9091` (скрейп каждые 15 секунд).
- **Grafana**: `http://localhost:3000` (`admin` / `admin` или `GRAFANA_ADMIN_PASSWORD`).
- Автоматический provisioning из `observability/grafana/`:
  - datasources: `Prometheus` (`prometheus`), `Loki` (`loki`), `Tempo` (`tempo`);
  - дашборды в папке `itone`: `itone-overview` (статусы, HTTP, Kafka, gRPC), `itone-jvm` (Heap, GC, CPU, потоки, HikariCP), `itone-pipeline` (бизнес-воронка, счётчики `itone_changer_outcomes_total` и `itone_config_requests_total`), `itone-logs`;
  - алерты: `ServiceDown`, `HighHttpErrorRate`, `KafkaConsumerLagHigh`, `JvmHeapHigh`.

Эндпоинты метрик:

| Сервис | Таргет Prometheus |
|---|---|
| `app-adapter` | `app-adapter-i:8082/actuator/prometheus` |
| `app-publisher` | `app-publisher-i:8081/actuator/prometheus` |
| `app-dispatcher` | `app-dispatcher-i:8085/actuator/prometheus` |
| `app-changer` | `app-changer-i:8080/q/metrics` |
| `sys-config-server` | `sys-config-server:8080/q/metrics` |
| `app-generator` | `app-generator-i:8090/actuator/prometheus` |
| `kafka-exporter` | `kafka-exporter:9308/metrics` |

### Логи (Grafana Alloy + Grafana Loki)

Подключается через `-f docker-compose-logs.yaml --profile logs`.

- **Alloy** (`http://localhost:12345`) читает `stdout`/`stderr` контейнеров пайплайна через `/var/run/docker.sock`, парсит уровень логирования (`level`) из единого формата логов и отправляет записи в **Loki** (`http://localhost:3100`, retention 7 дней).
- Единый формат логов во всех 6 сервисах: `yyyy-MM-dd HH:mm:ss.SSS [thread] LEVEL logger - message`.

### Трейсинг (Grafana Tempo)

Подключается через `-f docker-compose-tracing.yaml --profile tracing`.

- **Tempo** (`http://localhost:3200`) принимает OTLP-трейсы по gRPC (`4317`) и HTTP (`4318`), retention 72 часа.
- Spring Boot сервисы отправляют трейсы на `http://tempo:4318/v1/traces`, Quarkus и `app-generator` — на `http://tempo:4317`.

## Проверка работоспособности

```bash
# Статус контейнеров
docker compose -f docker-compose-config.yaml ps

# Health и конфиг-сервер
curl http://localhost:8084/actuator/health
curl http://localhost:8086/q/health/ready
curl http://localhost:8086/api/v1/config/app-changer/docker
curl http://localhost:8086/api/v1/config/app-generator/docker
curl http://localhost:8086/api/v1/config/app-publisher/docker

# Топики Kafka
docker exec kafka kafka-topics --bootstrap-server kafka:29092 --list

# Наблюдаемость
curl http://localhost:9091/-/ready
curl http://localhost:3100/ready
curl http://localhost:3200/ready
```

## Диагностика частых проблем

- **`network food_bridge declared as external, but could not be found`**: создать сеть `docker network create food_bridge`.
- **Пустые папки сервисов при сборке**: выполнить `git submodule update --init --recursive`.
- **Падение native-сборки `app-changer` с кодом `137`**: не хватает RAM в Docker/WSL2, увеличить лимит до 10-12 ГБ.
- **Vault запечатан при перезапуске**: запустить `docker compose -f docker-compose-config.yaml up -d vault-init`.
- **Обновление секретов в Vault не применилось**: сбросить кэш конфиг-сервера `curl -X POST http://localhost:8086/api/v1/config/refresh` и перезапустить нужные сервисы.
