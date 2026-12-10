# publisher-change-food-card

## Назначение
Приём файлов обмена: принимает файлы от generator-mock-files (gRPC) и из каталога
(shared_exchange), парсит их visitor-паттерном, сохраняет в PostgreSQL (схема `pom`)
и Oracle (витрина `GRU.GRU_VISTA_TAB`, статус WAIT).

## Стек
- Spring Boot 3.3.5, Java 21, Gradle (Groovy DSL), protobuf 0.9.4.
- Две БД: PostgreSQL `itone_db` (схема `pom`) и Oracle XE (схема `GRU`).

## Структура пакетов
- `config` — `OracleDatasourceConfiguration`/`OracleJpaConfiguration`, `PostgresDatasourceConfiguration`/`PostgresJpaConfiguration` (двухисточниковая настройка).
- `service` — `ProcessFileService` (visitor-паттерн `EnrollVisitor`/`Visitor`), `GenerateDirService`, `CheckDirService` (сканирование каталога), `DataCleanupService` (cron).
- `dao` — `GruDao`, `PomDao`.
- `controller` — `FileMultipartController`, `FileChunkedController`.
- `grpc` — `FileUploadGrpcService` (сервер `FileUploadService`).
- `dto` — `Body`, `Header`, `ProcType`, `Trailer`, `Type`.

## Ключевые особенности
- Visitor-паттерн парсинга: `EnrollVisitor` реализует `Visitor`.
- Oracle-сущность `GruVistaTab`: SYSTEMACCOUNT, CURRENCY, XALFA, OPERATION, OLDTBAL/NEWTBAL, FOC_STATUS/FOC_TYPE, SVFE_LOAD_ID.
- Чанлоги: postgres (001-schema/002-tables/003-constraints), oracle (001-gru-vista/002-gru-reject/003-indexes-grants/004-alter-precision).
- Порты: 8082→8081 (REST), 9090 (gRPC).
- Подключение к Oracle: `jdbc:oracle:thin:@//oracle:1521/XE`; к PG: `jdbc:postgresql://postgres:5432/itone_db`.

## Зависимости
- generator-mock-files (gRPC-загрузка файлов).
- PostgreSQL + Oracle XE.