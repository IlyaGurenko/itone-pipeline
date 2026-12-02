-- Подготовка 10 000 тестовых проводок в таблице GRU.GRU_VISTA_TAB для сквозного тестирования конвейера
-- Запуск (после старта publisher-change-food-card-t, который создаёт таблицу через Liquibase):
-- Get-Content init-db/test-data/02-prepare-vista.sql | docker exec -i oracle-db sqlplus -S gru/root@//localhost:1521/XE

INSERT INTO GRU.GRU_VISTA_TAB (
    ID, SYSTEMACCOUNT, CURRENCY, XALFA, OPERATION, TIME_STAMP,
    POM_ID, UTERRARIO, ADD_INFO, FILE_ID, FOC_STATUS, FOC_TS, FOC_TYPE
)
SELECT
    GRU.GRU_VISTA_SEQ.NEXTVAL,
    '40817810' || LPAD(n, 12, '0'),
    'RUB',
    ROUND(100 + MOD(n * 37, 5000) + MOD(n, 100) / 100, 2),
    CASE MOD(n, 3)
        WHEN 0 THEN 'CR'
        WHEN 1 THEN 'DR'
        ELSE 'ZR'
    END,
    SYSDATE,
    n,
    1,
    'Test load #' || n,
    1,
    'WAIT',
    NULL,
    'IMMEDIATE'
FROM (
    SELECT LEVEL AS n
    FROM DUAL
    CONNECT BY LEVEL <= 10000
);

COMMIT;
EXIT;
