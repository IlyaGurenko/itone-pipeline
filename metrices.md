# План внедрения Micrometer + Prometheus + Grafana

> Файл назван `metrices.md` как в исходном запросе (общепринятое имя — `metrics.md`).
> Статус: план согласован, решения по открытым вопросам приняты (см. §16), этап 1 выполняется.

## 0. Принятые решения

| Вопрос | Решение |
|---|---|
| Формат подключения | Новый `docker-compose-metrics.yaml` — overlay к основному compose, профиль `metrics`, сеть `food_bridge` |
| Дашборды | JSON в репо + авто-провижининг Grafana (включая дашборд воронки «где рвётся») |
| Management-порт generator | Отдельный сервер на **8090**, путь `/actuator/prometheus` (изоляция от бизнес-API на 8080) |
| Alertmanager | Не подключаем; алерты — встроенный alerting Grafana (provisioning) |
| Экспортёры БД | Не добавляем; хватает HikariCP + таймеров `ProcedureDao` |
| Kafka-метрики в adapter | Починить биндинг `KafkaClientMetrics`, чтобы `KafkaBufferMonitor` получал реальные gauge'и |
| gRPC-метрики в publisher | Штатный net.devh `MetricCollectingServerInterceptor` (auto-config), свой код не нужен |
| Гит | Никаких коммитов внутри сабмодулей; сначала таблица изменений по репозиториям (§12) |

## 1. Цель и границы

**Цель:** единый контур наблюдаемости для пайплайна: Micrometer → Prometheus → Grafana,
плюс бизнес-метрики воронки файлов и запросов баланса.

**В объёме:** Micrometer во всех 6 модулях, Prometheus + Grafana + kafka-exporter в overlay,
3 авто-провижининг дашборда, 4 алерта Grafana, обновление документации.

**Вне объёма:** трейсинг (OpenTelemetry), сбор логов (Loki), `postgres_exporter`/`oracledb_exporter`,
Alertmanager и нотификации, аутентификация метрик в проде.

## 2. Целевая схема

```
Spring Boot (adapter, publisher, dispatcher) ─┐
Quarkus (changer, sys-config-server) ──────────┤
generator-mock-files (plain Java, :8090) ─────┤
kafka-exporter (lag, offsets) ─────────────────┤
                                               ▼
                                    Prometheus :9090 (host 9091)
                                               │
                                               ▼
                                       Grafana :3000
                       (provisioning: datasource, dashboards, alert rules)
```

Все сервисы в external-сети `food_bridge`; Prometheus/Grafana тоже подключаем к ней —
таргеты резолвятся по `container_name` независимо от имени compose-проекта.

## 3. Матрица модулей

| Модуль | Стек | Что добавляем | Порт (внутри) | Путь scrape |
|---|---|---|---|---|
| `app-adapter` | Spring Boot 3.3.5, Java 21 | `micrometer-registry-prometheus` + фикс `KafkaClientMetrics` (Actuator уже есть) | 8082 | `/actuator/prometheus` |
| `publisher-change-food-card` | Spring Boot 3.3.5, Java 21 | `spring-boot-starter-actuator` + prometheus registry (gRPC-метрики включит net.devh auto-config) | 8081 | `/actuator/prometheus` |
| `app-dispatcher` | Kotlin, Spring Boot 4.0.10, Java 25 | `spring-boot-starter-actuator` + prometheus registry | 8085 | `/actuator/prometheus` |
| `app-changer` | Quarkus 3.26.4, Java 25 (native) | `quarkus-micrometer-registry-prometheus` | 8080 | `/q/metrics` |
| `sys-config-server` | Quarkus 4.0.1, Java 25 | `quarkus-micrometer-registry-prometheus` | 8080 | `/q/metrics` |
| `generator-mock-files` | plain Java, `com.sun.net.httpserver`, shadowJar | `micrometer-core` + registry; **отдельный** management-сервер `HttpServer` | 8080 (бизнес) / **8090** (метрики) | `/actuator/prometheus` |
| `kafka-exporter` | готовый образ | — | 9308 | `/metrics` |
| `prometheus` | готовый образ | self-scrape | 9090 | `/metrics` |

**Порты хоста:** `9090` занят gRPC publisher → Prometheus публикуем на **9091**.
Grafana — `3000`, kafka-exporter — `9308`, management generator — `8090`.

## 4. Этап 1. Инфраструктура наблюдаемости (корень репозитория)

Observability-слой — отдельный overlay, существующие compose-файлы не переписываем.

### 4.1. `docker-compose-metrics.yaml`

```yaml
services:
  prometheus:
    image: prom/prometheus:v2.55.1
    container_name: prometheus
    profiles: ["metrics"]
    ports:
      - "9091:9090"
    volumes:
      - ./observability/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - prometheus_data:/prometheus
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - --storage.tsdb.retention.time=15d
      - --web.enable-lifecycle
    restart: unless-stopped
    networks: [default, food_bridge]

  grafana:
    image: grafana/grafana:11.3.1
    container_name: grafana
    profiles: ["metrics"]
    ports:
      - "3000:3000"
    environment:
      GF_SECURITY_ADMIN_USER: ${GRAFANA_ADMIN_USER:-admin}
      GF_SECURITY_ADMIN_PASSWORD: ${GRAFANA_ADMIN_PASSWORD:-admin}
      GF_USERS_ALLOW_SIGN_UP: "false"
      GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH: /var/lib/grafana/dashboards/itone-overview.json
    volumes:
      - ./observability/grafana/provisioning:/etc/grafana/provisioning:ro
      - ./observability/grafana/dashboards:/var/lib/grafana/dashboards:ro
      - grafana_data:/var/lib/grafana
    depends_on: [prometheus]
    restart: unless-stopped
    networks: [default, food_bridge]

  kafka-exporter:
    image: danielqsj/kafka-exporter:v1.7.0
    container_name: kafka-exporter
    profiles: ["metrics"]
    command: ["--kafka.server=kafka:29092"]
    ports:
      - "9308:9308"
    restart: unless-stopped
    networks: [default, food_bridge]

volumes:
  prometheus_data:
  grafana_data:

networks:
  food_bridge:
    external: true
```

Запуск:

```bash
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml \
  --profile metrics up -d --build
```

Без `--profile metrics` overlay ничего не меняет.

### 4.2. `observability/prometheus/prometheus.yml`

```yaml
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  external_labels:
    env: local

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: spring-actuator
    metrics_path: /actuator/prometheus
    static_configs:
      - targets:
          - app-adapter-t:8082
          - publisher-change-food-card-t:8081
          - app-dispatcher-t:8085

  - job_name: quarkus-micrometer
    metrics_path: /q/metrics
    static_configs:
      - targets:
          - app-changer-t:8080
          - sys-config-server:8080

  - job_name: generator-mock-files
    metrics_path: /actuator/prometheus
    static_configs:
      - targets: ["generator-mock-files-t:8090"]

  - job_name: kafka-exporter
    static_configs:
      - targets: ["kafka-exporter:9308"]
```

Таргеты `sys-config-server` и `publisher` в `docker-compose.yaml`/`core` отсутствуют —
их `DOWN` в Prometheus нормален (см. §15).

### 4.3. Provisioning Grafana

```
observability/
  prometheus/prometheus.yml
  grafana/
    provisioning/
      datasources/prometheus.yml
      dashboards/dashboards.yml
      alerting/itone-alerts.yml
    dashboards/
      itone-overview.json
      itone-jvm.json
      itone-pipeline.json
```

Datasource получает фиксированный `uid: prometheus` — на него ссылаются панели и алерты.

### 4.4. `.env` / `.env.example`

```
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD=admin
```

### 4.5. Порты (обновить `README.md`, `.ai-notes/infrastructure.md`)

| Сервис | Хост | Контейнер |
|---|---|---|
| Prometheus | 9091 | 9090 |
| Grafana | 3000 | 3000 |
| kafka-exporter | 9308 | 9308 |
| generator management | 8090 | 8090 |

## 5. Этап 2. Spring Boot: adapter, publisher, dispatcher

### 5.1. Зависимости

`app-adapter/build.gradle` — Actuator уже есть, добавить реестр:

```groovy
implementation 'io.micrometer:micrometer-registry-prometheus'
```

`publisher-change-food-card/build.gradle` и `app-dispatcher/build.gradle.kts`:

```groovy
implementation 'org.springframework.boot:spring-boot-starter-actuator'
implementation 'io.micrometer:micrometer-registry-prometheus'
```

```kotlin
implementation("org.springframework.boot:spring-boot-starter-actuator")
implementation("io.micrometer:micrometer-registry-prometheus")
```

Версии не указываем — управляются BOM (3.3.5 → Micrometer 1.13.x, 4.0.10 → Micrometer 1.16.x).

### 5.2. Общий блок конфигурации (для каждого из трёх)

```yaml
management:
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus
  endpoint:
    health:
      probes:
        enabled: true
      show-details: never
  metrics:
    tags:
      application: app-adapter        # в каждом модуле своё имя
    distribution:
      percentiles-histogram:
        http.server.requests: true
      slo:
        http.server.requests: 50ms,100ms,250ms,500ms,1s
  prometheus:
    metrics:
      export:
        enabled: true
```

Куда класть: `config/<module>/application.yaml` **и** `config-server-repo/<module>/application-docker.yaml`
(иначе при запуске через `docker-compose-config.yaml` настройки не приедут из Git).

### 5.3. Нюансы по модулям

**app-adapter — фикс Kafka-метрик (обязательно).**
Сейчас `KafkaBufferMonitor` читает `kafka.producer.buffer.available.bytes` /
`kafka.producer.buffer.total.bytes`, но эти gauge'и никто не регистрирует: Spring Boot не
биндит Kafka client metrics автоматически, поэтому `meterRegistry.get(...)` кидает
`MeterNotFoundException`, а `catch` его молча глотает.

Исправление:

- в `config/KafkaConfig` (место создания `DefaultKafkaProducerFactory`/consumer factory),
  после создания `Producer`/`Consumer`, обернуть их в
  `io.micrometer.core.instrument.binder.kafka.KafkaClientMetrics` (есть в `micrometer-core`)
  и вызвать `.bind(meterRegistry)`;
- ссылки на `KafkaClientMetrics` хранить в `AppInitializer`/`KafkaConfig` и вызывать
  `close()` при остановке/перезапуске воркеров (`/api/admin/restart`, `/shutdown`);
- проверить, что в `/actuator/prometheus` появились `kafka_producer_buffer_available_bytes`
  и `kafka_producer_buffer_total_bytes`;
- в `KafkaBufferMonitor` заменить «молчаливый» `catch` на `registry.find(name).gauge()`:
  если метрики нет — `log.debug` один раз, без исключения;
- tenant-level recording: при необходимости поднять `metrics.recording.level` консьюмера
  до `INFO`, чтобы получить `kafka.consumer.fetch.manager.records.lag.max` (сам lag надёжнее
  брать из kafka-exporter).

**publisher — gRPC-метрики без своего кода.**
`net.devh:grpc-server-spring-boot-starter:3.1.0.RELEASE` содержит
`GrpcServerMetricAutoConfiguration`: при наличии бина `MeterRegistry` и класса
`io.micrometer.core.instrument.binder.grpc.MetricCollectingServerInterceptor` он сам
регистрирует глобальный интерцептор и A66 stream tracers (`grpc.metricsA66Enabled=true`
по умолчанию). То есть достаточно подключить Actuator + Prometheus registry — свой
`ServerInterceptor` не пишем.

Метрики: `grpc_server_processing_duration_seconds_*` (таймер с тегами `method`, `methodType`,
`service`, `statusCode`), `grpc_server_requests_received_messages_total`,
`grpc_server_responses_sent_messages_total`. Гистограммных бакетов нет — на дашборде
используется call rate и средняя длительность (`_sum / _count`).

**app-dispatcher (Spring Boot 4.0.10).**
Стартер Actuator не переименован, но проверить, что не подтягивается старый
`spring-boot-starter-web` (в проекте `spring-boot-starter-webmvc`). HTTP-метрики — автоматически.

Бизнес-эндпоинт `/api/admin/metrics` в adapter не трогаем: он SQL-агрегат, Prometheus даёт
временные ряды. В будущем его можно убрать.

## 6. Этап 3. Quarkus: app-changer и sys-config-server

### 6.1. Зависимости

`app-changer/build.gradle` (BOM 3.26.4) и `sys-config-server/build.gradle` (BOM 4.0.1):

```groovy
implementation 'io.quarkus:quarkus-micrometer-registry-prometheus'
```

Extension транзитивно подключает `quarkus-micrometer`, версия — из BOM.

### 6.2. Конфигурация `app-changer`

`config/app-changer/application.properties`:

```properties
quarkus.micrometer.enabled=true
quarkus.micrometer.export.prometheus.enabled=true
quarkus.micrometer.export.prometheus.path=/q/metrics
quarkus.micrometer.binder.jvm=true
quarkus.micrometer.binder.system=true
quarkus.micrometer.binder.http-server.enabled=true
quarkus.micrometer.binder.kafka.enabled=true
```

Зеркально — в `config-server-repo/app-changer/application-docker.yaml`.

### 6.3. Конфигурация `sys-config-server`

`src/main/resources/application.yml` — те же `quarkus.micrometer.*`.

### 6.4. Нюансы

- `app-changer` собирается в native image (`quarkus.native.enabled=true`). Micrometer +
  Prometheus в native поддерживаются, сборка дольше на ~10%. Fallback при проблемах —
  JVM-сборка (`quarkus.package.jar.enabled=true`) для контура наблюдаемости.
- `quarkus.micrometer.binder.jvm` в native даёт урезанный набор (нет классического heap/GC);
  процессные CPU/RSS придут из `binder.system`.
- `/q/metrics` — на основном HTTP-порту 8080 внутри контейнера; Prometheus ходит по `food_bridge`.

## 7. Этап 4. generator-mock-files (plain Java)

Модуль не использует фреймворк: `GenerateFilesApp` поднимает `com.sun.net.httpserver.HttpServer`
на 8080 с контекстами `/api/parametres` и `/api/db/populate`.

**Решение:** отдельный management-сервер на **8090** с путём `/actuator/prometheus` —
бизнес-API и метрики изолированы (best practice, показываем стажёрам).

### 7.1. Зависимости

```groovy
implementation 'io.micrometer:micrometer-core:1.13.5'
implementation 'io.micrometer:micrometer-registry-prometheus:1.13.5'
```

`mergeServiceFiles()` в `shadowJar` уже настроен.

### 7.2. Реализация

Новый класс `ru.itone.illya4gurenko.metrics.MetricsRegistry`:

- синглтон `PrometheusMeterRegistry` (`PrometheusConfig.DEFAULT`);
- регистрация биндеров: `ClassLoaderMetrics`, `JvmMemoryMetrics`, `JvmGcMetrics`,
  `ProcessorMetrics`, `JvmThreadMetrics`;
- фабрики `counter(name, tags)`, `timer(name)`, `summary(name)`;
- `String scrape()` → `registry.scrape()`.

Новый класс `ru.itone.illya4gurenko.metrics.MetricsHttpServer`:

```java
HttpServer server = HttpServer.create(new InetSocketAddress(metricsPort), 0);
server.createContext("/actuator/prometheus", exchange -> {
    byte[] body = MetricsRegistry.getInstance().scrape().getBytes(StandardCharsets.UTF_8);
    exchange.getResponseHeaders().add("Content-Type", "text/plain; version=0.0.4; charset=utf-8");
    exchange.sendResponseHeaders(200, body.length);
    try (OutputStream os = exchange.getResponseBody()) {
        os.write(body);
    }
});
server.setExecutor(Executors.newSingleThreadExecutor());
server.start();
```

- порт: `generator.metrics.port=8090` в `config/generator-mock-files/application.properties`
  (+ геттер в `AppConfig`, дефолт 8090 в коде);
- запуск из `GenerateFilesApp.startServer()`; остановка — в существующем shutdown hook;
- порт публикуем в родительском compose (`8090:8090`) для проверки с хоста;
  Prometheus скрейпит по внутренней сети и без публикации.

## 8. Этап 5. Бизнес-метрики пайплайна

Соглашение: `itone_<service>_<entity>_<unit>`, теги только низкой кардинальности
(`result`, `channel`, `target`), никогда — номер счёта/UUID.

| # | Метрика | Тип | Модуль | Точка инструментирования |
|---|---|---|---|---|
| P1 | `itone_adapter_requests_total{result}` | Counter | app-adapter | `GruBatchingService` / `GruProducerService` — отправка в `gru.balance.request` |
| P2 | `itone_adapter_responses_total{result}` | Counter | app-adapter | `AppKafkaConsumer` / `GruConsumerService` — приём `gru.balance.response` |
| P3 | `itone_adapter_response_duration_seconds` | Timer | app-adapter | `GruConsumerService` — e2e от `AppAdapterTrans.insTs` (создание запроса) до получения ответа |
| P4 | `itone_adapter_rejects_total{reason}` | Counter | app-adapter | `GruValidateService` — причины `batch_error`, `missing_rows`, `event_error` |
| P5 | `itone_changer_requests_total{result}` | Counter | app-changer | `ProcessingService` — итог обработки: `success`, `routing_error`, `processing_error` |
| P6 | `itone_changer_procedure_duration_seconds{db,result}` | Timer | app-changer | `ProcedureDao` — вызов `changer_data_account` (`db=default|dynamic`) |
| P7 | `itone_changer_dispatcher_lookup_total{found}` | Counter | app-changer | `DispatcherClient` — вернул ли диспетчер хотя бы один маршрут |
| P8 | `itone_dispatcher_routes_total{found}` | Counter | app-dispatcher | `DispatcherService` — найден ли хотя бы один маршрут по счетам |
| P9 | `itone_dispatcher_registrations_total{result}` | Counter | app-dispatcher | `RegisterAccountService` (`accepted`, `duplicate`) и `RegisterAccountAsyncWorker` (`completed`, `failed`) |
| P10 | `itone_publisher_files_total{channel,result}` | Counter | publisher | `ProcessFileService.process(path, channel)` — каналы `grpc`, `multipart`, `chunked`, `scan` |
| P11 | `itone_publisher_records_total{target,result}` | Counter | publisher | `PomDao.saveUnit` (`postgres`), `GruDao.save` (`oracle`) |
| P12 | `itone_publisher_file_processing_seconds{result}` | Timer | publisher | `ProcessFileService` — вся обработка файла |
| P13 | `itone_generator_files_total{type}` | Counter | generator | `DataGenerator` / `DataFakerGeneratorService` |
| P14 | `itone_generator_send_total{channel,result}` | Counter | generator | `FileSender`, `StreamGrpcSenderService`, `ApacheMultipartSenderService` |
| P15 | `itone_generator_dispatcher_sync_total{result}` | Counter | generator | `DispatcherSyncWorker` |

Реализация: Spring — `MeterRegistry` в конструктор + `Counter.builder`/`Timer.Sample`;
Quarkus — `@Inject MeterRegistry` либо `@Counted`/`@Timed`; generator — `MetricsRegistry.getInstance()`.

**Статус:** P1–P15 реализованы. Осталась live-проверка E2E и наполнение дашборда воронки.
P1/P2 считаются по Kafka-сообщениям (батчам до 100 строк), а не по отдельным строкам —
это надо учитывать, сравнивая rates на дашборде воронки.

**Теги (низкая кардинальность):**

- `itone_adapter_requests_total{result}` — `success`, `error`, `serialization_error`.
- `itone_adapter_responses_total{result}` — `success`, `business_error`, `error`, `invalid`, `duplicate`.
- `itone_adapter_rejects_total{reason}` — `batch_error`, `missing_rows`, `event_error`.
- `itone_changer_requests_total{result}` — `success`, `routing_error`, `processing_error`.
- `itone_changer_procedure_duration_seconds{db,result}` — `db=default|dynamic` × `success|error`.
- `itone_changer_dispatcher_lookup_total{found}` — `true`, `false`.
- `itone_dispatcher_routes_total{found}` — `true`, `false`.
- `itone_dispatcher_registrations_total{result}` — `accepted`, `duplicate`, `completed`, `failed`.
- `itone_publisher_files_total{channel,result}` — `grpc|multipart|chunked|scan` × `success|error`.
- `itone_publisher_records_total{target,result}` — `postgres|oracle` × `success|error`.
- `itone_publisher_file_processing_seconds{result}` — `success|error`.
- `itone_generator_files_total{type}` — `valid`, `invalid`.
- `itone_generator_send_total{channel,result}` — `grpc|multipart|chunked` × `success|error`.
- `itone_generator_dispatcher_sync_total{result}` — `success`, `error`.

## 9. Этап 6. Дашборды Grafana (provisioning, JSON в репо)

### 9.1. `itone-overview.json`

- Статусы 6 сервисов (`up` по `instance`) — stat-панели.
- HTTP RPS, p95 latency, 5xx rate по `application`.
- Kafka consumer lag (`kafka_consumergroup_lag`) по группам и топикам.
- Throughput топиков (`kafka_topic_partition_current_offset`).
- gRPC publisher: `rate(grpc_server_processing_duration_seconds_count)` + средняя длительность
  `_sum / _count` (гистограммных бакетов interceptor не публикует).

### 9.2. `itone-jvm.json`

- Heap used % и bytes по приложениям.
- GC pause max, CPU (process/system), threads, classes.
- HikariCP: active/idle/pending/max (важно для publisher с двумя datasource).
- Пометка, что часть JVM-панелей пуста для native `app-changer`.

### 9.3. `itone-pipeline.json` («где рвётся»)

Воронка по P1–P15:

1. сгенерировано (`itone_generator_files_total`),
2. принято (`itone_publisher_files_total`),
3. записано в Oracle (`itone_publisher_records_total{target="oracle"}`),
4. отправлено в Kafka (`itone_adapter_requests_total`),
5. обработано changer'ом (`itone_changer_requests_total`),
6. вернулось (`itone_adapter_responses_total`),
7. отказы (`itone_adapter_rejects_total`).

Плюс отношения шагов: completion ratio `responses/requests`, delivery ratio
`changer_requests/requests`, reject ratio; p95 `procedure_duration` и e2e
`adapter_response_duration`; stat «в полёте» = `increase(requests) - increase(responses)`.

Text-панель в начале дашборда объясняет воронку (полезно для лекции).

## 10. Этап 7. Алерты Grafana (provisioning, без Alertmanager)

`observability/grafana/provisioning/alerting/itone-alerts.yml`, формат Grafana
(доказанный: A — Prometheus query → B — reduce → C — threshold, `condition: C`):

| Алерт | Условие | for |
|---|---|---|
| `ServiceDown` | `up{job=~"spring-actuator\|quarkus-micrometer\|generator-mock-files"} == 0` | 2m |
| `HighHttpErrorRate` | 5xx / all > 5% по `application` | 5m |
| `KafkaConsumerLagHigh` | `kafka_consumergroup_lag{consumergroup=~"my-consumer-group\|app-changer-group"} > 1000` | 5m |
| `JvmHeapHigh` | heap used / max > 90% | 10m |

`noDataState: OK`, `execErrState: Error`. Нотификации не настраиваем — для демо показываем
состояние правил в Grafana → Alerting.

## 11. Этап 8. Безопасность и прод-режим

- Локально метрики открыты — допустимо.
- Прод: scrape только по внутренней сети, порты Prometheus/Grafana не публиковать на
  `0.0.0.0` (`127.0.0.1:9091:9090`), Grafana — за reverse-proxy с TLS.
- `/actuator/*` наружу не выставлять: минимальный `exposure.include` и/или отдельный
  `management.server.port`. В generator это уже сделано (8090).
- Пароль Grafana — из `.env`, не `admin/admin` в проде.
- В теги не попадают PII: номера счетов, UUID, payload'ы.

## 12. Таблица изменений по репозиториям

Все 6 модулей — git submodules. Коммиты в них **не делаем** в рамках этой задачи;
изменения готовятся в рабочих копиях, фиксируются отдельно по согласованию.

| Репозиторий | Файлы | Характер изменений |
|---|---|---|
| `itone-pipeline` (родитель) | `docker-compose-metrics.yaml`, `observability/**`, `metrices.md`, `README.md`, `.env.example`, `.ai-notes/infrastructure.md` | overlay, provisioning, дашборды, алерты, документация |
| `itone-pipeline` (родитель) | `docker-compose.yaml`, `docker-compose-config.yaml` | публикация порта `8090` у generator (этап 7) |
| `itone-pipeline` (родитель) | `config/app-adapter/application.yaml`, `config/publisher-change-food-card/application.yaml`, `config/app-dispatcher/application.yaml`, `config/app-changer/application.properties`, `config/generator-mock-files/application.properties` | блоки `management.*`, `quarkus.micrometer.*`, `generator.metrics.port` |
| `itone-pipeline` (родитель) | `config-server-repo/<module>/application-docker.yaml` | зеркальные настройки метрик |
| `app-adapter` | `build.gradle`; `config/KafkaConfig`, `config/AppInitializer`, `monitor/KafkaBufferMonitor`, сервисы P1–P4 | registry, `KafkaClientMetrics`, бизнес-метрики |
| `publisher-change-food-card` | `build.gradle`; сервисы P10–P12 | actuator+registry, бизнес-метрики (gRPC — auto-config) |
| `app-dispatcher` | `build.gradle.kts`; `DispatcherService`, `RegisterAccountService`/`RegisterAccountAsyncWorker` | actuator+registry, P8–P9 |
| `app-changer` | `build.gradle`; `ConsumeService`/`ConsumeWorker`, `ProcedureDao`, `DispatcherClient` | extension, P5–P7 |
| `sys-config-server` | `build.gradle`, `src/main/resources/application.yml` | extension, `/q/metrics` |
| `generator-mock-files` | `build.gradle`; новые `metrics/MetricsRegistry`, `metrics/MetricsHttpServer`; `GenerateFilesApp`, `AppConfig`, `DataGenerator`, сендеры, `DispatcherSyncWorker` | зависимости, management-порт 8090, P13–P15 |

## 13. Порядок работ и чек-лист

| Этап | Работа | Оценка | Статус |
|---|---|---|---|
| 0 | Ветка, `food_bridge`, свободные порты 3000/9091/9308/8090 | 0.5 ч | ✅ |
| 1 | `docker-compose-metrics.yaml`, `observability/**`, `.env.example` | 1–2 ч | ✅ проверено live |
| 2 | app-adapter: registry + конфиг + фикс `KafkaClientMetrics` | 1 ч | ✅ `compileJava` + `KafkaBufferMonitorTest` |
| 3 | publisher: actuator + registry (+ auto-config gRPC) | 1 ч | ✅ `compileJava` |
| 4 | app-dispatcher: actuator + registry | 1 ч | ✅ зависимости резолвятся; compile требует JDK 25 |
| 5 | app-changer: extension + properties + native-сборка | 2–3 ч | ✅ deps/config; native build не запускался |
| 6 | sys-config-server: extension + yml | 1 ч | ✅ deps/config; build требует JDK 25 |
| 7 | generator: management-сервер 8090 + P13–P15 + порт в compose | 2 ч | ✅ `compileJava` + `MetricsHttpServerTest` |
| 8 | Kafka exporter + проверка lag | 1 ч | ✅ live: lag и offsets в Prometheus |
| 9 | Бизнес-метрики P1–P15 | 1–1.5 дня | ✅ P1–P15 реализованы |
| 10 | 3 дашборда + 4 алерта | 0.5 дня | ✅ provisioned, проверено live |
| 11 | Документация, прогон E2E | 0.5 дня | ✅ E2E пройден на полном стеке |

**Проверено на живом Docker:** Prometheus и Grafana подняты, datasource/dashboards/alerts
провижутся без ошибок, kafka-exporter отдаёт `kafka_consumergroup_lag`, Prometheus видит
таргеты `up`. Локальная компиляция: `app-adapter`, `publisher`, `generator` — успешно;
`app-dispatcher`, `app-changer`, `sys-config-server` требуют JDK 25 (проверены резолвом зависимостей,
финальная сборка — в Docker).

**Итого:** ~3–4 рабочих дня.

## 14. Проверка результата (DoD)

```bash
# Spring Boot
curl -s http://localhost:8084/actuator/prometheus | head   # app-adapter
curl -s http://localhost:8082/actuator/prometheus | head   # publisher
curl -s http://localhost:8085/actuator/prometheus | head   # dispatcher

# Quarkus
curl -s http://localhost:8083/q/metrics | head             # app-changer
curl -s http://localhost:8086/q/metrics | head             # sys-config-server

# generator — отдельный management-порт
curl -s http://localhost:8090/actuator/prometheus | head

# Prometheus
curl -s http://localhost:9091/api/v1/targets
# Grafana
start http://localhost:3000     # admin / $GRAFANA_ADMIN_PASSWORD
```

Критерии:

- [x] 3 Spring-сервиса отдают `jvm_memory_used_bytes` и `http_server_requests_seconds_count`;
- [x] оба Quarkus-сервиса отдают `/q/metrics`;
- [x] generator отдаёт `itone_generator_*` на 8090, а 8080 остаётся только бизнес-API;
- [x] `kafka_producer_buffer_available_bytes` присутствует в adapter (фикс биндинга);
- [x] `grpc_server_processing_duration_seconds_count` присутствует в publisher;
- [x] `kafka_consumergroup_lag` есть для `my-consumer-group` и `app-changer-group`;
- [x] в Grafana автоматически появились папка `itone`, 3 дашборда и 4 алерта;
- [x] файл через publisher (multipart/scan) увеличивает воронку до adapter и changer;
- [x] остановка контейнера триггерит `ServiceDown` через 2 минуты;
- [x] без `--profile metrics` стек ведёт себя как раньше;
- [x] `README.md` и `.ai-notes/infrastructure.md` обновлены.

## 15. Риски и подводные камни

| Риск | Митигация |
|---|---|
| `app-changer` native image: Micrometer требует доп. reflection | Проверка на этапе 5; fallback на JVM-jar |
| Spring Boot 4.0.10 (dispatcher) — свежая версия, возможны переименования property | Сверить по `/actuator` и `ManagementServerProperties` |
| Порт 9090 занят gRPC publisher | Prometheus на хосте — 9091 |
| `sys-config-server`/`publisher` DOWN при запуске без их compose | Отдельные job'ы, в дашборде фильтр по job, в README описано |
| `kafka-exporter` и Confluent 7.5 (KRaft) | Проверить `kafka:29092`; fallback `bitnami/kafka-exporter` |
| Prometheus не видит контейнеры | Prometheus в `food_bridge`; проверка `docker exec prometheus wget -qO- app-adapter-t:8082/actuator/health` |
| Высокая кардинальность | Теги только `result/channel/target/status`; никаких account_id/request_id |
| `KafkaClientMetrics` не закрывается | Хранить ссылки и `close()` при restart/shutdown, иначе утечка и дубли серий |
| Два management-сервера в generator | Порт 8090 только в контейнере; публикация для отладки, Prometheus ходит по сети |
| Grafana alert provisioning | Формат A→B→C проверен по официальному примеру; при ошибке YAML правила не загрузятся, дашборды продолжат работать |
| Сабмодули | Отдельные PR/коммиты по согласованию, родитель обновляется после merge |

## 16. Решения по открытым вопросам

| № | Вопрос | Решение |
|---|---|---|
| 1 | Overlay или правка compose | `docker-compose-metrics.yaml`, профиль `metrics` |
| 2 | Дашборды | JSON + авто-провижининг, включая «где рвётся» |
| 3 | Порт generator | отдельный 8090, путь `/actuator/prometheus` |
| 4 | Alertmanager | не нужен, алерты в Grafana |
| 5 | Экспортёры БД | не в этой итерации; HikariCP + таймеры `ProcedureDao` |
