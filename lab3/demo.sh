#!/bin/bash
# =============================================================================
# Демо-скрипт: Лабораторная работа №3
# PostgreSQL HA — pgpool-II: балансировка нагрузки + failover + восстановление
# =============================================================================

# ----------- Цвета -----------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
NC='\033[0m'

# ----------- Хелперы -----------
header() {
    echo ""
    printf '%b\n' "${BLUE}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
    printf '%b\n' "${BLUE}${BOLD}║  $(printf '%-60s' "$1")║${NC}"
    printf '%b\n' "${BLUE}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

subheader() {
    echo ""
    printf '%b\n' "${CYAN}${BOLD}▶  $1${NC}"
    printf '%b\n' "${CYAN}$(printf '─%.0s' {1..65})${NC}"
}

info()    { printf '%b\n' "  ${CYAN}ℹ  $1${NC}"; }
ok()      { printf '%b\n' "  ${GREEN}✓  $1${NC}"; }
warn()    { printf '%b\n' "  ${YELLOW}⚠  $1${NC}"; }
err_msg() { printf '%b\n' "  ${RED}✗  $1${NC}"; }
cmd()     { printf '%b\n' "  ${MAGENTA}\$ $1${NC}"; }
cmd_ctx() {
    local target=$1
    shift
    info "${target}:"
    cmd "$*"
}

one_line() {
    printf '%s' "$1" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

pause() {
    echo ""
    printf '%b\n' "  ${YELLOW}${BOLD}↵  Нажмите Enter для продолжения...${NC}"
    read -r
}

COMPOSE_PROJECT=${COMPOSE_PROJECT_NAME:-$(basename "$PWD" | tr '[:upper:]' '[:lower:]')}
PG1_HOST_DATA="/tmp/lab3-pg1-data"
PG1_SPARSEIMAGE="${PWD}/pg1/pgdata.sparseimage"
PG2_VOLUME="${COMPOSE_PROJECT}_pg2_data"
PGNET="${COMPOSE_PROJECT}_pgnet"

# SQL через pgpool (порт 9999)
sql() {
    local display_query
    display_query=$(one_line "$1")
    cmd_ctx "pgpool" "psql -h localhost -p 9999 -U postgres -d testdb -c \"${display_query}\""
    docker exec pgpool bash -c \
        "psql -h localhost -p 9999 -U postgres -d testdb -c \"$1\"" 2>/dev/null
}

# SQL напрямую на pg1 / pg2
sql1() {
    local display_query
    display_query=$(one_line "$1")
    cmd_ctx "pg1" "psql -U postgres -d testdb -c \"${display_query}\""
    docker exec pg1 bash -c "psql -U postgres -d testdb -c \"$1\"" 2>/dev/null
}
sql2() {
    local display_query
    display_query=$(one_line "$1")
    cmd_ctx "pg2" "psql -U postgres -d testdb -c \"${display_query}\""
    docker exec pg2 bash -c "psql -U postgres -d testdb -c \"$1\"" 2>/dev/null
}

# Показать статус нод pgpool
pool_nodes() { sql "SHOW pool_nodes;" 2>/dev/null; }

# =========================================================
# СТАРТ
# =========================================================
clear

cmd_ctx "host" "bash ./scripts/storage/ensure-pg1-disk.sh"
bash ./scripts/storage/ensure-pg1-disk.sh

# --- Предполётная проверка ---
# info "Проверяем, что все контейнеры запущены..."
for name in pg1 pg2 pgpool; do
    STATUS=$(docker inspect -f '{{.State.Status}}' $name 2>/dev/null || echo "missing")
    if [[ "$STATUS" != "running" ]]; then
        warn "Контейнер $name не запущен (статус: $STATUS). Поднимаем стек..."
        cmd_ctx "host" "docker compose up -d"
        docker compose up -d
        sleep 15
        break
    fi
done
ok "pg1, pg2, pgpool — запущены"

# Настраиваем .pcppass для pcp-команд без пароля
cmd_ctx "pgpool" "bash -c \"echo 'localhost:9898:postgres:postgres' > /root/.pcppass && chmod 600 /root/.pcppass\""
docker exec pgpool bash -c \
    "echo 'localhost:9898:postgres:postgres' > /root/.pcppass && chmod 600 /root/.pcppass" 2>/dev/null

pause

# =============================================================================
# ЭТАП 1: КОНФИГУРАЦИЯ
# =============================================================================
header "ЭТАП 1: Конфигурация — PostgreSQL + pgpool-II"

# --- 1.1 Контейнеры ---
# subheader "1.1  Запущенные контейнеры Docker"
cmd_ctx "host" "docker compose ps"
docker compose ps 2>/dev/null | grep -v "^time="
echo ""
# info "pg1 → localhost:5433  (PRIMARY)"
# info "pg2 → localhost:5434  (STANDBY)"
# info "pgpool → localhost:9999 (балансировщик)  / 9898 (PCP управление)"

pause

# --- 1.2 Узлы pgpool ---
# subheader "1.2  Состояние узлов в pgpool-II"
pool_nodes
# echo ""
# ok "node_id=0 (pg1): role=primary  — принимает WRITE + READ"
# ok "node_id=1 (pg2): role=standby  — принимает READ (load balance)"
# ok "Оба узла UP, lb_weight=0.5 — нагрузка распределяется поровну"

pause

# --- 1.3 Репликация ---
# subheader "1.3  Стриминговая репликация pg1 → pg2"
sql1 "SELECT client_addr, state, sent_lsn, write_lsn, flush_lsn, replay_lsn, sync_state
      FROM pg_stat_replication;"
# echo ""
# info "pg_is_in_recovery(): pg1 — PRIMARY (false), pg2 — STANDBY (true)"
sql1 "SELECT pg_is_in_recovery() AS is_standby;"
sql2 "SELECT pg_is_in_recovery() AS is_standby;"

pause

# --- 1.4 Балансировка нагрузки ---
# subheader "1.4  Демонстрация балансировки нагрузки (load balancing)"
cmd_ctx "pgpool" "psql -h localhost -p 9999 -U postgres -d testdb -c \"SELECT d.id, LEFT(d.data, 60) AS data_preview, a.action, a.actor FROM test_data d JOIN test_audit a ON a.test_data_id = d.id ORDER BY a.id DESC LIMIT 1\"  # 12 раз"

BEFORE_0=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /0/{gsub(/ /,"",$9); print $9}')
BEFORE_1=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /1/{gsub(/ /,"",$9); print $9}')

for i in $(seq 1 12); do
    sql "SELECT d.id, LEFT(d.data, 60) AS data_preview, a.action, a.actor
         FROM test_data d
         JOIN test_audit a ON a.test_data_id = d.id
         ORDER BY a.id DESC
         LIMIT 1" > /dev/null
    printf '  [query %s sent]\r' "$i"
done
echo ""
echo ""
pool_nodes
echo ""
AFTER_0=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /0/{gsub(/ /,"",$9); print $9}')
AFTER_1=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /1/{gsub(/ /,"",$9); print $9}')
ok "select_cnt у pg1 изменился: $BEFORE_0 → $AFTER_0"
ok "select_cnt у pg2 изменился: $BEFORE_1 → $AFTER_1"
ok "Записи (INSERT/UPDATE) идут только на pg1 (primary), затем реплицируются на pg2"

pause

# =============================================================================
# ЭТАП 2.1: ПОДГОТОВКА
# =============================================================================
header "ЭТАП 2.1: Подготовка — несколько клиентских подключений"

# --- 2.1.1 Состояние данных ---
subheader "Текущие данные в двух таблицах"
sql "SELECT table_name, column_name, data_type
     FROM information_schema.columns
     WHERE table_schema = 'public'
       AND table_name IN ('test_data', 'test_audit')
     ORDER BY table_name, ordinal_position;"
echo ""
sql "SELECT id,
            CASE
                WHEN length(data) > 80 THEN left(data, 80) || '...'
                ELSE data
            END AS data,
            created_at,
            source
     FROM test_data
     ORDER BY id;"
echo ""
sql "SELECT id,
            test_data_id,
            action,
            CASE
                WHEN length(details) > 80 THEN left(details, 80) || '...'
                ELSE details
            END AS details,
            actor,
            created_at
     FROM test_audit
     ORDER BY id;"
warn "Пропуски id дальше возможны: sequence не откатывается при failed INSERT/rollback/ENOSPC."

pause

# --- 2.1.2 Несколько клиентских подключений ---
subheader "Устанавливаем 4 фоновых клиентских подключения"
echo ""

CLIENT_PIDS=()

# Клиент 1: транзакция записи в две таблицы каждые 3 сек
cmd_ctx "pgpool" "bash -c \"for i in \$(seq 1 40); do psql -q -h localhost -p 9999 -U postgres -d testdb -c \\\"SELECT COUNT(*) AS test_data_rows_before_insert FROM test_data; SELECT COUNT(*) AS test_audit_rows_before_insert FROM test_audit; BEGIN; WITH new_row AS (INSERT INTO test_data(data,source) VALUES('bg_write_\\\$i','client_1') RETURNING id, data, source) INSERT INTO test_audit(test_data_id, action, details, actor) SELECT id, 'bg_insert', data, source FROM new_row; COMMIT;\\\" >/dev/null 2>&1; sleep 3; done\" &"
docker exec pgpool bash -c "
    for i in \$(seq 1 40); do
        psql -q -h localhost -p 9999 -U postgres -d testdb \
             -c \"SELECT COUNT(*) AS test_data_rows_before_insert FROM test_data;
                 SELECT COUNT(*) AS test_audit_rows_before_insert FROM test_audit;
                 BEGIN;
                 WITH new_row AS (
                     INSERT INTO test_data(data,source)
                     VALUES('bg_write_\$i','client_1')
                     RETURNING id, data, source
                 )
                 INSERT INTO test_audit(test_data_id, action, details, actor)
                 SELECT id, 'bg_insert', data, source
                 FROM new_row;
                 COMMIT;\" >/dev/null 2>&1
        sleep 3
    done" &
CLIENT_PIDS+=($!)

# Клиент 2: транзакция записи в две таблицы каждые 5 сек
cmd_ctx "pgpool" "bash -c \"for i in \$(seq 1 25); do psql -q -h localhost -p 9999 -U postgres -d testdb -c \\\"SELECT COUNT(*) AS test_data_rows_before_insert FROM test_data; SELECT COUNT(*) AS test_audit_rows_before_insert FROM test_audit; BEGIN; WITH new_row AS (INSERT INTO test_data(data,source) VALUES('bg_write_\\\$i','client_2') RETURNING id, data, source) INSERT INTO test_audit(test_data_id, action, details, actor) SELECT id, 'bg_insert', data, source FROM new_row; COMMIT;\\\" >/dev/null 2>&1; sleep 5; done\" &"
docker exec pgpool bash -c "
    for i in \$(seq 1 25); do
        psql -q -h localhost -p 9999 -U postgres -d testdb \
             -c \"SELECT COUNT(*) AS test_data_rows_before_insert FROM test_data;
                 SELECT COUNT(*) AS test_audit_rows_before_insert FROM test_audit;
                 BEGIN;
                 WITH new_row AS (
                     INSERT INTO test_data(data,source)
                     VALUES('bg_write_\$i','client_2')
                     RETURNING id, data, source
                 )
                 INSERT INTO test_audit(test_data_id, action, details, actor)
                 SELECT id, 'bg_insert', data, source
                 FROM new_row;
                 COMMIT;\" >/dev/null 2>&1
        sleep 5
    done" &
CLIENT_PIDS+=($!)

# Клиент 3: SELECT каждые 2 сек (держит соединение живым)
cmd_ctx "pgpool" "bash -c \"for i in \$(seq 1 60); do psql -q -h localhost -p 9999 -U postgres -d testdb -c 'SELECT COUNT(*) FROM test_data;' >/dev/null 2>&1; sleep 2; done\" &"
docker exec pgpool bash -c "
    for i in \$(seq 1 60); do
        psql -q -h localhost -p 9999 -U postgres -d testdb \
             -c 'SELECT COUNT(*) FROM test_data;' >/dev/null 2>&1
        sleep 2
    done" &
CLIENT_PIDS+=($!)

# Клиент 4: SELECT каждые 2 сек
cmd_ctx "pgpool" "bash -c \"for i in \$(seq 1 60); do psql -q -h localhost -p 9999 -U postgres -d testdb -c 'SELECT COUNT(*) FROM test_audit;' >/dev/null 2>&1; sleep 2; done\" &"
docker exec pgpool bash -c "
    for i in \$(seq 1 60); do
        psql -q -h localhost -p 9999 -U postgres -d testdb \
             -c 'SELECT COUNT(*) FROM test_audit;' >/dev/null 2>&1
        sleep 2
    done" &
CLIENT_PIDS+=($!)

sleep 4
ok "4 фоновых клиента запущены (PIDs: ${CLIENT_PIDS[*]})"
echo ""
sql "SELECT COUNT(*) FROM test_data;"
sql "SELECT COUNT(*) FROM test_audit;"

# --- 2.1.3 Активные соединения ---
subheader "Активные клиентские соединения в БД"
sql "SELECT pid, usename, client_addr, state,
            LEFT(query, 55) AS current_query
     FROM pg_stat_activity
     WHERE datname='testdb' AND pid != pg_backend_pid()
     ORDER BY query_start;"

pause

# --- 2.1.4 Чтение/запись ---
subheader "Демонстрация чтения, записи и транзакции через pgpool"
sql "BEGIN;
     WITH new_row AS (
         INSERT INTO test_data(data, source)
         VALUES ('manual_write_demo', 'operator')
         RETURNING id, data, source
     ),
     audit_row AS (
         INSERT INTO test_audit(test_data_id, action, details, actor)
         SELECT id, 'manual_write', data, source
         FROM new_row
         RETURNING id AS audit_id, test_data_id, actor
     )
     SELECT
         (SELECT id FROM new_row) AS test_data_id,
         (SELECT audit_id FROM audit_row) AS audit_id,
         (SELECT actor FROM audit_row) AS actor;
     COMMIT;"
echo ""
sql "SELECT d.id,
            CASE
                WHEN length(d.data) > 80 THEN left(d.data, 80) || '...'
                ELSE d.data
            END AS data,
            d.source,
            a.id AS audit_id,
            a.action,
            a.actor,
            a.created_at
     FROM test_data d
     JOIN test_audit a ON a.test_data_id = d.id
     ORDER BY d.id DESC, a.id DESC
     LIMIT 5;"
echo ""
sql2 "SELECT
          (SELECT COUNT(*) FROM test_data) AS data_rows_on_pg2,
          (SELECT COUNT(*) FROM test_audit) AS audit_rows_on_pg2;"

pause

# =============================================================================
# ЭТАП 2.2: СИМУЛЯЦИЯ СБОЯ — ПЕРЕПОЛНЕНИЕ ДИСКА
# =============================================================================
header "ЭТАП 2.2: Симуляция переполнения диска на pg1 (PRIMARY)"

subheader "Состояние диска pg1 ДО симуляции"
cmd_ctx "host" "df -h \"${PG1_HOST_DATA}\""
df -h "${PG1_HOST_DATA}"
echo ""
cmd_ctx "host" "hdiutil info | grep -F \"${PG1_HOST_DATA}\""
hdiutil info | grep -F "${PG1_HOST_DATA}" || true
echo ""
cmd_ctx "host" "du -sh \"${PG1_HOST_DATA}/\""
du -sh "${PG1_HOST_DATA}/" 2>/dev/null || true

pause

subheader "Заполняем диск 'мусорными' файлами (dd)"
warn "Записываем /dev/zero → /var/lib/postgresql/data/junk"
echo ""
cmd_ctx "pg1" "dd if=/dev/zero of=/var/lib/postgresql/data/junk bs=1M"
echo ""

# dd в foreground — выйдет с ошибкой когда диск заполнится
docker exec pg1 bash -c \
    "dd if=/dev/zero of=/var/lib/postgresql/data/junk bs=1M 2>&1; echo '[dd завершён]'" || true
echo ""

# Проверяем состояние после
PG1_STATUS=$(docker inspect -f '{{.State.Status}}' pg1 2>/dev/null)
ok "Статус pg1: ${PG1_STATUS}"

if [[ "$PG1_STATUS" == "running" ]]; then
    cmd_ctx "host" "df -h \"${PG1_HOST_DATA}\""
    df -h "${PG1_HOST_DATA}" || warn "не удалось прочитать размер sparse image на хосте"
    echo ""
    cmd_ctx "pg1" "psql -U postgres -d testdb -c \"INSERT INTO test_data(data, source) VALUES (repeat('X', 1048576), 'enospc_trigger');\" -c \"SELECT pg_switch_wal();\" -c \"CHECKPOINT;\""
    for i in $(seq 1 20); do
        docker exec pg1 bash -lc \
            "psql -U postgres -d testdb -v ON_ERROR_STOP=0 \
                -c \"INSERT INTO test_data(data, source) VALUES (repeat('X', 1048576), 'enospc_trigger');\" \
                -c \"SELECT pg_switch_wal();\" \
                -c \"CHECKPOINT;\"" >/dev/null 2>&1 || true
        PG1_STATUS=$(docker inspect -f '{{.State.Status}}' pg1 2>/dev/null)
        if [[ "$PG1_STATUS" != "running" ]]; then
            echo ""
            ok "pg1 перестал отвечать после форсированной записи/чекпойнта"
            break
        fi
        printf '  [trigger %s/20] pg1 всё ещё %s\r' "$i" "$PG1_STATUS"
        sleep 1
    done
    echo ""
    PG1_STATUS=$(docker inspect -f '{{.State.Status}}' pg1 2>/dev/null)
    ok "Статус pg1 после форсированной нагрузки: ${PG1_STATUS}"
else
    ok "pg1 завершился (PostgreSQL аварийно остановился из-за нехватки места)"
fi

pause

# =============================================================================
# ЭТАП 2.3: ОБРАБОТКА СБОЯ
# =============================================================================
header "ЭТАП 2.3: Обработка сбоя"

# --- 2.3.1 Логи pg1 ---
subheader "Ошибки в журнале pg1 — ENOSPC / PANIC"
cmd_ctx "host" "docker logs pg1 2>&1 | grep -E 'PANIC|FATAL|ERROR|space|enospc' | tail -20"
echo ""
docker logs pg1 2>&1 | grep -iE "(PANIC|FATAL|ERROR|no space|enospc|disk full|cannot|failed)" | tail -20
echo ""
cmd_ctx "host" "docker logs pg1 2>&1 | tail -20"
docker logs pg1 2>&1 | tail -20

pause

# --- 2.3.2 Ожидаем, пока pgpool обнаружит сбой ---
subheader "pgpool обнаруживает сбой pg1 (health_check)"
info "Ждём автоматического failover..."

FAILOVER_DONE=0
for i in $(seq 1 45); do
    PG1_DOWN=$(pool_nodes 2>/dev/null | grep " 0 " | grep -c "down" || true)
    PG2_PRIMARY=$(sql2 "SELECT pg_is_in_recovery();" 2>/dev/null | grep -c "f" || true)
    if [[ "$PG1_DOWN" -gt 0 && "$PG2_PRIMARY" -gt 0 ]]; then
        echo ""
        ok "Failover завершён через ~${i} сек!"
        FAILOVER_DONE=1
        break
    fi
    printf '  [%ss] pg1=%s  pg2_primary=%s  pg1_in_pool_down=%s\r' \
        "$i" \
        "$(docker inspect -f '{{.State.Status}}' pg1 2>/dev/null)" \
        "$PG2_PRIMARY" \
        "$PG1_DOWN"
    sleep 1
done
echo ""

if [[ "$FAILOVER_DONE" -eq 0 ]]; then
    warn "Автоматический failover не сработал — выполняем вручную..."
    echo ""
    sql2 "SELECT pg_promote();" 2>/dev/null || true
    sleep 3
    cmd_ctx "pgpool" "pcp_detach_node -h localhost -p 9898 -U postgres -n 0"
    docker exec pgpool bash -c \
        "pcp_detach_node -h localhost -p 9898 -U postgres -n 0" 2>/dev/null || true
fi

pause

# --- 2.3.3 Статус после failover ---
subheader "Статус узлов после failover"
pool_nodes
echo ""
sql2 "SELECT pg_is_in_recovery() AS is_standby,
             now() - pg_postmaster_start_time() AS uptime_since_failover;"
echo ""
ok "pg1 → DOWN (в pgpool), контейнер: $(docker inspect -f '{{.State.Status}}' pg1 2>/dev/null)"
ok "pg2 → PRIMARY (принял управление, обрабатывает запросы)"

pause

# --- 2.3.4 Работа клиентов после failover ---
subheader "Работа клиентов в режиме чтение/запись после failover"
sql "SELECT d.id,
            CASE
                WHEN length(d.data) > 80 THEN left(d.data, 80) || '...'
                ELSE d.data
            END AS data,
            d.source,
            a.id AS audit_id,
            a.action,
            a.actor
     FROM test_data d
     JOIN test_audit a ON a.test_data_id = d.id
     ORDER BY d.id DESC, a.id DESC
     LIMIT 5;"
echo ""
sql "BEGIN;
     WITH new_row AS (
         INSERT INTO test_data(data, source)
         VALUES ('after_failover_1', 'pg2-primary')
         RETURNING id, data, source
     ),
     audit_row AS (
         INSERT INTO test_audit(test_data_id, action, details, actor)
         SELECT id, 'after_failover_write', data, source
         FROM new_row
         RETURNING id AS audit_id, test_data_id
     )
     SELECT
         (SELECT id FROM new_row) AS test_data_id,
         (SELECT audit_id FROM audit_row) AS audit_id;
     COMMIT;"
sql "BEGIN;
     WITH new_row AS (
         INSERT INTO test_data(data, source)
         VALUES ('after_failover_2', 'pg2-primary')
         RETURNING id, data, source
     ),
     audit_row AS (
         INSERT INTO test_audit(test_data_id, action, details, actor)
         SELECT id, 'after_failover_write', data, source
         FROM new_row
         RETURNING id AS audit_id, test_data_id
     )
     SELECT
         (SELECT id FROM new_row) AS test_data_id,
         (SELECT audit_id FROM audit_row) AS audit_id;
     COMMIT;"
echo ""
sql "SELECT
         (SELECT COUNT(*) FROM test_data) AS total_data_rows,
         (SELECT COUNT(*) FROM test_audit) AS total_audit_rows,
         (SELECT MAX(created_at) FROM test_data) AS last_data_write,
         (SELECT MAX(created_at) FROM test_audit) AS last_audit_write;"
sql "SELECT COUNT(*) AS total_data_rows, MAX(id) AS max_data_id, MAX(id) - COUNT(*) AS skipped_ids_due_to_failed_inserts FROM test_data;"
ok "Система продолжает работу: клиенты не замечают смены primary!"

pause

# Останавливаем фоновых клиентов перед восстановлением
cmd_ctx "host" "kill ${CLIENT_PIDS[*]}"
kill "${CLIENT_PIDS[@]}" 2>/dev/null || true
sleep 2

# =============================================================================
# ВОССТАНОВЛЕНИЕ
# =============================================================================
header "ВОССТАНОВЛЕНИЕ: Возврат pg1 в рабочее состояние"

# --- R.1 Удаление мусора ---
subheader "R.1  Откат этапа 2.2 — удаляем мусорные файлы с pg1"
cmd_ctx "host" "docker stop pg1"
docker stop pg1 >/dev/null 2>&1 || true
ok "pg1 остановлен"
echo ""
cmd_ctx "host" "docker run --rm -v \"${PG1_HOST_DATA}:/data\" postgres:16 bash -c \"rm -f /data/junk && ls -lah /data && df -h /data\""

docker run --rm \
    -v "${PG1_HOST_DATA}:/data" \
    --entrypoint "" \
    postgres:16 \
    bash -c "
        echo '  Файлы в /data до:'; ls -lah /data/ 2>/dev/null
        rm -f /data/junk
        echo '  Файл junk удалён. Файлы в /data после:'; ls -lah /data/ 2>/dev/null
        echo '  Свободное место:'; df -h /data
    "
echo ""
ok "Мусорные файлы удалены. Диск pg1 освобождён."

pause

# --- R.2 Очистка старого PGDATA ---
subheader "R.2  Очищаем PGDATA pg1 для пересинхронизации с pg2"
echo ""
cmd_ctx "host" "docker run --rm -v \"${PG1_HOST_DATA}:/data\" postgres:16 bash -c \"rm -rf /data/pgdata && mkdir -p /data/pgdata && chown -R postgres:postgres /data/pgdata\""

docker run --rm \
    -v "${PG1_HOST_DATA}:/data" \
    --entrypoint "" \
    postgres:16 \
    bash -c "
        rm -rf /data/pgdata
        mkdir -p /data/pgdata
        chown -R postgres:postgres /data/pgdata
        echo '  PGDATA очищен, директория пересоздана'
    "
ok "Старый PGDATA pg1 очищен."

pause

# --- R.3 pg_basebackup: восстанавливаем pg1 с pg2 ---
subheader "R.3  Накатываем изменения: pg_basebackup с pg2 (нового primary)"
echo ""
cmd_ctx "postgres:16 helper" "pg_basebackup -h pg2 -U replicator -D /data/pgdata -Fp -Xs -P -R"

docker run --rm \
    --network "${PGNET}" \
    -v "${PG1_HOST_DATA}:/var/lib/postgresql/data" \
    --user postgres \
    --entrypoint "" \
    postgres:16 \
    pg_basebackup \
        -h pg2 -p 5432 -U replicator \
        -D /var/lib/postgresql/data/pgdata \
        -Fp -Xs -P -R
echo ""
cmd_ctx "host" "docker run --rm -v \"${PG1_HOST_DATA}:/data\" postgres:16 bash -c \"touch /data/pgdata/standby.signal && grep -q primary_conninfo /data/pgdata/postgresql.auto.conf || echo \\\"primary_conninfo = 'host=pg2 port=5432 user=replicator application_name=pg1'\\\" >> /data/pgdata/postgresql.auto.conf\""
docker run --rm \
    -v "${PG1_HOST_DATA}:/data" \
    --entrypoint "" \
    postgres:16 \
    bash -c "
        mkdir -p /data/pgdata
        touch /data/pgdata/standby.signal
        if ! grep -q primary_conninfo /data/pgdata/postgresql.auto.conf 2>/dev/null; then
            printf \"%s\n\" \"primary_conninfo = 'host=pg2 port=5432 user=replicator application_name=pg1'\" >> /data/pgdata/postgresql.auto.conf
        fi
        chown postgres:postgres /data/pgdata/standby.signal /data/pgdata/postgresql.auto.conf
    "
echo ""
ok "pg_basebackup завершён!"
ok "pg1 получил все данные, включая записи после failover (этап 2.3)"
ok "Создан standby.signal + primary_conninfo=pg2 в postgresql.auto.conf"
echo ""
cmd_ctx "host" "docker run --rm -v \"${PG1_HOST_DATA}:/data\" postgres:16 bash -c \"ls -l /data/pgdata/standby.signal && grep primary_conninfo /data/pgdata/postgresql.auto.conf\""
docker run --rm \
    -v "${PG1_HOST_DATA}:/data" \
    --entrypoint "" \
    postgres:16 \
    bash -c "
        ls -l /data/pgdata/standby.signal
        grep primary_conninfo /data/pgdata/postgresql.auto.conf
    "

pause

# --- R.4 Запускаем pg1 ---
subheader "R.4  Запускаем pg1 (теперь как STANDBY, следит за pg2)"
cmd_ctx "host" "docker start pg1"
docker start pg1
echo ""
for i in $(seq 1 30); do
    if docker exec pg1 pg_isready -U postgres > /dev/null 2>&1; then
        ok "pg1 запущен и принимает соединения"
        break
    fi
    printf '  [%ss] ожидание...\r' "$i"
    sleep 2
done
echo ""
for i in $(seq 1 15); do
    if docker exec pg1 psql -U postgres -d testdb -Atqc "SELECT 1" > /dev/null 2>&1; then
        ok "pg1 отвечает на SQL-запросы"
        break
    fi
    printf '  [%ss] ожидание SQL на pg1...\r' "$i"
    sleep 2
done
echo ""
sql1 "SELECT pg_is_in_recovery() AS is_standby, pg_postmaster_start_time() AS started;"
echo ""
sql2 "SELECT client_addr, state, sent_lsn, replay_lsn, sync_state FROM pg_stat_replication;"

pause

# --- R.5 Возвращаем исходную конфигурацию ---
subheader "R.5  Возвращаем исходную конфигурацию: pg1 PRIMARY, pg2 STANDBY"
cmd_ctx "host" "docker stop pgpool"
docker stop pgpool >/dev/null
ok "pgpool временно остановлен"
echo ""
cmd_ctx "host" "docker stop pg2"
docker stop pg2 >/dev/null
ok "pg2 остановлен"
echo ""
sql1 "SELECT pg_promote(true, 60);"
echo ""
sql1 "SELECT pg_is_in_recovery() AS is_standby, now() - pg_postmaster_start_time() AS uptime_after_promote;"
echo ""
ok "Исходный основной узел pg1 снова PRIMARY"

pause

# --- R.6 Пересобираем pg2 как standby от pg1 ---
subheader "R.6  Пересинхронизируем pg2 от pg1 и возвращаем его как STANDBY"
echo ""
cmd_ctx "host" "docker run --rm -v ${PG2_VOLUME}:/data postgres:16 bash -c \"rm -rf /data/pgdata && mkdir -p /data/pgdata && chown -R postgres:postgres /data/pgdata\""

docker run --rm \
    -v "${PG2_VOLUME}:/data" \
    --entrypoint "" \
    postgres:16 \
    bash -c "
        rm -rf /data/pgdata
        mkdir -p /data/pgdata
        chown -R postgres:postgres /data/pgdata
        echo '  PGDATA pg2 очищен и подготовлен'
    "
echo ""
cmd_ctx "postgres:16 helper" "pg_basebackup -h pg1 -U replicator -D /var/lib/postgresql/data/pgdata -Fp -Xs -P -R"

docker run --rm \
    --network "${PGNET}" \
    -v "${PG2_VOLUME}:/var/lib/postgresql/data" \
    --user postgres \
    --entrypoint "" \
    postgres:16 \
    pg_basebackup \
        -h pg1 -p 5432 -U replicator \
        -D /var/lib/postgresql/data/pgdata \
        -Fp -Xs -P -R
echo ""
ok "pg2 пересинхронизирован от pg1"

echo ""
cmd_ctx "host" "docker start pg2"
docker start pg2 >/dev/null
for i in $(seq 1 30); do
    if docker exec pg2 pg_isready -U postgres > /dev/null 2>&1; then
        ok "pg2 запущен и принимает соединения"
        break
    fi
    printf '  [%ss] ожидание pg2...\r' "$i"
    sleep 2
done
echo ""
sql1 "SELECT pg_is_in_recovery() AS is_standby;"
sql2 "SELECT pg_is_in_recovery() AS is_standby;"
echo ""
for i in $(seq 1 20); do
    if docker exec pg1 psql -U postgres -d testdb -Atqc "SELECT COUNT(*) FROM pg_stat_replication;" 2>/dev/null | grep -q '^[1-9]'; then
        ok "pg1 видит подключившуюся standby-реплику pg2"
        break
    fi
    printf '  [%ss] ожидание подключения standby к pg1...\r' "$i"
    sleep 2
done
echo ""
sql1 "SELECT application_name, state, sync_state FROM pg_stat_replication;"
echo ""
sql2 "SELECT status, conninfo FROM pg_stat_wal_receiver;"

pause

# --- R.7 Возвращаем pgpool и финально проверяем систему ---
subheader "R.7  Возвращаем pgpool и финально проверяем исходную конфигурацию"
cmd_ctx "host" "docker start pgpool"
docker start pgpool >/dev/null
sleep 5
cmd_ctx "pgpool" "bash -c \"echo 'localhost:9898:postgres:postgres' > /root/.pcppass && chmod 600 /root/.pcppass\""
docker exec pgpool bash -c \
    "echo 'localhost:9898:postgres:postgres' > /root/.pcppass && chmod 600 /root/.pcppass" 2>/dev/null || true
ok "pgpool снова работает"
echo ""
pool_nodes
echo ""
sql "SELECT d.id,
            CASE
                WHEN length(d.data) > 80 THEN left(d.data, 80) || '...'
                ELSE d.data
            END AS data,
            d.source,
            a.id AS audit_id,
            a.action,
            a.actor,
            a.created_at
     FROM test_data d
     JOIN test_audit a ON a.test_data_id = d.id
     ORDER BY d.id DESC, a.id DESC
     LIMIT 10;"
echo ""
sql "SELECT
         (SELECT COUNT(*) FROM test_data) AS total_data_rows,
         (SELECT COUNT(*) FROM test_audit) AS total_audit_rows,
         (SELECT MAX(id) FROM test_data) AS max_data_id,
         (SELECT MAX(id) FROM test_data) - (SELECT COUNT(*) FROM test_data) AS skipped_data_ids_due_to_failed_inserts;"
echo ""
sql "BEGIN;
     WITH new_row AS (
         INSERT INTO test_data(data, source)
         VALUES ('recovery_complete', 'pg1-restored-primary')
         RETURNING id, data, source
     ),
     audit_row AS (
         INSERT INTO test_audit(test_data_id, action, details, actor)
         SELECT id, 'recovery_complete', data, source
         FROM new_row
         RETURNING id AS audit_id, test_data_id
     )
     SELECT
         (SELECT id FROM new_row) AS test_data_id,
         (SELECT audit_id FROM audit_row) AS audit_id;
     COMMIT;"
echo ""
BEFORE_FINAL_0=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /0/{gsub(/ /,"",$9); print $9}')
BEFORE_FINAL_1=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /1/{gsub(/ /,"",$9); print $9}')
for i in $(seq 1 12); do
    sql "SELECT d.id, LEFT(d.data, 60) AS data_preview, a.action, a.actor
         FROM test_data d
         JOIN test_audit a ON a.test_data_id = d.id
         ORDER BY a.id DESC
         LIMIT 1;" > /dev/null
done
echo ""
pool_nodes
AFTER_FINAL_0=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /0/{gsub(/ /,"",$9); print $9}')
AFTER_FINAL_1=$(pool_nodes | awk -F'|' 'NR>2 && $1 ~ /1/{gsub(/ /,"",$9); print $9}')
echo ""
ok "select_cnt у pg1 изменился: $BEFORE_FINAL_0 → $AFTER_FINAL_0"
ok "select_cnt у pg2 изменился: $BEFORE_FINAL_1 → $AFTER_FINAL_1"
echo ""
sql1 "SELECT
    (SELECT COUNT(*) FROM test_data) AS data_rows,
    (SELECT COUNT(*) FROM test_audit) AS audit_rows;"
sql2 "SELECT
    (SELECT COUNT(*) FROM test_data) AS data_rows,
    (SELECT COUNT(*) FROM test_audit) AS audit_rows;"

echo ""
printf '%b\n' "${GREEN}${BOLD}"
printf '%s\n' "  ╔══════════════════════════════════════════════════════════════╗"
printf '%s\n' "  ║  ДЕМОНСТРАЦИЯ ЗАВЕРШЕНА УСПЕШНО                             ║"
printf '%s\n' "  ║                                                              ║"
printf '%s\n' "  ║  Итоговая конфигурация:                                      ║"
printf '%s\n' "  ║  • pg1 — PRIMARY  (исходная роль восстановлена)             ║"
printf '%s\n' "  ║  • pg2 — STANDBY  (пересинхронизирован от pg1)              ║"
printf '%s\n' "  ║  • pgpool — оба узла UP, балансировка нагрузки активна      ║"
printf '%s\n' "  ║  • Все данные (вкл. post-failover записи) на обоих узлах    ║"
printf '%s\n' "  ╚══════════════════════════════════════════════════════════════╝"
printf '%b\n' "${NC}"
