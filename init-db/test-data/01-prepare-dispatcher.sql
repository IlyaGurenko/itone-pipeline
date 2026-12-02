-- Подготовка 10 000 тестовых счетов в app-dispatcher для работы внутри Docker (postgres:5432/itone_db)
-- Запуск:
-- Get-Content init-db/test-data/01-prepare-dispatcher.sql | docker exec -i postgres-db psql -U itone_user -d itone_db

UPDATE "ACC_APP_DISPATCHER"."APP_DISPATCHER_DATASOURCE"
SET "JDBC_URL" = 'jdbc:postgresql://postgres:5432/itone_db',
    "STATUS" = 'ACTIVE'
WHERE "ACCOUNT" IN ('ACC_GPB_001', 'ACC_GPB_002');

INSERT INTO "ACC_APP_DISPATCHER"."APP_DISPATCHER_DATASOURCE" ("ID", "ACCOUNT", "JDBC_URL", "JDBC_TYPE", "STATUS", "INS_TS", "UPD_TS")
SELECT
    gen_random_uuid(),
    '40817810' || LPAD(i::text, 12, '0'),
    'jdbc:postgresql://postgres:5432/itone_db',
    'POSTGRES',
    'ACTIVE',
    now(),
    now()
FROM generate_series(1, 10000) AS i
ON CONFLICT DO NOTHING;

ANALYZE "ACC_APP_DISPATCHER"."APP_DISPATCHER_DATASOURCE";
