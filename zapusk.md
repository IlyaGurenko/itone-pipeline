# Шпаргалка по запуску `itone-pipeline`

## Подготовка (один раз)
```powershell
docker network create food_bridge
copy .env.example .env
```

---

## Основные варианты запуска

### 1. Полный стенд (Vault + `sys-config-server` + все сервисы + Prometheus/Grafana + Loki/Alloy + Tempo)
```powershell
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml -f docker-compose-logs.yaml -f docker-compose-tracing.yaml --profile metrics --profile logs --profile tracing up -d --build
```

### 2. Централизованный конфиг + метрики (без логов Loki/Alloy)
```powershell
docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml --profile metrics up -d --build
```

### 3. Только централизованный конфиг (Vault + `sys-config-server` + сервисы)
```powershell
docker compose -f docker-compose-config.yaml up -d --build
```

### 4. Облегчённый `core`-стенд (без Vault, шифрование Jasypt: инфра + `sys-config-server` + `app-changer` + `app-adapter`)
```powershell
docker compose -f docker-compose.core.yaml --profile infra up -d --build
```
*(Если добавить метрики: `-f docker-compose-metrics.yaml --profile metrics`.)*

### 5. Базовый стенд (без Vault и `sys-config-server`, только локальные `config/`)
```powershell
docker compose up -d --build
```

### 6. Только инфраструктура (для локального запуска сервисов из IDE)
```powershell
docker compose up -d postgres oracle kafka
```

---

## Полезные команды

* **Остановить всё:**
  ```powershell
  docker compose -f docker-compose-config.yaml -f docker-compose-metrics.yaml -f docker-compose-logs.yaml -f docker-compose-tracing.yaml --profile metrics --profile logs --profile tracing down --remove-orphans
  ```
  *(Добавить `-v`, чтобы полностью сбросить БД, Kafka и Vault.)*

* **Пересобрать один сервис без перезапуска остальных:**
  ```powershell
  docker compose -f docker-compose-config.yaml up -d --build --no-deps app-dispatcher-t
  ```

* **Полная пересборка без Docker-кэша:**
  ```powershell
  docker compose -f docker-compose-config.yaml build --no-cache
  ```

* **Обновить все сабмодули:**
  ```powershell
  git submodule foreach "git pull"
  ```

---

## Порты на хосте

| Сервис | URL |
| :--- | :--- |
| **Grafana** (`admin` / `admin`) | `http://localhost:3000` |
| **Prometheus** | `http://localhost:9091` |
| **Loki** | `http://localhost:3100` |
| **Tempo** (UI/API, OTLP 4317/4318) | `http://localhost:3200` |
| **Vault** | `http://localhost:8200` |
| **sys-config-server** | `http://localhost:8086` |
| **generator-mock-files** | `http://localhost:8080` (метрики `:8090`) |
| **publisher-change-food-card** | `http://localhost:8082` (gRPC `:9090`) |
| **app-changer** | `http://localhost:8083` |
| **app-adapter** | `http://localhost:8084` |
| **app-dispatcher** | `http://localhost:8085` |
