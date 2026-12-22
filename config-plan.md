# План: `docker-compose-config.yaml` + sys-config-server + Vault + Jasypt

## Цель

Поднять весь пайплайн новым compose-файлом `docker-compose-config.yaml`, в котором все
5 прикладных сервисов при старте получают настройки из `sys-config-server` (Quarkus,
читает Git-репо `https://github.com/IlyaGurenko/config-server.git`, резолвит секреты
через Vault и Jasypt). Существующие `docker-compose.yaml` и `docker-compose.core.yaml`
не трогаем.

### Принятые решения (согласованы с заказчиком)

| Вопрос | Решение |
|---|---|
| Доставка конфига в сервисы | **Код-нативный bootstrap**: Spring `EnvironmentPostProcessor`, Quarkus `ConfigSource`, generator — ручной fetch |
| Формат конфигов в Git | **Научить сервер читать YAML** (+ сохранить `.properties`) |
| Vault | **Файловый персистентный** (volume + init/unseal-сервис) |
| Приоритет | `env` из compose **выше** config-server; профиль **`docker`** |

---

## Что уже есть и чего не хватает

| Компонент | Состояние | Нужно |
|---|---|---|
| `ConfigResource` | `GET /api/v1/config/{app}/{profile}`, `POST /refresh`, `POST /encrypt` | Оставить, добавить healthcheck |
| `GitConfigService` | Клонирует репо, `fetch --depth=1` + `reset --hard`, читает **только `.properties`** | Добавить YAML, привести поиск файлов к реальной структуре репо, отдавать конфиг с резолвом секретов |
| `SecretResolutionService` | **Мёртвый код** — нигде не используется | Вызвать из `resolve()`, чистить кэш при синхронизации |
| `VaultSecretResolver` | Работает (KV v2, `vault:path#field`) | Передать `address=http://vault:8200`, `token` из env |
| `JasyptSecretResolver` | Работает (`ENC(...)`, PBEWithHMACSHA512AndAES_256) | Передать master password из env |
| `application.yml` | `local-dir: D:\gpb_task\temp` — Windows-путь | `/tmp/config-repo` через env |
| Docker-образ | Только шаблоны Quarkus (`Dockerfile.jvm` — без `git`, native — без `git` вообще) | Новый Dockerfile: JVM + `git` + `curl` |
| Git-репо конфигов | Только `application.yaml` и `app-changer/*.yaml` (демо-значения), прав на push нет | Подготовить файлы в репозитории проекта для коммита владельцем репо |
| 5 сервисов | Читают внешний файл конфига (`SPRING_CONFIG_LOCATION`, `QUARKUS_CONFIG_LOCATIONS`, `-Dgenerator.file.property`) | Добавить bootstrap-клиент, env > config-server |

---

## Архитектура решения

```
docker-compose-config.yaml
│
├── vault                 (hashicorp/vault, file-storage, volume vault_data, порт 8200)
│     └── vault-init      (one-shot: init → unseal → создать токен root → seed секретов)
│
├── sys-config-server     (Quarkus JVM + git/curl, порт 8080, healthcheck)
│     ├── читает Git-репо → YAML/properties → резолв vault:/ENC() → REST
│     └── зависит от vault и vault-init
│
├── postgres / oracle / kafka   (как в docker-compose.yaml, порты и healthcheck те же)
│
└── 5 прикладных сервисов
      ├── при старте: GET http://sys-config-server:8080/api/v1/config/{app}/docker
      ├── подмешивают свойства с НИЗШИМ приоритетом (env перекрывает)
      └── depends_on: sys-config-server (service_healthy)
```

### Поток получения конфига

```
Контейнер сервиса стартует
   │
   ├─ SYS_CONFIG_ENABLED=false? ──► работаем как раньше (локальные config-файлы)
   │
   ├─ GET {SYS_CONFIG_SERVER_URL}/api/v1/config/{app}/{SYS_CONFIG_PROFILE}
   │     ретраи: N попыток × 3 с, потом fail-fast (настраивается)
   │
   ├─ JSON {application, profile, version, properties:{...}} → Map<String,String>
   │
   ├─ источник свойств с ordinal НИЖЕ env:
   │     Spring  — PropertySource в environment.addLast(...)
   │     Quarkus — ConfigSource ordinal 250 (env=300, sys props=400)
   │     generator — базовые Properties, затем внешний файл и System.getProperty
   │
   └─ старт приложения: env > внешний файл > config-server
```

---

## Этап 1. Доработка `sys-config-server`

### 1.1. Поддержка YAML (`GitConfigService`)

- Добавить парсинг `.yaml`/`.yml` (SnakeYAML, явная зависимость `org.yaml:snakeyaml`).
- Плоский ключ через точку: `spring.datasource.password`, `test.myproperty`.
- **Порядок наложения** (последующий перекрывает предыдущий):

  ```
  application.properties|yaml
  application-{profile}.properties|yaml
  {application}/application.properties|yaml
  {application}/application-{profile}.properties|yaml
  {application}/{application}.properties|yaml          # обратная совместимость
  {application}/{application}-{profile}.properties|yaml
  ```
- При наличии и `.properties`, и `.yaml` с одинаковым именем — `.properties` приоритетнее
  (детерминированность).
- Значения-списки/вложенные объекты: разворачивать в `key[0]`, `key[1]` (Spring-нотация);
  либо запретить и документировать (решить при реализации — рекомендую разворачивать).

### 1.2. Резолв секретов

- Инжектить `SecretResolutionService` в `GitConfigService` (или в `ConfigResource`).
- Вызывать `resolveAll(properties)` **после** мёржа и **до** отдачи ответа.
- При `sync()` вызывать `clearCaches()` — чтобы смена секрета в Vault подхватывалась
  вместе с новым коммитом.
- `secrets.mode` оставить настраиваемым (`all` по умолчанию).

### 1.3. Конфигурация через env

| Переменная | Значение по умолчанию | Примечание |
|---|---|---|
| `CONFIG_SERVER_GIT_REPO_URL` | `https://github.com/IlyaGurenko/config-server.git` | Маппинг на `config-server.git.repo-url` |
| `CONFIG_SERVER_GIT_BRANCH` | `main` | |
| `CONFIG_SERVER_GIT_LOCAL_DIR` | `/tmp/config-repo` | Заменить хардкод `D:\gpb_task\temp` |
| `CONFIG_SERVER_GIT_SYNC_INTERVAL` | `30s` | |
| `CONFIG_SERVER_SECRETS_MODE` | `all` | |
| `CONFIG_SERVER_SECRETS_VAULT_ADDRESS` | `http://vault:8200` | |
| `VAULT_TOKEN` | — | Выдаёт `vault-init` (фиксированный id) |
| `JASYPT_ENCRYPTOR_PASSWORD` | — | Из `.env`, не коммитить |

Формально Quarkus умеет маппить env по имени свойства (`CONFIG_SERVER_GIT_REPO_URL` →
`config-server.git.repo-url`), но для `application.yml` значения по умолчанию лучше
оставить, а в compose передавать env.

### 1.4. Docker-образ

Новый `sys-config-server/Dockerfile` (multi-stage):

- builder: JDK 25 + `./gradlew build -x test`;
- runtime: `eclipse-temurin:25-jre-alpine` + `apk add --no-cache git curl`;
- `git config --global --add safe.directory /tmp/config-repo` (чтобы не падать на ownership);
- non-root пользователь (как в шаблонах Quarkus, UID 1001 или отдельный `app`).

Причина: сервис вызывает системный `git` через `ProcessBuilder`; native-micro образ
`git` не содержит. JVM-режим проще и не требует пересборки native.

### 1.5. Healthcheck

Эндпоинта health нет. Варианты (рекомендую первый):
- добавить `quarkus-smallrye-health` → `GET /q/health` (проверяет, что снимок репозитория
  загружен, т.е. `version != "none"`);
- либо healthcheck через `curl -f .../api/v1/config/app-changer/docker`.

---

## Этап 2. Наполнение Git-репозитория конфигов

Прав на push нет → готовим файлы в репозитории проекта:

```
config-server-repo/                 # черновик для коммита в IlyaGurenko/config-server
├── application.yaml                # общие настройки (TZ, kafka bootstrap и т.п.)
├── application-docker.yaml         # общий docker-профиль
├── app-adapter/
│   ├── application.yaml
│   └── application-docker.yaml
├── app-changer/
│   ├── application.yaml
│   └── application-docker.yaml
├── app-dispatcher/
│   ├── application.yaml
│   └── application-docker.yaml
├── publisher-change-food-card/
│   ├── application.yaml
│   └── application-docker.yaml
└── generator-mock-files/
    ├── application.yaml
    └── application-docker.yaml
```

Правила содержимого:

- **В Git только нечувствительные** настройки и ссылки на секреты:
  ```yaml
  spring:
    datasource:
      postgres:
        password: "vault:secret/data/itone/publisher#postgres_password"
  demo:
    token: "ENC(<jasypt-cipher>)"
  ```
- **Пароли, которые нужны самому sys-config-server** (Vault token, Jasypt password) —
  только env, не в Git.
- Значения из Git имеют **низший** приоритет, поэтому в docker-профиле допустимо
  держать «дефолты», а реальные адреса/пароли передавать env из compose.

> Владелец репо должен закоммитить эти файлы. Пока не закоммичены — клиенты будут
> получать пустой набор свойств и работать на env/local-файлах (см. fallback).

---

## Этап 3. Bootstrap-клиенты в 5 сервисах

Общие правила для всех:

- `SYS_CONFIG_SERVER_URL` (default `http://sys-config-server:8080`);
- `SYS_CONFIG_PROFILE` (default `docker`);
- `SYS_CONFIG_ENABLED` (default `true`; `false` — полностью старое поведение);
- `SYS_CONFIG_FAIL_FAST` (default `true`): после ретраев (например, 10 × 3 с) —
  либо падать, либо стартовать без удалённого конфига с WARN;
- свойства добавляются с **низшим** приоритетом, env перекрывает;
- ошибка парсинга JSON не должна ронять сервис молча — логировать и учитывать `fail-fast`.

### 3.1. Spring Boot: `app-adapter`, `app-dispatcher`, `publisher-change-food-card`

Новый класс в каждом модуле, например
`<base>.config.ConfigServerEnvironmentPostProcessor implements EnvironmentPostProcessor`:

- читает env, `HttpClient` GET, Jackson `ObjectMapper` → `properties`;
- `environment.getPropertySources().addLast(new MapPropertySource("sys-config-server", map))`;
- регистрация в `src/main/resources/META-INF/spring.factories`:
  ```
  org.springframework.boot.env.EnvironmentPostProcessor=<FQCN>
  ```
- Jackson уже есть в Spring Boot 3.3.5 / 4.0.10 (dispatcher).

### 3.2. Quarkus: `app-changer`

- `ConfigServerConfigSource implements ConfigSource`:
  - `getOrdinal() = 250` (env 300 и sys props 400 перекрывают);
  - `getPropertyNames()` / `getValue()`;
  - загрузка в конструкторе (runtime), HTTP через `java.net.http.HttpClient`;
- регистрация через `META-INF/services/org.eclipse.microprofile.config.spi.ConfigSource`;
- `QUARKUS_CONFIG_LOCATIONS` можно оставить как fallback (logback/secret.key);
- проверить, что источник работает в **native image** (ServiceLoader-регистрация
  поддерживается, HTTP — только в рантайме, не в static init).

### 3.3. `generator-mock-files` (не Spring, не Quarkus)

- Сейчас `AppConfig` читает файл по `-Dgenerator.file.property`, затем env/`System.getProperty`.
- Добавить шаг: fetch JSON → `Properties base` (Jackson уже в зависимостях),
  порядок: `System.getProperty` > внешний файл > env сервиса (если есть) > config-server.
- Вызов строго до инициализации подсистем, с теми же env `SYS_CONFIG_*`.

### 3.4. Дублирование кода

Модули собираются независимо (нет корневого build), поэтому клиент будет продублирован
в 5 местах (~80–120 строк). Это осознанный компромисс; альтернатива — вынести в общий
модуль с публикацией в mavenLocal/репозиторий (вне рамок этой задачи, зафиксировать в risks).

---

## Этап 4. Vault (файловый режим)

### 4.1. Сервис `vault`

- image `hashicorp/vault:1.15`;
- config `vault/config/vault.hcl`:
  ```hcl
  storage "file" { path = "/vault/data" }
  listener "tcp" { address = "0.0.0.0:8200" tls_disable = 1 }
  api_addr = "http://vault:8200"
  disable_mlock = true
  ui = true
  ```
- volume `vault_data:/vault/data`, порт `8200:8200`;
- `cap_add: [IPC_LOCK]` (или `disable_mlock=true` — выбрано).

### 4.2. Сервис `vault-init` (one-shot)

Скрипт `vault/init-and-unseal.sh` (монтируется):

1. ждёт `http://vault:8200/v1/sys/health` (коды 501/503 = поднялся, запечатан);
2. если `sys/init` → `initialized=false`: `vault operator init -key-shares=1 -key-threshold=1`,
   сохраняет unseal key и root token в volume `vault_init:/vault/init` (или в
   gitignored-каталог `./.vault/`);
3. если уже инициализирован — читает ключ из `vault_init` и делает `vault operator unseal`;
4. создаёт **детерминированный** токен для сервисов:
   `vault token create -id=root -policy=root` (только если токена нет) — чтобы
   `VAULT_TOKEN=root` в compose был рабочим; либо отдельный `policy` только на чтение KV;
5. идемпотентный seed секретов (`vault kv put -mount=secret itone/<service> ...`):
   postgres/oracle пароли, dispatcher password и т.п.;
6. завершается с кодом 0.

`sys-config-server` зависит от `vault-init: service_completed_successfully`.

> Про безопасность: фиксированный root-токен — только для локального контура.
> Для прода — AppRole/response-wrapping (вне рамок).

### 4.3. Рестарт

Vault в файловом режиме после рестарта остаётся запечатанным. Поэтому `vault-init`
выполняется на каждом старте compose (unseal + повторный seed, `kv put` идемпотентен).

---

## Этап 5. Jasypt

- Master password: `JASYPT_ENCRYPTOR_PASSWORD` в `.env` (gitignored), пробрасывается
  в `sys-config-server` и `vault-init` не нужен.
- Шифрование значений: `POST /api/v1/config/encrypt` (text/plain) на работающем сервере:
  ```bash
  curl -X POST -H "Content-Type: text/plain" \
       --data 'мой-секрет' http://localhost:8080/api/v1/config/encrypt
  # → ENC(...)
  ```
- Демонстрационный секрет в Git — `ENC(...)` в YAML; разворачивается в `resolveAll`.
- Дополнить `.env.example` и `.gitignore` (`JASYPT_ENCRYPTOR_PASSWORD`, `.vault/`).

---

## Этап 6. `docker-compose-config.yaml`

Состав (имена сервисов/порты — как в `docker-compose.yaml`, чтобы работали существующие
DNS-имена и `config/*`):

| Сервис | Ключевое |
|---|---|
| `vault` | file-storage, volume, порт 8200, healthcheck `vault status` |
| `vault-init` | one-shot, `depends_on: vault` |
| `sys-config-server` | build `./sys-config-server`, порт 8080, env Vault/Jasypt/Git, healthcheck, `depends_on: vault-init: service_completed_successfully` |
| `postgres` | как в basic compose + `init-db/postgres` |
| `oracle` | как в basic compose + `init-db/oracle` |
| `kafka` | как в basic compose |
| `app-changer-t` | `SYS_CONFIG_*`, entrypoint/env fallback, `depends_on: sys-config-server(healthy)`, postgres, kafka |
| `publisher-change-food-card-t` | `SYS_CONFIG_*`, publisher + `SPRING_CONFIG_LOCATION` (только logback), Oracle/PG env |
| `app-adapter-t` | `SYS_CONFIG_*`, Oracle/Kafka env |
| `app-dispatcher-t` | `SYS_CONFIG_*`, DB env |
| `generator-mock-files-t` | `SYS_CONFIG_*`, `-Dgenerator.file.property` как fallback |

Особенности:

- Настройки секретов/адресов из `environment:` **оставляем** — они перекрывают
  config-server (принятое решение env > config).
- Монтирование `./config/<service>` сузить: оставить `file-logback.xml` и `secret.key`
  (крипто-ключ app-changer/generator), остальное убрать из смонтированных
  `application.yaml|properties`, чтобы не было двух источников (или оставить как fallback
  при `SYS_CONFIG_ENABLED=false`).
- Сеть `food_bridge` — external, как сейчас; volumes `postgres_data`, `oracledata`,
  `kafka_data` + новые `vault_data`, `vault_init`.
- `depends_on` с `condition: service_healthy` / `service_completed_successfully`
  (Compose v2 синтаксис, без `version:` — как в текущем compose).

---

## Этап 7. Проверка

1. `docker network create food_bridge` (если нет).
2. `docker compose -f docker-compose-config.yaml up -d --build`.
3. `docker compose -f docker-compose-config.yaml ps` — все healthy/running.
4. Конфиг-сервер отдаёт свойства с резолвом:
   ```bash
   curl http://localhost:8080/api/v1/config/app-changer/docker
   # properties: значения без "vault:" и "ENC(", version = короткий hash
   ```
5. Vault:
   ```bash
   docker compose -f docker-compose-config.yaml exec vault vault kv get secret/itone/app-adapter
   ```
6. Негативные кейсы:
   - `SYS_CONFIG_SERVER_URL=http://wrong` + `SYS_CONFIG_FAIL_FAST=true` → сервис падает
     с понятной ошибкой; `false` → стартует на env;
   - `SYS_CONFIG_ENABLED=false` → поведение идентично старому compose;
   - изменили YAML в Git + `POST /api/v1/config/refresh` → новая версия и новые значения;
   - env перекрывает: задать `DISPATCHER_URL` в compose и убедиться, что используется он.
7. E2E: `POST http://localhost:8080/api/parametres` (generator) → записи в
   `GRU.GRU_VISTA_TAB` → `gru.balance.request` → `gru.balance.response` → SUCCESS/REJECT.

---

## Порядок работ

1. [x] `sys-config-server`: YAML + порядок файлов, вызов `SecretResolutionService`,
       `clearCaches` при sync, `local-dir` из env.
2. [x] `sys-config-server`: новый `Dockerfile` (JVM + git/curl), healthcheck.
3. [x] `vault/config/vault.hcl`, `vault/init-and-unseal.sh`, `.env.example`, `.gitignore`.
4. [x] Bootstrap-клиенты: 3 × Spring `EnvironmentPostProcessor`, Quarkus `ConfigSource`,
       generator fetch. Ретраи, `SYS_CONFIG_*`, приоритет источников.
5. [x] Черновик `config-server-repo/` с YAML для 5 сервисов → передать на коммит владельцу.
6. [x] `docker-compose-config.yaml` (vault, vault-init, sys-config-server, инфра, 5 сервисов).
7. [ ] Проверка по Этапу 7, фиксация результатов в `.ai-notes/`.

---

## Статус реализации

Сделано:

- `GitConfigService`: YAML/YML/properties, разворачивание вложенных ключей и списков,
  порядок профилей (профильные файлы — последними), резолв секретов после мёржа,
  сброс кэша секретов при sync, `currentVersion()`.
- `SecretResolutionService`: неудачный резолв по умолчанию не роняет выдачу конфига
  (`config-server.secrets.strict=false`), ошибка логируется, значение остаётся сырым.
- `quarkus-smallrye-health` + readiness-проверка `config-repository` (версия != `none`).
- `sys-config-server/Dockerfile` (JVM + `git` + `curl`, non-root, `safe.directory`),
  `.dockerignore`.
- Bootstrap-клиенты:
  - `app-adapter`, `publisher-change-food-card` — Java `EnvironmentPostProcessor` + `spring.factories`;
  - `app-dispatcher` — Kotlin `EnvironmentPostProcessor` (Jackson 3);
  - `app-changer` — `ConfigSource` ordinal 260 + `META-INF/services`;
  - `generator-mock-files` — `ConfigServerBootstrap` в `AppConfig`.
- Vault: `vault/config/vault.hcl`, `vault/init-and-unseal.sh` (init/unseal/KV v2/токен/seed),
  `.env.example`.
- `docker-compose-config.yaml` (vault, vault-init, sys-config-server + вся инфраструктура).
- Черновик конфигов `config-server-repo/` (+ README с правилами коммита).

Отклонения от исходного плана:

1. **Приоритет источников**: принято `env > sys-config-server > локальные файлы config/`
   (в плане изначально было «env > внешний файл > config-server»). Для Spring используется
   `addAfter("systemEnvironment", …)`, для Quarkus — ordinal 260 (env=300,
   application.properties=250), для generator — config-server накладывается после
   локального файла, `System.getProperty` по-прежнему выше.
2. **Хост-порт sys-config-server — `8086`** (8080 занят generator), внутри контейнера 8080.
3. **`config-server.secrets.strict`** добавлен со значением `false` из-за демо-значений
   в текущем Git-репо (`vault:secret/data/my-service/dev#password`): иначе один битый
   путь Vault валил бы выдачу всего конфига и readiness-проверку.
4. **Порядок профилей** в `GitConfigService` изменён: `{app}/{app}.yaml` (legacy) читается
   до профильных файлов, чтобы `application-docker.yaml` перекрывал демо-значения.
5. Тесты: `GitConfigServiceTest` (мёрж YAML/properties/профилей, UTF-8, списки) и
   `JasyptSecretResolverTest` — проходят.

Осталось: поднять стек и прогнать Этап 7 (нужны `docker network create food_bridge`,
`cp .env.example .env`, затем `docker compose -f docker-compose-config.yaml up -d --build`).

### Что уже проверено

- `sys-config-server` в dev-режиме (локальный Git-клон реального репозитория):
  `GET /api/v1/config/app-changer/docker` → `HTTP 200`,
  `version=3a64913`, YAML-файлы распарсены (`app.greeting`, `app.env`, `test.myproperty`).
  Секрет `vault:secret/data/my-service/dev#password` при отсутствии Vault остался сырым —
  soft-fail работает, выдача конфига не падает.
- `docker compose -f docker-compose-config.yaml config` — валиден.
- Юнит-тесты `GitConfigServiceTest`, `JasyptSecretResolverTest` — проходят.
- Компиляция всех 5 модулей с bootstrap-клиентами — успешна.

Не проверено (требуется запущенный Docker-демон): сборка образов, `vault-init`,
сквозной старт стека и E2E-прогон пайплайна.



---

## Риски

- **Нет прав на push в Git-репо** → без коммита файлов клиенты получат пустые свойства;
  нужен fallback (`SYS_CONFIG_FAIL_FAST=false`) и/или env.
- **Секреты едут по HTTP в открытом виде** от config-server к сервисам (Vault/Jasypt
  защищают Git и хранилище, но не транспорт). Для локального контура — приемлемо;
  для прода — TLS + сетевые политики.
- **Дублирование bootstrap-кода** в 5 модулях → рассинхрон логики; зафиксировать в risks.
- **Quarkus ConfigSource в native** — проверить ServiceLoader-регистрацию и отсутствие
  сетевых вызовов в static init.
- **Vault file mode** требует unseal при каждом старте; `vault-init` обязан быть
  идемпотентным. Потеря `vault_init` volume → повторная инициализация невозможна без
  очистки `vault_data`.
- **Фиксированный root-токен** — только для локального контура.
- **Порядок старта**: без `service_healthy` + ретраев клиенты упадут на гонке.
- **YAML-флаттеринг** списков/сложных структур — возможны расхождения с ожиданиями
  Spring; ограничить поддерживаемые конструкции и задокументировать.

---

## Открытые вопросы (уточнить при реализации)

1. Нужен ли отдельный read-only Vault-токен вместо `root` (policy только на
   `secret/data/itone/*`)? Рекомендую да.
2. Оставить ли монтирование `config/<service>/application.*` как fallback или удалить
   полностью (ломает «единственный источник»)? Рекомендую оставить только при
   `SYS_CONFIG_ENABLED=false`.
3. Нужен ли `application-{profile}` слой для профилей `local`/`test`, или достаточно
   `docker` + `default`?
4. Куда класть `config-server-repo/`: отдельный каталог в этом репозитории или
   локальный клон GitHub-репо (`.gitignore`)?
