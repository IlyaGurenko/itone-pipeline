# Черновик конфигов для https://github.com/IlyaGurenko/config-server.git

Эти файлы нужно закоммитить в **отдельный** репозиторий конфигов (у текущего репозитория
нет прав на push). Структура и правила чтения:

```
application.yaml                       # общие настройки (опционально)
application-docker.yaml                # общие настройки профиля docker (опционально)
<service>/application.yaml             # настройки сервиса
<service>/application-docker.yaml      # оверрайд профиля docker
```

Порядок наложения (последующий перекрывает предыдущий):

1. `application.properties|yaml`
2. `application-{profile}.properties|yaml`
3. `{service}/application.properties|yaml`
4. `{service}/application-{profile}.properties|yaml`
5. `{service}/{service}.properties|yaml` (обратная совместимость)
6. `{service}/{service}-{profile}.properties|yaml`

Для одинакового логического имени `.properties` приоритетнее `.yaml`.

## Правила

- В Git **не коммитить реальные секреты**: только `vault:secret/data/... #field`,
  `vault-transit:vault:v1:...` (шифртекст Vault Transit) или `ENC(...)` (Jasypt).
- Приоритет в рантайме: `environment` из compose > `sys-config-server` > локальные файлы `config/`.
  Поэтому пароли/адреса, заданные в compose, перекрывают значения из этих файлов.
- Профиль `docker` используется во всех запросах `/api/v1/config/{service}/docker`.
- **Важно для Quarkus (app-changer)**: настройки, которые Quarkus фиксирует на этапе сборки
  (`quarkus.datasource.db-kind`, `quarkus.liquibase.*`, `quarkus.hibernate-orm.*`,
  `quarkus.native.*`), runtime-`ConfigSource` изменить не может. Такие значения задаются
  при сборке образа или через `QUARKUS_CONFIG_LOCATIONS`. Остальные (URL, логины, пароли,
  `kafka.*`, `app.*`) подхватываются нормально.

## Что уже есть в текущем репозитории

В `IlyaGurenko/config-server.git` лежат только `application.yaml` (демо `app.greeting`)
и `app-changer/*.yaml` с демо-значениями `dev`/`dev23`/`dev123`. Файлы ниже нужно добавить
рядом, не удаляя существующие (профиль `docker` перекроет демо-значения для `app-changer`).
