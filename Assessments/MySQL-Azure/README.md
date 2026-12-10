# Assessment MySQL – Azure Database for MySQL (Flexible Server)

Mesmo padrão dos assessments SQL Server e Hyper-V da Solo Network: papel timbrado Solo, guias, resumo executivo, pontos de atenção e checklist.
Gera **um HTML por servidor** e um `.json` com os dados brutos da coleta.

| Arquivo | O que é |
|---|---|
| `Gerar-AssessmentMySQLAzure.ps1` | Coleta (Azure CLI + banco) e gera o HTML. Somente leitura. |
| `MySQL_Assessment_Coleta.sql` | Consultas de coleta no MySQL (só `SELECT`/`SHOW`), executadas pelo `.ps1`. Pode ser rodado sozinho no Workbench. |

## O que o relatório traz

- **Alerta de fim de suporte do MySQL 8.0** (capa e guia própria): datas do aviso do portal (31/12/2026, cobrança de suporte estendido a partir de 01/01/2027), da política publicada pela Microsoft (31/01/2027) e o fim do suporte estendido (31/05/2029); prontidão para o **upgrade para 8.4** e roteiro.
- **Plataforma Azure:** SKU, vCores, storage, IOPS, auto-grow, backup (retenção, geo-redundância), HA, réplicas, janela de manutenção, diagnóstico, alertas, locks, Advisor, parâmetros alterados e gráficos de CPU, memória, IO, conexões e storage (Azure Monitor, 7 dias).
- **Segurança:** acesso público/privado, regras de firewall (internet inteira, “serviços do Azure”, faixas amplas), TLS obrigatório e versões, conexões sem TLS, auditoria, Defender, Entra ID, contas (senha em branco, `mysql_native_password`, privilégios amplos).
- **Bancos:** tamanhos, objetos, engines, tabelas sem PK, tabelas MyISAM, fragmentação, AUTO_INCREMENT perto do limite, utf8mb3 e **WordPress** (tamanho do autoload e transients de cada site).
- **Desempenho:** buffer pool, temporárias em disco, conexões, top 25 consultas, full scans, índices não usados/redundantes, transações longas, log de erros.

## Como executar

### Opção 1 – Azure Cloud Shell (mais simples, nada para instalar)

1. Abra <https://shell.azure.com> (ou o ícone `>_` no portal) e escolha **PowerShell**.
2. Clique em **Gerenciar arquivos > Carregar** e envie os dois arquivos (`.ps1` e `.sql`).
3. Rode:
   ```powershell
   ./Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -Cliente "Solo Network"
   ```
4. Para cada servidor o script pede a **senha do administrador** (login mostrado na tela, ex.: `adminwordpress`). Enter sem senha pula a parte do banco daquele servidor.
5. Baixe os `Assessment_MySQL_*.html` (e os `Coleta_MySQL_*.json`) em **Gerenciar arquivos > Baixar**.

O Cloud Shell já vem com `az` (logado), PowerShell e o cliente `mysql`. Ele conecta nos servidores como um serviço do Azure: funciona quando o servidor tem a opção “Permitir acesso público de qualquer serviço do Azure”. Se não tiver, o relatório sai só com os dados de plataforma e a coleta do banco deve ser feita pela opção 2.

### Opção 2 – No seu computador (Windows)

Pré-requisitos: [Azure CLI](https://aka.ms/installazurecliwindows), [MySQL Workbench](https://dev.mysql.com/downloads/workbench/) (o script usa o `mysql.exe` que vem com ele) e o seu IP liberado no firewall do servidor.

```powershell
az login
.\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -Cliente "Solo Network" -Abrir
```

### Variações

```powershell
# Só um servidor
.\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -Servidores mysql-aplexwordpress-prod
# Mesma senha para todos os servidores
.\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -MesmaSenha
# Só plataforma (não conecta no banco)
.\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -SemBanco
# Regerar o HTML a partir do .json (sem acessar Azure nem banco)
.\Gerar-AssessmentMySQLAzure.ps1 -ArquivoColeta .\Coleta_MySQL_mysql-aplexwordpress-prod_20261210_1030.json
```

Se o Windows bloquear o script: `Set-ExecutionPolicy -Scope Process Bypass` na mesma janela.

## Observações

- **Somente leitura:** não altera nada no Azure nem no MySQL. Permissão mínima no Azure: Leitor na assinatura.
- **Senha do admin:** se não souber, confirme com quem administra o site. **Não** use “Redefinir a senha” do portal só para o assessment: se o WordPress usa esse login, o site cai.
- Contadores de desempenho do MySQL são acumulados desde o último reinício (informado no relatório).
- As datas do ciclo de vida podem ser ajustadas pelos parâmetros `-FimSuportePadrao80`, `-FimSuportePadrao80Doc` e `-FimSuporteEstendido80`. Fontes: [política de versões](https://learn.microsoft.com/azure/mysql/concepts-version-policy) e [upgrade de versão principal](https://learn.microsoft.com/azure/mysql/flexible-server/how-to-upgrade).
- Validado com Azure CLI simulado e um MySQL 8.0 real (Ubuntu). Ainda falta a primeira execução real na assinatura.
