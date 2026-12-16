# Assessment PostgreSQL – Azure Database for PostgreSQL (Flexible Server)

Mesmo padrão dos assessments SQL Server, Hyper-V e MySQL da Solo Network: papel timbrado Solo, guias, resumo executivo, pontos de atenção e checklist.
Gera **um HTML por servidor** e um `.json` com os dados brutos da coleta.

| Arquivo | O que é |
|---|---|
| `Gerar-AssessmentPostgreSQLAzure.ps1` | Coleta (Azure CLI + banco) e gera o HTML. Somente leitura. |
| `PostgreSQL_Assessment_Coleta.sql` | Consultas de coleta no PostgreSQL (só `SELECT`), executadas pelo `.ps1` no banco `postgres` e em cada banco de usuário. Cada seção também pode ser rodada sozinha no DBeaver. |

## O que o relatório traz

- **Ciclo de vida da versão no Azure** (capa e guia própria): fim do suporte padrão, início da cobrança do suporte estendido e fim do suporte estendido, com roteiro de upgrade de versão principal (in-place) e prontidão (réplicas, slots lógicos, extensões, índices inválidos, senhas MD5).
- **Plataforma Azure:** SKU, vCores, storage, IOPS, auto-grow, backup (retenção, geo-redundância), HA, réplicas, janela de manutenção, diagnóstico, alertas, locks, Advisor, PgBouncer integrado, parâmetros alterados e gráficos de CPU, memória, IOPS, conexões e storage (Azure Monitor, 7 dias).
- **Segurança:** acesso público/privado, regras de firewall (internet inteira, “serviços do Azure”, faixas amplas), TLS obrigatório e versão mínima, conexões sem TLS, `password_encryption` (MD5 x SCRAM), Entra ID, pgaudit, log de conexões, Defender, roles com papel de administrador / CREATEROLE, `CREATE` no schema public.
- **Bancos:** tamanhos, objetos, extensões (e atualizações disponíveis), schemas, maiores tabelas, tuplas mortas / autovacuum, idade de transação (wraparound), tabelas sem PK, sequências perto do limite, large objects.
- **Desempenho:** cache hit, conexões x `max_connections`, sessões *idle in transaction* e longas, bloqueios, deadlocks, arquivos temporários, checkpoints forçados, slots inativos retendo WAL, top 25 consultas (`pg_stat_statements`), índices sem uso / duplicados / inválidos, FKs sem índice, varreduras sequenciais.

## Como executar

### Opção 1 – No seu computador (Windows) – recomendada quando o DBeaver já conecta

Se o DBeaver do seu computador já abre os servidores, o firewall do Azure já libera o seu IP e o script também vai conseguir.

Pré-requisitos (uma vez só):

1. **Azure CLI:** <https://aka.ms/installazurecliwindows>
2. **psql** (cliente de linha de comando do PostgreSQL, versão 12 ou superior). O DBeaver não traz o psql. Opções:
   - Instalador do PostgreSQL da EDB (<https://www.enterprisedb.com/downloads/postgres-postgresql-downloads>): na tela de componentes marque **só “Command Line Tools”**; ou
   - pgAdmin 4 (traz o `psql.exe` em `runtime`).
   O script procura o psql sozinho no PATH, em `C:\Program Files\PostgreSQL\*\bin` e no pgAdmin 4. Se estiver em outro lugar: `-PsqlExe "C:\caminho\psql.exe"`.

Execução (PowerShell, na pasta dos dois arquivos):

```powershell
az login
.\Gerar-AssessmentPostgreSQLAzure.ps1 -Assinatura "<nome da assinatura>" -Cliente "<cliente>" -Abrir
```

Para cada servidor o script pede a **senha do administrador** (o login aparece na tela). Enter sem senha pula a parte do banco daquele servidor.

### Opção 2 – Azure Cloud Shell (nada para instalar)

1. Abra <https://shell.azure.com> e escolha **PowerShell**.
2. **Gerenciar arquivos > Carregar** e envie os dois arquivos (`.ps1` e `.sql`).
3. `./Gerar-AssessmentPostgreSQLAzure.ps1 -Assinatura "<nome da assinatura>" -Cliente "<cliente>"`
4. Baixe os `Assessment_PostgreSQL_*.html` (e os `.json`) em **Gerenciar arquivos > Baixar**.

O Cloud Shell já tem `az` (logado), PowerShell e `psql`, mas conecta no banco como um serviço do Azure: só funciona se o servidor tiver “Permitir acesso público de qualquer serviço do Azure”. Se não tiver, o relatório sai só com os dados de plataforma; use a opção 1.

### Variações

```powershell
# Só alguns servidores
.\Gerar-AssessmentPostgreSQLAzure.ps1 -Servidores aigovernance-prd-postgresql-server, cloudsailor-prd-postgresql-server
# Outro usuário do banco (ex.: o mesmo que está salvo no DBeaver)
.\Gerar-AssessmentPostgreSQLAzure.ps1 -Servidores cloudsailor-prd-postgresql-server -Usuario portaladmin
# Login com a sua conta Microsoft Entra (servidor com autenticação Entra e você cadastrado como admin Entra)
.\Gerar-AssessmentPostgreSQLAzure.ps1 -EntraId -Usuario "voce@empresa.com.br"
# Mesma senha para todos os servidores
.\Gerar-AssessmentPostgreSQLAzure.ps1 -MesmaSenha
# Só plataforma (não conecta no banco)
.\Gerar-AssessmentPostgreSQLAzure.ps1 -SemBanco
# Só alguns bancos
.\Gerar-AssessmentPostgreSQLAzure.ps1 -Bancos portaladmin, keycloak
# Regerar o HTML a partir do .json (sem acessar Azure nem banco)
.\Gerar-AssessmentPostgreSQLAzure.ps1 -ArquivoColeta .\Coleta_PostgreSQL_<servidor>_<data>.json
```

Se o Windows bloquear o script: `Set-ExecutionPolicy -Scope Process Bypass` na mesma janela.

## Observações

- **Somente leitura:** não altera nada no Azure nem no PostgreSQL. A sessão do banco abre com `default_transaction_read_only=on` e `statement_timeout` de 2 minutos. Permissão mínima no Azure: Leitor na assinatura.
- **Usuário do banco:** o ideal é o administrador do servidor (membro de `azure_pg_admin`). Com um usuário comum a coleta funciona, mas o texto das consultas de outros usuários e alguns bancos podem não aparecer (fica registrado em “Observações da coleta”).
- **Senha do admin:** se não souber, confirme com quem administra a aplicação. **Não** use “Redefinir senha” do portal só para o assessment: se alguma aplicação usa esse login, ela cai.
- Estatísticas de uso (índices, tabelas, consultas) são acumuladas desde o último reinício / reset (informado no relatório).
- Datas do ciclo de vida: tabela `$CicloPg` no início do script. Fontes: [política de versões](https://learn.microsoft.com/azure/postgresql/configure-maintain/concepts-version-policy), [suporte estendido](https://learn.microsoft.com/azure/postgresql/configure-maintain/extended-support) (consultadas em 16/12/2026).
- Validado com Azure CLI simulado e um PostgreSQL 16 real com TLS (Ubuntu). Ainda falta a primeira execução real no Azure.
