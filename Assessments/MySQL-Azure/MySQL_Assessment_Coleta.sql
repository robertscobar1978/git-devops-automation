-- =================================================================================================
--  MySQL Assessment v1 (Solo Network) - coleta somente leitura
--  Alvo: Azure Database for MySQL - Flexible Server (MySQL 8.0 e 8.4). Funciona também em MySQL 8.0+ comum.
--
--  Uso normal: o script Gerar-AssessmentMySQLAzure.ps1 lê este arquivo e executa cada seção separadamente
--  (uma falha em uma seção não interrompe as outras).
--  Uso manual: pode ser executado inteiro no MySQL Workbench / mysql client; cada seção devolve um resultado.
--
--  Nenhum comando altera dados ou configurações. Somente SELECT e SHOW.
--  Cada seção começa com a linha "-- @secao <nome>" e tem um único comando.
-- =================================================================================================

-- @secao versao
SELECT @@hostname AS host, VERSION() AS versao, @@version_comment AS comentario,
       DATE_FORMAT(NOW(), '%Y-%m-%d %H:%i:%s') AS data_hora, DATE_FORMAT(UTC_TIMESTAMP(), '%Y-%m-%d %H:%i:%s') AS data_hora_utc,
       CURRENT_USER() AS usuario_coleta;

-- @secao variaveis
SHOW GLOBAL VARIABLES;

-- @secao status
SHOW GLOBAL STATUS;

-- @secao bancos
SELECT s.SCHEMA_NAME AS banco, s.DEFAULT_CHARACTER_SET_NAME AS charset, s.DEFAULT_COLLATION_NAME AS collation_padrao,
       COUNT(t.TABLE_NAME) AS tabelas, IFNULL(SUM(t.TABLE_ROWS), 0) AS linhas_estimadas,
       ROUND(IFNULL(SUM(t.DATA_LENGTH), 0) / 1048576, 1) AS dados_mb, ROUND(IFNULL(SUM(t.INDEX_LENGTH), 0) / 1048576, 1) AS indices_mb,
       ROUND(IFNULL(SUM(t.DATA_FREE), 0) / 1048576, 1) AS livre_mb, IFNULL(GROUP_CONCAT(DISTINCT t.ENGINE ORDER BY t.ENGINE), '') AS engines
FROM information_schema.SCHEMATA s
LEFT JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = s.SCHEMA_NAME AND t.TABLE_TYPE = 'BASE TABLE'
WHERE s.SCHEMA_NAME NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
GROUP BY s.SCHEMA_NAME, s.DEFAULT_CHARACTER_SET_NAME, s.DEFAULT_COLLATION_NAME
ORDER BY IFNULL(SUM(t.DATA_LENGTH), 0) + IFNULL(SUM(t.INDEX_LENGTH), 0) DESC;

-- @secao objetos
SELECT s.SCHEMA_NAME AS banco,
       (SELECT COUNT(*) FROM information_schema.TABLES x WHERE x.TABLE_SCHEMA = s.SCHEMA_NAME AND x.TABLE_TYPE = 'BASE TABLE') AS tabelas,
       (SELECT COUNT(*) FROM information_schema.VIEWS x WHERE x.TABLE_SCHEMA = s.SCHEMA_NAME) AS views,
       (SELECT COUNT(*) FROM information_schema.ROUTINES x WHERE x.ROUTINE_SCHEMA = s.SCHEMA_NAME) AS rotinas,
       (SELECT COUNT(*) FROM information_schema.TRIGGERS x WHERE x.TRIGGER_SCHEMA = s.SCHEMA_NAME) AS triggers,
       (SELECT COUNT(*) FROM information_schema.EVENTS x WHERE x.EVENT_SCHEMA = s.SCHEMA_NAME) AS eventos
FROM information_schema.SCHEMATA s
WHERE s.SCHEMA_NAME NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY s.SCHEMA_NAME;

-- @secao engines
SELECT IFNULL(ENGINE, '') AS engine, COUNT(*) AS tabelas, ROUND(SUM(DATA_LENGTH + INDEX_LENGTH) / 1048576, 1) AS tamanho_mb
FROM information_schema.TABLES
WHERE TABLE_TYPE = 'BASE TABLE' AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
GROUP BY ENGINE ORDER BY tabelas DESC;

-- @secao tabelas_nao_innodb
SELECT TABLE_SCHEMA AS banco, TABLE_NAME AS tabela, IFNULL(ENGINE, '') AS engine, IFNULL(TABLE_ROWS, 0) AS linhas_estimadas,
       ROUND((DATA_LENGTH + INDEX_LENGTH) / 1048576, 1) AS tamanho_mb
FROM information_schema.TABLES
WHERE TABLE_TYPE = 'BASE TABLE' AND IFNULL(ENGINE, '') <> 'InnoDB'
  AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY DATA_LENGTH + INDEX_LENGTH DESC LIMIT 200;

-- @secao maiores_tabelas
SELECT TABLE_SCHEMA AS banco, TABLE_NAME AS tabela, IFNULL(ENGINE, '') AS engine, IFNULL(TABLE_ROWS, 0) AS linhas_estimadas,
       ROUND(DATA_LENGTH / 1048576, 1) AS dados_mb, ROUND(INDEX_LENGTH / 1048576, 1) AS indices_mb, ROUND(DATA_FREE / 1048576, 1) AS livre_mb,
       IFNULL(ROW_FORMAT, '') AS row_format, IFNULL(TABLE_COLLATION, '') AS collation_tabela,
       IFNULL(DATE_FORMAT(CREATE_TIME, '%Y-%m-%d'), '') AS criada_em, IFNULL(DATE_FORMAT(UPDATE_TIME, '%Y-%m-%d %H:%i'), '') AS atualizada_em
FROM information_schema.TABLES
WHERE TABLE_TYPE = 'BASE TABLE' AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY DATA_LENGTH + INDEX_LENGTH DESC LIMIT 30;

-- @secao tabelas_sem_pk
SELECT t.TABLE_SCHEMA AS banco, t.TABLE_NAME AS tabela, IFNULL(t.ENGINE, '') AS engine, IFNULL(t.TABLE_ROWS, 0) AS linhas_estimadas,
       ROUND((t.DATA_LENGTH + t.INDEX_LENGTH) / 1048576, 1) AS tamanho_mb,
       IF(EXISTS (SELECT 1 FROM information_schema.STATISTICS i WHERE i.TABLE_SCHEMA = t.TABLE_SCHEMA AND i.TABLE_NAME = t.TABLE_NAME AND i.NON_UNIQUE = 0), 'SIM', 'NAO') AS tem_indice_unico
FROM information_schema.TABLES t
LEFT JOIN information_schema.TABLE_CONSTRAINTS c
       ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME AND c.CONSTRAINT_TYPE = 'PRIMARY KEY'
WHERE t.TABLE_TYPE = 'BASE TABLE' AND c.CONSTRAINT_NAME IS NULL
  AND t.TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY t.DATA_LENGTH + t.INDEX_LENGTH DESC LIMIT 300;

-- @secao fragmentacao
SELECT TABLE_SCHEMA AS banco, TABLE_NAME AS tabela, IFNULL(ENGINE, '') AS engine,
       ROUND(DATA_LENGTH / 1048576, 1) AS dados_mb, ROUND(INDEX_LENGTH / 1048576, 1) AS indices_mb, ROUND(DATA_FREE / 1048576, 1) AS livre_mb,
       ROUND(100 * DATA_FREE / NULLIF(DATA_LENGTH + INDEX_LENGTH + DATA_FREE, 0), 1) AS pct_livre
FROM information_schema.TABLES
WHERE TABLE_TYPE = 'BASE TABLE' AND DATA_FREE > 64 * 1048576
  AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY DATA_FREE DESC LIMIT 30;

-- @secao collations
SELECT TABLE_SCHEMA AS banco, IFNULL(TABLE_COLLATION, '') AS collation_tabela, COUNT(*) AS tabelas
FROM information_schema.TABLES
WHERE TABLE_TYPE = 'BASE TABLE' AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
GROUP BY TABLE_SCHEMA, TABLE_COLLATION ORDER BY TABLE_SCHEMA, tabelas DESC;

-- @secao colunas_utf8mb3
SELECT TABLE_SCHEMA AS banco, COUNT(DISTINCT TABLE_NAME) AS tabelas, COUNT(*) AS colunas
FROM information_schema.COLUMNS
WHERE CHARACTER_SET_NAME IN ('utf8', 'utf8mb3')
  AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
GROUP BY TABLE_SCHEMA ORDER BY colunas DESC;

-- @secao palavras_reservadas_84
SELECT 'Tabela' AS tipo, TABLE_SCHEMA AS banco, TABLE_NAME AS tabela, '' AS coluna FROM information_schema.TABLES
WHERE UPPER(TABLE_NAME) IN ('MANUAL', 'PARALLEL', 'QUALIFY', 'TABLESAMPLE')
  AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
UNION ALL
SELECT 'Coluna', TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
WHERE UPPER(COLUMN_NAME) IN ('MANUAL', 'PARALLEL', 'QUALIFY', 'TABLESAMPLE')
  AND TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
LIMIT 200;

-- @secao definers_orfaos
SELECT o.tipo, o.banco, o.objeto, o.definer FROM (
    SELECT 'View' AS tipo, TABLE_SCHEMA AS banco, TABLE_NAME AS objeto, DEFINER AS definer FROM information_schema.VIEWS
    UNION ALL SELECT ROUTINE_TYPE, ROUTINE_SCHEMA, ROUTINE_NAME, DEFINER FROM information_schema.ROUTINES
    UNION ALL SELECT 'Trigger', TRIGGER_SCHEMA, TRIGGER_NAME, DEFINER FROM information_schema.TRIGGERS
    UNION ALL SELECT 'Event', EVENT_SCHEMA, EVENT_NAME, DEFINER FROM information_schema.EVENTS
) o
WHERE o.banco NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
  AND CONVERT(o.definer USING utf8mb4) COLLATE utf8mb4_bin NOT IN (
      SELECT CONVERT(CONCAT(u.User, '@', u.Host) USING utf8mb4) COLLATE utf8mb4_bin FROM mysql.user u)
LIMIT 200;

-- @secao usuarios
SELECT u.User AS usuario, u.Host AS host, u.plugin AS plugin,
       IF(u.authentication_string = '' AND u.plugin IN ('mysql_native_password', 'caching_sha2_password', 'sha256_password'), 'SIM', 'NAO') AS senha_vazia,
       u.account_locked AS bloqueada, u.password_expired AS senha_expirada,
       IFNULL(DATE_FORMAT(u.password_last_changed, '%Y-%m-%d'), '') AS senha_alterada_em, IFNULL(u.password_lifetime, '') AS validade_senha_dias,
       u.ssl_type AS exige_ssl, u.max_user_connections AS max_conexoes,
       (u.Select_priv = 'Y') + (u.Insert_priv = 'Y') + (u.Update_priv = 'Y') + (u.Delete_priv = 'Y') + (u.Create_priv = 'Y') + (u.Drop_priv = 'Y')
     + (u.Reload_priv = 'Y') + (u.Shutdown_priv = 'Y') + (u.Process_priv = 'Y') + (u.File_priv = 'Y') + (u.Grant_priv = 'Y') + (u.References_priv = 'Y')
     + (u.Index_priv = 'Y') + (u.Alter_priv = 'Y') + (u.Show_db_priv = 'Y') + (u.Super_priv = 'Y') + (u.Create_tmp_table_priv = 'Y') + (u.Lock_tables_priv = 'Y')
     + (u.Execute_priv = 'Y') + (u.Repl_slave_priv = 'Y') + (u.Repl_client_priv = 'Y') + (u.Create_view_priv = 'Y') + (u.Show_view_priv = 'Y')
     + (u.Create_routine_priv = 'Y') + (u.Alter_routine_priv = 'Y') + (u.Create_user_priv = 'Y') + (u.Event_priv = 'Y') + (u.Trigger_priv = 'Y')
     + (u.Create_tablespace_priv = 'Y') AS privilegios_globais,
       CONCAT_WS(',', IF(u.Grant_priv = 'Y', 'GRANT OPTION', NULL), IF(u.Create_user_priv = 'Y', 'CREATE USER', NULL), IF(u.Super_priv = 'Y', 'SUPER', NULL),
                 IF(u.File_priv = 'Y', 'FILE', NULL), IF(u.Process_priv = 'Y', 'PROCESS', NULL), IF(u.Shutdown_priv = 'Y', 'SHUTDOWN', NULL),
                 IF(u.Drop_priv = 'Y', 'DROP', NULL)) AS privilegios_sensiveis
FROM mysql.user u
ORDER BY u.User, u.Host;

-- @secao privilegios_banco
SELECT d.User AS usuario, d.Host AS host, d.Db AS banco,
       (d.Select_priv = 'Y') + (d.Insert_priv = 'Y') + (d.Update_priv = 'Y') + (d.Delete_priv = 'Y') + (d.Create_priv = 'Y') + (d.Drop_priv = 'Y')
     + (d.Grant_priv = 'Y') + (d.References_priv = 'Y') + (d.Index_priv = 'Y') + (d.Alter_priv = 'Y') + (d.Create_tmp_table_priv = 'Y')
     + (d.Lock_tables_priv = 'Y') + (d.Create_view_priv = 'Y') + (d.Show_view_priv = 'Y') + (d.Create_routine_priv = 'Y')
     + (d.Alter_routine_priv = 'Y') + (d.Execute_priv = 'Y') + (d.Event_priv = 'Y') + (d.Trigger_priv = 'Y') AS privilegios,
       IF(d.Grant_priv = 'Y', 'SIM', 'NAO') AS grant_option
FROM mysql.db d
ORDER BY d.Db, d.User;

-- @secao conexoes
SELECT IFNULL(USER, '') AS usuario, SUBSTRING_INDEX(IFNULL(HOST, ''), ':', 1) AS origem, IFNULL(DB, '') AS banco, COMMAND AS comando,
       COUNT(*) AS qtd, MAX(TIME) AS maior_tempo_s
FROM information_schema.PROCESSLIST
GROUP BY IFNULL(USER, ''), SUBSTRING_INDEX(IFNULL(HOST, ''), ':', 1), IFNULL(DB, ''), COMMAND
ORDER BY qtd DESC LIMIT 100;

-- @secao conexoes_tls
SELECT IFNULL(t.PROCESSLIST_USER, '') AS usuario, SUBSTRING_INDEX(IFNULL(t.PROCESSLIST_HOST, ''), ':', 1) AS origem,
       IFNULL(NULLIF(s.VARIABLE_VALUE, ''), 'SEM TLS') AS tls, COUNT(*) AS conexoes
FROM performance_schema.threads t
LEFT JOIN performance_schema.status_by_thread s ON s.THREAD_ID = t.THREAD_ID AND s.VARIABLE_NAME = 'Ssl_version'
WHERE t.TYPE = 'FOREGROUND' AND t.PROCESSLIST_USER IS NOT NULL
GROUP BY IFNULL(t.PROCESSLIST_USER, ''), SUBSTRING_INDEX(IFNULL(t.PROCESSLIST_HOST, ''), ':', 1), IFNULL(NULLIF(s.VARIABLE_VALUE, ''), 'SEM TLS')
ORDER BY conexoes DESC LIMIT 100;

-- @secao transacoes_longas
SELECT trx_mysql_thread_id AS thread, trx_state AS estado, DATE_FORMAT(trx_started, '%Y-%m-%d %H:%i:%s') AS inicio,
       TIMESTAMPDIFF(SECOND, trx_started, NOW()) AS duracao_s, trx_rows_locked AS linhas_bloqueadas, trx_rows_modified AS linhas_modificadas,
       LEFT(IFNULL(trx_query, ''), 300) AS consulta
FROM information_schema.INNODB_TRX
WHERE trx_started < NOW() - INTERVAL 60 SECOND
ORDER BY trx_started LIMIT 20;

-- @secao bloqueios
SELECT COUNT(*) AS esperas_de_lock FROM performance_schema.data_lock_waits;

-- @secao top_queries
SELECT IFNULL(SCHEMA_NAME, '') AS banco, LEFT(DIGEST_TEXT, 400) AS consulta, COUNT_STAR AS execucoes,
       ROUND(SUM_TIMER_WAIT / 1000000000000, 2) AS tempo_total_s, ROUND(AVG_TIMER_WAIT / 1000000000, 2) AS tempo_medio_ms,
       ROUND(MAX_TIMER_WAIT / 1000000000, 2) AS tempo_max_ms,
       ROUND(SUM_ROWS_EXAMINED / NULLIF(COUNT_STAR, 0)) AS linhas_lidas_media, ROUND(SUM_ROWS_SENT / NULLIF(COUNT_STAR, 0)) AS linhas_retornadas_media,
       SUM_NO_INDEX_USED AS sem_indice, SUM_CREATED_TMP_DISK_TABLES AS tmp_em_disco,
       DATE_FORMAT(FIRST_SEEN, '%Y-%m-%d %H:%i') AS primeira_vez, DATE_FORMAT(LAST_SEEN, '%Y-%m-%d %H:%i') AS ultima_vez
FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST_TEXT IS NOT NULL
ORDER BY SUM_TIMER_WAIT DESC LIMIT 25;

-- @secao tabelas_mais_acessadas
SELECT table_schema AS banco, table_name AS tabela, ROUND(total_latency / 1000000000000, 1) AS latencia_total_s,
       rows_fetched AS linhas_lidas, rows_inserted AS linhas_inseridas, rows_updated AS linhas_atualizadas, rows_deleted AS linhas_excluidas
FROM sys.x$schema_table_statistics
WHERE table_schema NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY total_latency DESC LIMIT 20;

-- @secao full_scans
SELECT object_schema AS banco, object_name AS tabela, rows_full_scanned AS linhas_lidas_em_full_scan,
       ROUND(latency / 1000000000000, 1) AS latencia_s
FROM sys.x$schema_tables_with_full_table_scans
WHERE object_schema NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY rows_full_scanned DESC LIMIT 20;

-- @secao indices_nao_usados
SELECT object_schema AS banco, object_name AS tabela, index_name AS indice
FROM sys.schema_unused_indexes
WHERE object_schema NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY object_schema, object_name LIMIT 200;

-- @secao indices_redundantes
SELECT table_schema AS banco, table_name AS tabela, redundant_index_name AS indice_redundante, redundant_index_columns AS colunas_redundante,
       dominant_index_name AS indice_dominante, dominant_index_columns AS colunas_dominante
FROM sys.schema_redundant_indexes
WHERE table_schema NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY table_schema, table_name LIMIT 200;

-- @secao auto_increment
SELECT table_schema AS banco, table_name AS tabela, column_name AS coluna, column_type AS tipo, max_value AS valor_maximo,
       auto_increment AS proximo_valor, ROUND(auto_increment_ratio * 100, 1) AS pct_usado
FROM sys.schema_auto_increment_columns
WHERE auto_increment_ratio >= 0.5
ORDER BY auto_increment_ratio DESC LIMIT 50;

-- @secao memoria
SELECT EVENT_NAME AS evento, CURRENT_NUMBER_OF_BYTES_USED AS bytes
FROM performance_schema.memory_summary_global_by_event_name
ORDER BY CURRENT_NUMBER_OF_BYTES_USED DESC LIMIT 15;

-- @secao erros_log
SELECT DATE_FORMAT(LOGGED, '%Y-%m-%d %H:%i:%s') AS data_hora, PRIO AS prioridade, ERROR_CODE AS codigo, SUBSYSTEM AS subsistema,
       LEFT(DATA, 300) AS mensagem
FROM performance_schema.error_log
WHERE PRIO IN ('System', 'Error', 'Warning')
ORDER BY LOGGED DESC LIMIT 60;

-- @secao wordpress_tabelas
SELECT c.TABLE_SCHEMA AS banco, c.TABLE_NAME AS tabela
FROM information_schema.COLUMNS c
WHERE c.COLUMN_NAME = 'autoload' AND c.TABLE_NAME LIKE '%options'
  AND c.TABLE_SCHEMA NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')
ORDER BY c.TABLE_SCHEMA, c.TABLE_NAME LIMIT 50;
