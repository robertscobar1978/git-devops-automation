-- =================================================================================================
--  PostgreSQL Assessment v1 (Solo Network) - coleta somente leitura
--  Alvo: Azure Database for PostgreSQL - Flexible Server (PostgreSQL 11 a 18). Funciona também em PostgreSQL comum.
--
--  Uso normal: o script Gerar-AssessmentPostgreSQLAzure.ps1 lê este arquivo e executa cada seção separadamente
--  (uma falha em uma seção não interrompe as outras).
--
--  Uso manual (DBeaver, pgAdmin ou psql): cada seção é um único SELECT e pode ser executada sozinha.
--    - Seções sem "escopo": rodar conectado no banco "postgres".
--    - Seções com "escopo=banco": rodar conectado em CADA banco de usuário (o resultado traz a coluna "banco").
--    - Seções com "escopo=pgss": rodar no banco onde a extensão pg_stat_statements foi criada.
--    - "min" / "max": versão do servidor (server_version_num) em que a seção vale (ex.: 130000 = PostgreSQL 13).
--
--  Nenhum comando altera dados ou configurações. Somente SELECT.
--  Cada seção começa com a linha "-- @secao <nome> [escopo=banco|pgss] [min=N] [max=N]".
-- =================================================================================================

-- @secao versao
SELECT version() AS versao_completa, current_setting('server_version') AS versao, current_setting('server_version_num')::int AS versao_num,
       current_user AS usuario_coleta, current_database() AS banco_conexao,
       to_char(now(), 'YYYY-MM-DD HH24:MI:SS') AS data_hora, to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS data_hora_utc,
       to_char(pg_postmaster_start_time() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS inicio_utc,
       extract(epoch FROM now() - pg_postmaster_start_time())::bigint AS uptime_s,
       pg_is_in_recovery() AS em_recuperacao, current_setting('TimeZone') AS fuso,
       (SELECT setting FROM pg_settings WHERE name = 'data_checksums') AS data_checksums;

-- @secao parametros
SELECT name, setting, COALESCE(unit, '') AS unit, source, COALESCE(boot_val, '') AS boot_val, COALESCE(reset_val, '') AS reset_val,
       pending_restart, category, context
FROM pg_settings
ORDER BY name;

-- @secao bancos
SELECT d.datname AS banco, pg_get_userbyid(d.datdba) AS dono, pg_encoding_to_char(d.encoding) AS encoding,
       d.datcollate AS collate, d.datctype AS ctype, d.datallowconn AS permite_conexao, d.datconnlimit AS limite_conexoes,
       CASE WHEN has_database_privilege(d.datname, 'CONNECT') THEN pg_database_size(d.datname) END AS tamanho_bytes,
       age(d.datfrozenxid) AS idade_xid, mxid_age(d.datminmxid) AS idade_mxid,
       s.numbackends AS conexoes, s.xact_commit AS commits, s.xact_rollback AS rollbacks,
       s.blks_read AS blocos_lidos_disco, s.blks_hit AS blocos_lidos_cache,
       s.tup_returned AS tuplas_retornadas, s.tup_fetched AS tuplas_buscadas, s.tup_inserted AS tuplas_inseridas,
       s.tup_updated AS tuplas_atualizadas, s.tup_deleted AS tuplas_excluidas,
       s.temp_files AS arquivos_temp, s.temp_bytes AS bytes_temp, s.deadlocks, s.conflicts AS conflitos,
       to_char(s.stats_reset AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS stats_reset_utc
FROM pg_database d
LEFT JOIN pg_stat_database s ON s.datid = d.oid
WHERE NOT d.datistemplate
ORDER BY pg_database_size(d.datname) DESC NULLS LAST;

-- @secao roles
SELECT r.rolname AS role, r.rolsuper AS superuser, r.rolinherit AS herda, r.rolcreaterole AS cria_role, r.rolcreatedb AS cria_banco,
       r.rolcanlogin AS login, r.rolreplication AS replicacao, r.rolbypassrls AS bypass_rls, r.rolconnlimit AS limite_conexoes,
       to_char(r.rolvaliduntil, 'YYYY-MM-DD') AS senha_valida_ate,
       COALESCE((SELECT string_agg(g.rolname, ', ' ORDER BY g.rolname) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE m.member = r.oid), '') AS membro_de,
       COALESCE(array_to_string(r.rolconfig, '; '), '') AS configuracao,
       (SELECT count(*) FROM pg_database d WHERE d.datdba = r.oid) AS bancos_dono
FROM pg_roles r
WHERE r.rolname NOT LIKE 'pg\_%'
ORDER BY r.rolcanlogin DESC, r.rolname;

-- @secao conexoes
SELECT COALESCE(a.datname, '') AS banco, COALESCE(a.usename, '') AS usuario, COALESCE(a.application_name, '') AS aplicacao,
       COALESCE(host(a.client_addr), 'local') AS origem, COALESCE(a.state, '') AS estado, count(*) AS qtd,
       COALESCE(max(extract(epoch FROM now() - a.state_change))::bigint, 0) AS maior_tempo_estado_s,
       COALESCE(max(extract(epoch FROM now() - a.backend_start))::bigint, 0) AS conexao_mais_antiga_s
FROM pg_stat_activity a
WHERE a.backend_type = 'client backend' AND a.pid <> pg_backend_pid()
GROUP BY 1, 2, 3, 4, 5
ORDER BY qtd DESC
LIMIT 100;

-- @secao conexoes_ssl
SELECT COALESCE(a.usename, '') AS usuario, COALESCE(host(a.client_addr), 'local') AS origem,
       CASE WHEN s.ssl THEN COALESCE(s.version, 'TLS') ELSE 'SEM TLS' END AS tls, count(*) AS conexoes
FROM pg_stat_activity a
JOIN pg_stat_ssl s ON s.pid = a.pid
WHERE a.backend_type = 'client backend'
GROUP BY 1, 2, 3
ORDER BY conexoes DESC
LIMIT 100;

-- @secao sessoes_longas
SELECT a.pid, COALESCE(a.datname, '') AS banco, COALESCE(a.usename, '') AS usuario, COALESCE(a.application_name, '') AS aplicacao,
       COALESCE(host(a.client_addr), 'local') AS origem, a.state AS estado,
       COALESCE(extract(epoch FROM now() - a.xact_start)::bigint, 0) AS transacao_s,
       COALESCE(extract(epoch FROM now() - a.query_start)::bigint, 0) AS consulta_s,
       COALESCE(a.wait_event_type || ':' || a.wait_event, '') AS espera,
       left(regexp_replace(COALESCE(a.query, ''), '\s+', ' ', 'g'), 300) AS consulta
FROM pg_stat_activity a
WHERE a.backend_type = 'client backend' AND a.pid <> pg_backend_pid()
  AND (a.xact_start < now() - interval '5 minutes' OR (a.state = 'active' AND a.query_start < now() - interval '5 minutes'))
ORDER BY a.xact_start NULLS LAST
LIMIT 50;

-- @secao bloqueios
SELECT count(*) FILTER (WHERE cardinality(pg_blocking_pids(a.pid)) > 0) AS sessoes_bloqueadas,
       count(*) FILTER (WHERE a.state = 'idle in transaction') AS idle_em_transacao,
       count(*) FILTER (WHERE a.state = 'idle in transaction' AND a.state_change < now() - interval '5 minutes') AS idle_em_transacao_5min,
       count(*) FILTER (WHERE a.state = 'active') AS ativas,
       count(*) FILTER (WHERE a.state = 'idle') AS ociosas,
       count(*) AS total_clientes
FROM pg_stat_activity a
WHERE a.backend_type = 'client backend';

-- @secao replicacao
SELECT COALESCE(application_name, '') AS aplicacao, COALESCE(host(client_addr), '') AS origem, state AS estado, sync_state AS sincronismo,
       pg_wal_lsn_diff(sent_lsn, replay_lsn) AS atraso_bytes,
       COALESCE(extract(epoch FROM replay_lag)::numeric(12, 1), 0) AS atraso_replay_s
FROM pg_stat_replication;

-- @secao slots
SELECT slot_name AS slot, COALESCE(plugin, '') AS plugin, slot_type AS tipo, COALESCE(database, '') AS banco, active AS ativo,
       CASE WHEN pg_is_in_recovery() THEN NULL ELSE pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) END AS wal_retido_bytes
FROM pg_replication_slots
ORDER BY 6 DESC NULLS LAST;

-- @secao checkpoints max=169999
SELECT checkpoints_timed AS agendados, checkpoints_req AS solicitados, checkpoint_write_time AS tempo_escrita_ms,
       checkpoint_sync_time AS tempo_sync_ms, buffers_checkpoint AS buffers_checkpoint, buffers_clean AS buffers_bgwriter,
       maxwritten_clean AS bgwriter_parou_limite, buffers_backend AS buffers_backend, buffers_alloc AS buffers_alocados,
       to_char(stats_reset AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS stats_reset_utc
FROM pg_stat_bgwriter;

-- @secao checkpoints min=170000
SELECT c.num_timed AS agendados, c.num_requested AS solicitados, c.write_time AS tempo_escrita_ms, c.sync_time AS tempo_sync_ms,
       c.buffers_written AS buffers_checkpoint, b.buffers_clean AS buffers_bgwriter, b.maxwritten_clean AS bgwriter_parou_limite,
       NULL::bigint AS buffers_backend, b.buffers_alloc AS buffers_alocados,
       to_char(c.stats_reset AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS stats_reset_utc
FROM pg_stat_checkpointer c, pg_stat_bgwriter b;

-- @secao top_queries escopo=pgss min=130000
SELECT COALESCE(d.datname, '') AS banco, COALESCE(r.rolname, '') AS usuario,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 400) AS consulta,
       s.calls AS execucoes, round((s.total_exec_time / 1000)::numeric, 1) AS tempo_total_s, round(s.mean_exec_time::numeric, 2) AS tempo_medio_ms,
       round(s.max_exec_time::numeric, 1) AS tempo_max_ms, s.rows AS linhas,
       round(100.0 * s.shared_blks_hit / NULLIF(s.shared_blks_hit + s.shared_blks_read, 0), 1) AS pct_cache,
       s.temp_blks_written AS blocos_temp_escritos
FROM pg_stat_statements s
LEFT JOIN pg_database d ON d.oid = s.dbid
LEFT JOIN pg_roles r ON r.oid = s.userid
ORDER BY s.total_exec_time DESC
LIMIT 25;

-- @secao top_queries escopo=pgss max=129999
SELECT COALESCE(d.datname, '') AS banco, COALESCE(r.rolname, '') AS usuario,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 400) AS consulta,
       s.calls AS execucoes, round((s.total_time / 1000)::numeric, 1) AS tempo_total_s, round(s.mean_time::numeric, 2) AS tempo_medio_ms,
       round(s.max_time::numeric, 1) AS tempo_max_ms, s.rows AS linhas,
       round(100.0 * s.shared_blks_hit / NULLIF(s.shared_blks_hit + s.shared_blks_read, 0), 1) AS pct_cache,
       s.temp_blks_written AS blocos_temp_escritos
FROM pg_stat_statements s
LEFT JOIN pg_database d ON d.oid = s.dbid
LEFT JOIN pg_roles r ON r.oid = s.userid
ORDER BY s.total_time DESC
LIMIT 25;

-- =================================================================================================
--  Seções por banco (rodar em cada banco de usuário)
-- =================================================================================================

-- @secao db_extensoes escopo=banco
SELECT current_database() AS banco, e.extname AS extensao, e.extversion AS versao, COALESCE(a.default_version, '') AS versao_disponivel,
       n.nspname AS esquema, (a.default_version IS NOT NULL AND a.default_version <> e.extversion) AS atualizacao_disponivel
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
LEFT JOIN pg_available_extensions a ON a.name = e.extname
ORDER BY e.extname;

-- @secao db_objetos escopo=banco
SELECT current_database() AS banco,
       (SELECT count(*) FROM pg_namespace n WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND n.nspname NOT LIKE 'pg\_temp%' AND n.nspname NOT LIKE 'pg\_toast\_temp%') AS esquemas,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast') AS tabelas,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'p' AND n.nspname NOT IN ('pg_catalog', 'information_schema')) AS tabelas_particionadas,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'v' AND n.nspname NOT IN ('pg_catalog', 'information_schema')) AS views,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'm' AND n.nspname NOT IN ('pg_catalog', 'information_schema')) AS views_materializadas,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'i' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast') AS indices,
       (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'S' AND n.nspname NOT IN ('pg_catalog', 'information_schema')) AS sequencias,
       (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND NOT EXISTS (SELECT 1 FROM pg_depend dp WHERE dp.objid = p.oid AND dp.deptype = 'e')) AS funcoes,
       (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.prosecdef AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND NOT EXISTS (SELECT 1 FROM pg_depend dp WHERE dp.objid = p.oid AND dp.deptype = 'e')) AS funcoes_security_definer,
       (SELECT count(*) FROM pg_trigger t WHERE NOT t.tgisinternal) AS triggers,
       (SELECT count(*) FROM pg_class c WHERE c.relkind = 'f') AS tabelas_externas,
       (SELECT count(*) FROM pg_largeobject_metadata) AS large_objects,
       COALESCE((SELECT has_schema_privilege('public', n.oid, 'CREATE') FROM pg_namespace n WHERE n.nspname = 'public'), false) AS public_pode_criar,
       COALESCE((SELECT pg_get_userbyid(n.nspowner) FROM pg_namespace n WHERE n.nspname = 'public'), '') AS dono_schema_public;

-- @secao db_esquemas escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, pg_get_userbyid(n.nspowner) AS dono,
       count(c.oid) FILTER (WHERE c.relkind IN ('r', 'p')) AS tabelas,
       COALESCE(sum(pg_total_relation_size(c.oid)) FILTER (WHERE c.relkind IN ('r', 'm')), 0) AS tamanho_bytes
FROM pg_namespace n
LEFT JOIN pg_class c ON c.relnamespace = n.oid
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_(toast|temp)'
GROUP BY n.nspname, n.nspowner
ORDER BY tamanho_bytes DESC
LIMIT 50;

-- @secao db_maiores_tabelas escopo=banco
SELECT current_database() AS banco, s.schemaname AS esquema, s.relname AS tabela,
       pg_total_relation_size(s.relid) AS total_bytes, pg_relation_size(s.relid) AS dados_bytes, pg_indexes_size(s.relid) AS indices_bytes,
       s.n_live_tup AS linhas_vivas, s.n_dead_tup AS linhas_mortas,
       round(100.0 * s.n_dead_tup / NULLIF(s.n_live_tup + s.n_dead_tup, 0), 1) AS pct_mortas,
       s.seq_scan AS leituras_seq, COALESCE(s.idx_scan, 0) AS leituras_indice,
       to_char(GREATEST(s.last_vacuum, s.last_autovacuum) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') AS ultimo_vacuum_utc,
       to_char(GREATEST(s.last_analyze, s.last_autoanalyze) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') AS ultimo_analyze_utc
FROM pg_stat_user_tables s
ORDER BY pg_total_relation_size(s.relid) DESC
LIMIT 30;

-- @secao db_vacuum escopo=banco
SELECT current_database() AS banco, s.schemaname AS esquema, s.relname AS tabela, pg_total_relation_size(s.relid) AS total_bytes,
       s.n_live_tup AS linhas_vivas, s.n_dead_tup AS linhas_mortas,
       round(100.0 * s.n_dead_tup / NULLIF(s.n_live_tup + s.n_dead_tup, 0), 1) AS pct_mortas,
       s.n_mod_since_analyze AS modificadas_desde_analyze,
       to_char(GREATEST(s.last_vacuum, s.last_autovacuum) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') AS ultimo_vacuum_utc,
       to_char(GREATEST(s.last_analyze, s.last_autoanalyze) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') AS ultimo_analyze_utc,
       s.autovacuum_count AS autovacuums, s.autoanalyze_count AS autoanalyzes
FROM pg_stat_user_tables s
WHERE (s.n_dead_tup > 10000 AND s.n_dead_tup > 0.2 * GREATEST(s.n_live_tup, 1))
   OR (s.n_live_tup > 10000 AND COALESCE(s.last_analyze, s.last_autoanalyze) IS NULL)
ORDER BY s.n_dead_tup DESC
LIMIT 50;

-- @secao db_wraparound escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, c.relname AS tabela, age(c.relfrozenxid) AS idade_xid,
       pg_total_relation_size(c.oid) AS total_bytes
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'm', 't') AND age(c.relfrozenxid) > 150000000
ORDER BY age(c.relfrozenxid) DESC
LIMIT 20;

-- @secao db_sem_pk escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, c.relname AS tabela, c.reltuples::bigint AS linhas_estimadas,
       pg_total_relation_size(c.oid) AS total_bytes,
       EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisunique) AS tem_indice_unico,
       (c.relreplident = 'f') AS replica_identity_full
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
  AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_(toast|temp)'
  AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conrelid = c.oid AND k.contype = 'p')
  AND NOT EXISTS (SELECT 1 FROM pg_depend dp WHERE dp.objid = c.oid AND dp.deptype = 'e')
ORDER BY pg_total_relation_size(c.oid) DESC
LIMIT 300;

-- @secao db_indices_nao_usados escopo=banco
SELECT current_database() AS banco, s.schemaname AS esquema, s.relname AS tabela, s.indexrelname AS indice,
       pg_relation_size(s.indexrelid) AS tamanho_bytes, s.idx_scan AS leituras
FROM pg_stat_user_indexes s
JOIN pg_index i ON i.indexrelid = s.indexrelid
WHERE s.idx_scan = 0 AND NOT i.indisunique AND NOT i.indisprimary
  AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = s.indexrelid)
ORDER BY pg_relation_size(s.indexrelid) DESC
LIMIT 50;

-- @secao db_indices_duplicados escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, t.relname AS tabela,
       string_agg(ic.relname, ', ' ORDER BY ic.relname) AS indices, count(*) AS qtd,
       sum(pg_relation_size(ic.oid)) AS tamanho_bytes, pg_get_indexdef(min(ic.oid)) AS definicao
FROM pg_index i
JOIN pg_class ic ON ic.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
GROUP BY n.nspname, t.relname, i.indrelid, i.indkey::text, i.indclass::text, COALESCE(pg_get_expr(i.indexprs, i.indrelid), ''), COALESCE(pg_get_expr(i.indpred, i.indrelid), '')
HAVING count(*) > 1
ORDER BY sum(pg_relation_size(ic.oid)) DESC
LIMIT 50;

-- @secao db_indices_invalidos escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, t.relname AS tabela, ic.relname AS indice, pg_relation_size(ic.oid) AS tamanho_bytes
FROM pg_index i
JOIN pg_class ic ON ic.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE NOT i.indisvalid
LIMIT 50;

-- @secao db_fk_sem_indice escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, t.relname AS tabela, k.conname AS fk,
       (SELECT string_agg(a.attname, ', ' ORDER BY x.ord) FROM unnest(k.conkey) WITH ORDINALITY x(attnum, ord) JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = x.attnum) AS colunas,
       k.confrelid::regclass::text AS referencia, pg_total_relation_size(t.oid) AS total_bytes
FROM pg_constraint k
JOIN pg_class t ON t.oid = k.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
WHERE k.contype = 'f' AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = k.conrelid
                  AND (i.indkey::int2[])[0:cardinality(k.conkey) - 1] @> k.conkey::int2[]
                  AND (i.indkey::int2[])[0:cardinality(k.conkey) - 1] <@ k.conkey::int2[])
ORDER BY pg_total_relation_size(t.oid) DESC
LIMIT 50;

-- @secao db_seq_scan escopo=banco
SELECT current_database() AS banco, s.schemaname AS esquema, s.relname AS tabela, s.seq_scan AS leituras_seq, s.seq_tup_read AS linhas_lidas_seq,
       COALESCE(s.idx_scan, 0) AS leituras_indice, s.n_live_tup AS linhas_vivas, pg_relation_size(s.relid) AS dados_bytes
FROM pg_stat_user_tables s
WHERE s.seq_scan > 100 AND s.n_live_tup > 10000 AND s.seq_tup_read > 10 * COALESCE(s.idx_tup_fetch, 0)
ORDER BY s.seq_tup_read DESC
LIMIT 25;

-- @secao db_sequencias escopo=banco
SELECT current_database() AS banco, s.schemaname AS esquema, s.sequencename AS sequencia, s.data_type::text AS tipo,
       s.last_value AS ultimo_valor, s.max_value AS valor_maximo,
       round(100.0 * s.last_value / NULLIF(s.max_value, 0), 1) AS pct_usado
FROM pg_sequences s
WHERE s.last_value IS NOT NULL AND s.increment_by > 0 AND s.last_value > 0.5 * s.max_value
ORDER BY 7 DESC
LIMIT 50;

-- @secao db_colunas_int_sequencia escopo=banco
SELECT current_database() AS banco, n.nspname AS esquema, c.relname AS tabela, a.attname AS coluna, format_type(a.atttypid, a.atttypmod) AS tipo,
       sq.last_value AS ultimo_valor, round(100.0 * sq.last_value / 2147483647, 1) AS pct_usado
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_depend d ON d.refobjid = c.oid AND d.refobjsubid = a.attnum AND d.deptype IN ('a', 'i')
JOIN pg_class sc ON sc.oid = d.objid AND sc.relkind = 'S'
JOIN pg_sequences sq ON sq.schemaname = (SELECT nspname FROM pg_namespace WHERE oid = sc.relnamespace) AND sq.sequencename = sc.relname
WHERE a.atttypid = 'int4'::regtype AND sq.last_value > 0.5 * 2147483647
ORDER BY 7 DESC
LIMIT 50;
