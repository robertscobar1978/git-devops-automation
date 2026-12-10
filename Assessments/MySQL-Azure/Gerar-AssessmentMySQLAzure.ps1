<#
.SYNOPSIS
    MySQL Assessment v1 (Solo Network) para Azure Database for MySQL - Flexible Server.
    Coleta somente leitura (plataforma Azure + banco de dados) e gera um relatório HTML por servidor no padrão Solo.

.DESCRIPTION
    Plataforma (Azure CLI, precisa de 'az login' com permissão de leitura na assinatura):
      - SKU, camada, vCores, storage, IOPS, crescimento automático, versão e estado.
      - Backup (retenção, geo-redundância, backups existentes), alta disponibilidade e réplicas.
      - Rede (acesso público/privado, VNet, regras de firewall), janela de manutenção.
      - Parâmetros do servidor (valores alterados do padrão), administrador Microsoft Entra, Defender.
      - Configurações de diagnóstico, alertas de métricas, bloqueios de recurso, Azure Advisor.
      - Métricas do Azure Monitor (CPU, memória, IO, storage, conexões) dos últimos N dias.
    Banco de dados (cliente mysql, usuário administrador do servidor; opcional):
      - Executa as seções de MySQL_Assessment_Coleta.sql (somente SELECT/SHOW).
      - Variáveis, status, bancos e tamanhos, engines, tabelas sem PK, usuários e privilégios, TLS das conexões,
        top queries (performance_schema), índices não usados/redundantes, auto increment, log de erros, WordPress (autoload).
    Relatório: alerta de fim do suporte padrão do MySQL 8.0 no Azure e prontidão para o upgrade para 8.4.

    Nenhuma configuração do Azure ou do MySQL é alterada.
    Além do HTML, grava um arquivo .json com os dados brutos da coleta (pode ser reprocessado com -ArquivoColeta).

.EXAMPLE
    # Todos os servidores MySQL Flexible da assinatura (pede a senha do admin de cada servidor; Enter pula o banco)
    .\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -Cliente "Solo Network"

.EXAMPLE
    # Só um servidor, mesma senha para todos, abre o relatório no final
    .\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -Servidores mysql-aplexwordpress-prod -Abrir

.EXAMPLE
    # Só dados de plataforma (sem conectar no banco)
    .\Gerar-AssessmentMySQLAzure.ps1 -Assinatura "Azure - PROD" -SemBanco

.EXAMPLE
    # Regerar o HTML a partir de um .json de coleta já existente
    .\Gerar-AssessmentMySQLAzure.ps1 -ArquivoColeta .\Coleta_MySQL_mysql-aplexwordpress-prod_20261210_1030.json
#>
[CmdletBinding()]
param(
    # Nome ou ID da assinatura. Vazio = assinatura atual do 'az account show'.
    [string]$Assinatura = '',

    # Filtra por grupo de recursos (opcional).
    [string]$GrupoRecursos = '',

    # Nomes dos servidores a avaliar (opcional). Vazio = todos os MySQL Flexible Server da assinatura.
    [string[]]$Servidores = @(),

    [string]$Cliente = '',

    [string]$PastaSaida = (Get-Location).Path,

    # Script SQL de coleta. Padrão: MySQL_Assessment_Coleta.sql na mesma pasta deste script.
    [string]$ArquivoSql = '',

    # Caminho do cliente mysql (mysql.exe). Vazio = procura no PATH, no MySQL Workbench e no MySQL Server.
    [string]$MySqlExe = '',

    # Usuário para conectar no banco. Vazio = administrador do servidor (administratorLogin).
    [string]$Usuario = '',

    # Pede a senha uma vez e usa para todos os servidores.
    [switch]$MesmaSenha,

    # Não conecta no banco: só dados de plataforma (Azure).
    [switch]$SemBanco,

    # Janela (dias) das métricas do Azure Monitor.
    [int]$DiasMetricas = 7,

    # Gera o HTML a partir de arquivos .json de coleta (não acessa Azure nem banco).
    [string[]]$ArquivoColeta = @(),

    # Datas do ciclo de vida do MySQL 8.0 no Azure (ajustáveis se a Microsoft mudar).
    [string]$FimSuportePadrao80 = '2026-12-31',
    [string]$FimSuportePadrao80Doc = '2027-01-31',
    [string]$FimSuporteEstendido80 = '2029-05-31',

    # Abre o relatório no navegador ao final.
    [switch]$Abrir
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$Script:Versao  = 'MySQL Azure Assessment v1'
$Script:CI      = [Globalization.CultureInfo]::GetCultureInfo('pt-BR')
$Script:Agora   = Get-Date
$Script:Checks  = New-Object System.Collections.Generic.List[object]
$Script:Notas   = New-Object System.Collections.Generic.List[object]
$Script:SecN    = 0
$Script:Volumes = @()
$Script:SistemaDb = @('mysql', 'sys', 'performance_schema', 'information_schema')

# =================================================================================================
#  Funções auxiliares (mesmo padrão visual dos assessments SQL Server e Hyper-V)
# =================================================================================================
function Esc([object]$s) { if ($null -eq $s) { return '' }; [System.Net.WebUtility]::HtmlEncode([string]$s) }

function Num($v, [int]$d = 0) {
    if ($null -eq $v -or "$v" -eq '') { return '' }
    try { ([double]$v).ToString('N' + $d, $Script:CI) } catch { [string]$v }
}

function Bytes($b, [int]$d = 1) {
    if ($null -eq $b -or "$b" -eq '') { return '' }
    $b = [double]$b
    if ($b -ge 1TB) { return (Num ($b / 1TB) 2) + ' TB' }
    if ($b -ge 1GB) { return (Num ($b / 1GB) $d) + ' GB' }
    if ($b -ge 1MB) { return (Num ($b / 1MB) 0) + ' MB' }
    return (Num ($b / 1KB) 0) + ' KB'
}

function Dt($d) {
    if (-not $d) { return '' }
    try { ([datetime]$d).ToString('dd/MM/yyyy HH:mm') } catch { [string]$d }
}

function Span($ts) {
    if ($null -eq $ts) { return '' }
    $ts = [timespan]$ts
    if ($ts.TotalSeconds -le 0) { return '' }
    if ($ts.Days -gt 0) { return ('{0} d {1} h' -f $ts.Days, $ts.Hours) }
    return ('{0} h {1} min' -f $ts.Hours, $ts.Minutes)
}

function SN($b) { if ($b) { 'SIM' } else { 'NÃO' } }

function Pct($parte, $total) { if (-not $total) { return 0 }; [math]::Round(100.0 * $parte / $total, 1) }

# Primeiro valor não nulo entre as propriedades informadas.
function PV($o, [string[]]$nomes) {
    if ($null -eq $o) { return $null }
    foreach ($n in $nomes) {
        $p = $o.PSObject.Properties[$n]
        if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    }
    return $null
}

function Nota([string]$secao, [string]$msg) {
    $Script:Notas.Add([pscustomobject]@{ 'Seção' = $secao; 'Mensagem' = $msg })
}

# Executa um bloco de coleta; qualquer erro vira observação da coleta e o relatório continua.
function Coletar([string]$secao, [scriptblock]$bloco) {
    $ErrorActionPreference = 'Stop'
    try { return (& $bloco) }
    catch { Nota $secao $_.Exception.Message; return $null }
}

function Passo([string]$t) { Write-Host ('  - ' + $t) -ForegroundColor DarkGray }

# Area = guia do relatório; Status = CRIT | WARN | OK | INFO
function Add-Check([string]$Area, [string]$Cat, [string]$Ind, $Val, [string]$Status, [string]$Obs) {
    $Script:Checks.Add([pscustomobject]@{ Area = $Area; Cat = $Cat; Ind = $Ind; Val = [string]$Val; Status = $Status; Obs = $Obs })
}

function Badge([string]$st, [string]$txt) {
    $cls = switch ($st) { 'CRIT' { 'crit' } 'WARN' { 'warn' } 'OK' { 'ok' } default { 'info' } }
    if (-not $txt) { $txt = switch ($st) { 'CRIT' { 'CRÍTICO' } 'WARN' { 'ATENÇÃO' } 'OK' { 'OK' } default { 'INFO' } } }
    '<span class="b ' + $cls + '">' + (Esc $txt) + '</span>'
}

# Tabela genérica a partir de objetos. $Num = colunas numéricas, $Raw = colunas com HTML pronto, $Wide = texto longo.
function Tbl($rows, [string[]]$Cols, [string[]]$Num = @(), [string[]]$Raw = @(), [string[]]$Wide = @(), [switch]$Data) {
    $rows = @($rows | Where-Object { $null -ne $_ })
    if ($rows.Count -eq 0) { return '<p class="empty">Nenhum registro.</p>' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="tw"><table' + $(if ($Data) { ' class="data"' } else { '' }) + '><thead><tr>')
    foreach ($c in $Cols) { [void]$sb.Append('<th>' + (Esc $c) + '</th>') }
    [void]$sb.Append('</tr></thead><tbody>')
    foreach ($r in $rows) {
        [void]$sb.Append('<tr>')
        foreach ($c in $Cols) {
            $v = $r.$c
            $cls = @()
            if ($Num -contains $c) { $cls += 'n' }
            if ($Wide -contains $c) { $cls += 'w' }
            $td = if ($cls.Count) { '<td class="' + ($cls -join ' ') + '">' } else { '<td>' }
            if ($Raw -contains $c) { [void]$sb.Append($td + [string]$v + '</td>') }
            else { [void]$sb.Append($td + (Esc $v) + '</td>') }
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table></div>')
    $sb.ToString()
}

# Tabela vertical propriedade/valor.
function KV($pares) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="tw"><table class="data kv"><thead><tr><th>Propriedade</th><th>Valor</th></tr></thead><tbody>')
    foreach ($k in $pares.Keys) { [void]$sb.Append('<tr><th>' + (Esc $k) + '</th><td>' + (Esc $pares[$k]) + '</td></tr>') }
    [void]$sb.Append('</tbody></table></div>')
    $sb.ToString()
}

function Det([string]$num, [string]$titulo, [string]$desc, [string]$html, $qtd) {
    $Script:SecN++
    $c = if ($null -eq $qtd) { '' } elseif ($qtd -is [string]) { $qtd } elseif ($qtd -eq 1) { '1 registro' } else { "$qtd registros" }
    $d = if ($desc) { '<p class="desc">' + (Esc $desc) + '</p>' } else { '' }
    '<details id="s' + $Script:SecN + '" open="open"><summary><span class="g">' + $num + '</span>' + (Esc $titulo) +
    '<span class="c">' + (Esc $c) + '</span></summary>' + $d + $html + '</details>'
}

# Barras horizontais: itens com N (nome), P (0-100), C (classe ok/warn/crit/db) e T (texto à direita).
function Bars($itens) {
    $itens = @($itens)
    if ($itens.Count -eq 0) { return '<p class="empty">Sem dados.</p>' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="hb">')
    foreach ($i in $itens) {
        $p = [math]::Max([double]0, [math]::Min([double]100, [math]::Round([double]$i.P)))
        [void]$sb.Append('<span class="n" title="' + (Esc $i.N) + '">' + (Esc $i.N) + '</span><div class="bar"><i class="' + $i.C +
            '" style="width:' + $p + '%">' + $p + '</i></div><span class="t">' + (Esc $i.T) + '</span>')
    }
    [void]$sb.Append('</div>')
    $sb.ToString()
}

function Card([string]$titulo, [string]$html) { '<div class="card"><h3>' + (Esc $titulo) + '</h3>' + $html + '</div>' }

function Kpi([string]$k, [string]$v, [string]$s) {
    '<div class="kpi"><span class="k">' + (Esc $k) + '</span><span class="v">' + (Esc $v) + '</span><span class="s">' + (Esc $s) + '</span></div>'
}

function ChecksArea([string]$area) {
    $c = @($Script:Checks | Where-Object { $_.Area -eq $area })
    if ($c.Count -eq 0) { return '' }
    $rows = foreach ($x in $c) {
        [pscustomobject]@{ 'Indicador' = $x.Ind; 'Valor' = $x.Val; 'Status' = (Badge $x.Status); 'Observação' = $x.Obs }
    }
    '<div class="sub-h">Verificações desta área</div>' + (Tbl $rows 'Indicador', 'Valor', 'Status', 'Observação' -Num 'Valor' -Raw 'Status')
}

function Ferramentas { '<div class="sub-h">Detalhamento técnico</div><div class="tools"><button onclick="tg(true)" type="button">Expandir tudo</button><button onclick="tg(false)" type="button">Recolher tudo</button></div>' }

# Valor por caminho ("a.b.c") em objetos do az (PSCustomObject) ou hashtables.
function G($o, [string]$caminho) {
    foreach ($p in $caminho.Split('.')) {
        if ($null -eq $o) { return $null }
        if ($o -is [System.Collections.IDictionary]) { $o = $o[$p] }
        else { $pp = $o.PSObject.Properties[$p]; if ($pp) { $o = $pp.Value } else { return $null } }
    }
    return $o
}

function Int($v) { if ($null -eq $v -or "$v" -eq '') { return 0 }; try { return [double]$v } catch { return 0 } }

function Ativo($v) { "$v" -match '^(?i)(on|1|true|enabled|yes|sim)$' }

function Lista($v) { if ($null -eq $v) { return @() }; return @($v | Where-Object { $null -ne $_ }) }

# Executa o Azure CLI e devolve o JSON convertido. Erro vira exceção (tratada por Coletar).
function Invoke-Az([string[]]$a) {
    $err = [IO.Path]::GetTempFileName()
    try {
        $out = & $Script:AzExe @a --only-show-errors -o json 2> $err
        if ($LASTEXITCODE -ne 0) {
            $m = (Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue)
            throw ('az ' + (($a | Select-Object -First 4) -join ' ') + ': ' + ("$m".Trim() -replace '\s+', ' '))
        }
        $txt = (@($out) -join "`n").Trim()
        if (-not $txt) { return $null }
        return ($txt | ConvertFrom-Json)
    } finally { Remove-Item -LiteralPath $err -ErrorAction SilentlyContinue }
}

# Desfaz o escape do modo --batch do cliente mysql (\n, \t, \\, \0).
function Unesc([string]$s) {
    if ($s.IndexOf('\') -lt 0) { return $s }
    [regex]::Replace($s, '\\(.)', [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        switch -CaseSensitive ($m.Groups[1].Value) { 'n' { "`n" } 't' { "`t" } '0' { '' } 'r' { "`r" } default { $m.Groups[1].Value } }
    })
}

# Executa um comando SQL no cliente mysql e devolve as linhas como objetos.
function Invoke-MySql([string]$cnf, [string]$sql) {
    $err = [IO.Path]::GetTempFileName()
    try {
        $a = @("--defaults-extra-file=$cnf", '--batch', '--default-character-set=utf8mb4', '--connect-timeout=20') + $Script:SslArgs
        $out = $sql | & $Script:MySqlExe @a 2> $err
        if ($LASTEXITCODE -ne 0) {
            $m = (Get-Content -LiteralPath $err -ErrorAction SilentlyContinue | Where-Object { $_ -notmatch 'Using a password|insecure' }) -join ' '
            throw ("$m".Trim())
        }
        $linhas = @($out | ForEach-Object { "$_".TrimEnd("`r") })
        if ($linhas.Count -eq 0 -or -not $linhas[0]) { return @() }
        $cab = $linhas[0].Split("`t")
        $res = New-Object System.Collections.Generic.List[object]
        for ($i = 1; $i -lt $linhas.Count; $i++) {
            $f = $linhas[$i].Split("`t")
            $o = [ordered]@{}
            for ($c = 0; $c -lt $cab.Count; $c++) {
                $v = if ($c -lt $f.Count) { $f[$c] } else { '' }
                $o[$cab[$c]] = if ($v -ceq 'NULL') { $null } else { Unesc $v }
            }
            $res.Add([pscustomobject]$o)
        }
        return , $res.ToArray()
    } finally { Remove-Item -LiteralPath $err -ErrorAction SilentlyContinue }
}

function Find-MySql {
    if ($MySqlExe) { if (Test-Path -LiteralPath $MySqlExe) { return (Resolve-Path -LiteralPath $MySqlExe).Path }; Write-Warning "mysql não encontrado em $MySqlExe"; return $null }
    $c = Get-Command mysql -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    foreach ($b in $bases) {
        foreach ($pad in 'MySQL\MySQL Workbench*\mysql.exe', 'MySQL\MySQL Server*\bin\mysql.exe', 'MySQL\MySQL Shell*\bin\mysql.exe') {
            $f = Get-ChildItem -Path (Join-Path $b $pad) -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
            if ($f) { return $f.FullName }
        }
    }
    return $null
}

function Senha-Texto($sec) { if (-not $sec -or $sec.Length -eq 0) { return '' }; (New-Object System.Management.Automation.PSCredential 'x', $sec).GetNetworkCredential().Password }

function Opcao-Cnf([string]$v) { '"' + ($v -replace '\\', '\\' -replace '"', '\"') + '"' }

# vCores e memória (GiB) a partir do nome do SKU (Standard_D2ads_v5, Standard_B1ms, Standard_E4ds_v4...).
function Sku-Recursos([string]$sku) {
    $b = @{ 'B1s' = @(1, 1); 'B1ms' = @(1, 2); 'B2s' = @(2, 4); 'B2ms' = @(2, 8); 'B4ms' = @(4, 16); 'B8ms' = @(8, 32); 'B12ms' = @(12, 48); 'B16ms' = @(16, 64); 'B20ms' = @(20, 80) }
    $n = $sku -replace '^Standard_', ''
    if ($b.ContainsKey($n)) { return @{ VCores = $b[$n][0]; MemGB = $b[$n][1] } }
    if ($n -match '^([DE])(\d+)') {
        $v = [int]$Matches[2]
        return @{ VCores = $v; MemGB = $(if ($Matches[1] -eq 'D') { 4 * $v } else { 8 * $v }) }
    }
    return @{ VCores = $null; MemGB = $null }
}

# =================================================================================================
#  Coleta de um servidor
# =================================================================================================
function Coletar-Servidor($s, $conta, [string]$senha, $secoes) {
    $Script:Notas = New-Object System.Collections.Generic.List[object]
    $n = $s.name; $g = $s.resourceGroup; $id = $s.id
    if (-not $g -and $id -match '/resourceGroups/([^/]+)/') { $g = $Matches[1] }
    Write-Host ''
    Write-Host "Servidor $n ($g)" -ForegroundColor Cyan

    $D = [ordered]@{
        Versao = $Script:Versao; ColetadoEm = $Script:Agora.ToString('yyyy-MM-ddTHH:mm:ss'); Cliente = $Cliente
        Assinatura = [ordered]@{ Id = $conta.id; Nome = $conta.name; Tenant = $conta.tenantId }
        Servidor = $s; DiasMetricas = $DiasMetricas
        Ciclo = [ordered]@{ FimPadrao80 = $FimSuportePadrao80; FimPadrao80Doc = $FimSuportePadrao80Doc; FimEstendido80 = $FimSuporteEstendido80 }
    }
    Passo 'Parâmetros do servidor'
    $D.Parametros = @(Coletar 'Parâmetros do servidor' { Invoke-Az @('mysql', 'flexible-server', 'parameter', 'list', '-g', $g, '-s', $n) } |
        ForEach-Object { $_ } | Select-Object name, value, defaultValue, source, isConfigPendingRestart, isReadOnly)
    Passo 'Firewall, Entra ID, réplicas e backups'
    $D.Firewall  = @(Coletar 'Regras de firewall' { Invoke-Az @('mysql', 'flexible-server', 'firewall-rule', 'list', '-g', $g, '-n', $n) } | Where-Object { $null -ne $_ } | Select-Object name, startIpAddress, endIpAddress)
    $D.AdAdmins  = @(Coletar 'Administrador Microsoft Entra' { Invoke-Az @('mysql', 'flexible-server', 'ad-admin', 'list', '-g', $g, '-s', $n) } | Where-Object { $null -ne $_ } | Select-Object login, administratorType, identityResourceId)
    $D.Replicas  = @(Coletar 'Réplicas de leitura' { Invoke-Az @('mysql', 'flexible-server', 'replica', 'list', '-g', $g, '--name', $n) } | Where-Object { $null -ne $_ } | Select-Object name, location, state, replicationRole, version)
    $D.Backups   = @(Coletar 'Backups' { Invoke-Az @('mysql', 'flexible-server', 'backup', 'list', '-g', $g, '-n', $n) } | Where-Object { $null -ne $_ } |
        Select-Object name, backupType, completedTime, source | Sort-Object { "$($_.completedTime)" } -Descending | Select-Object -First 40)
    $atp = Coletar 'Microsoft Defender (ATP)' { Invoke-Az @('mysql', 'flexible-server', 'advanced-threat-protection-setting', 'show', '-g', $g, '-n', $n) }
    $D.Atp = if ($atp) { "$(PV $atp 'state')" } else { '' }
    Passo 'Diagnóstico, alertas, bloqueios e Advisor'
    $diag = Coletar 'Configurações de diagnóstico' { Invoke-Az @('monitor', 'diagnostic-settings', 'list', '--resource', $id) }
    if ($diag -and $diag.PSObject.Properties['value']) { $diag = $diag.value }
    $D.Diagnostico = @($diag | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{ name = $_.name; workspace = $_.workspaceId; storage = $_.storageAccountId; eventhub = $_.eventHubAuthorizationRuleId
                logs = (@($_.logs | Where-Object { $_.enabled } | ForEach-Object { if ($_.category) { $_.category } else { $_.categoryGroup } }) -join ', ') }
        })
    $D.Alertas = @(Coletar 'Alertas de métricas' { Invoke-Az @('monitor', 'metrics', 'alert', 'list', '-g', $g) } | Where-Object { $null -ne $_ } |
        Where-Object { @($_.scopes) -contains $id -or (@($_.scopes) | Where-Object { "$_" -ieq $id }) } |
        ForEach-Object { [pscustomobject]@{ name = $_.name; enabled = $_.enabled; severity = $_.severity; description = $_.description
                criterios = (@($_.criteria.allOf | ForEach-Object { "$($_.metricName) $($_.operator) $($_.threshold)" }) -join '; ') } })
    $D.Locks = @(Coletar 'Bloqueios de recurso' { Invoke-Az @('lock', 'list', '-g', $g) } | Where-Object { $null -ne $_ } | Select-Object name, level, notes, id)
    $D.Advisor = @(Coletar 'Azure Advisor' { Invoke-Az @('advisor', 'recommendation', 'list', '--ids', $id) } | Where-Object { $null -ne $_ } |
        ForEach-Object { [pscustomobject]@{ categoria = $_.category; impacto = $_.impact; problema = (G $_ 'shortDescription.problem'); solucao = (G $_ 'shortDescription.solution') } })

    Passo "Métricas do Azure Monitor ($DiasMetricas dias)"
    $fim = (Get-Date).ToUniversalTime(); $ini = $fim.AddDays(-$DiasMetricas)
    $nomes = @('cpu_percent', 'memory_percent', 'io_consumption_percent', 'storage_percent', 'storage_used', 'active_connections', 'aborted_connections', 'Queries', 'Slow_queries')
    if ("$(G $s 'sku.tier')" -eq 'Burstable') { $nomes += 'cpu_credits_remaining' }
    if ("$(G $s 'replicationRole')" -match 'Replica') { $nomes += 'replication_lag' }
    $D.Metricas = [ordered]@{}
    foreach ($m in $nomes) {
        $r = Coletar "Métrica $m" { Invoke-Az @('monitor', 'metrics', 'list', '--resource', $id, '--metric', $m, '--interval', 'PT1H',
                '--start-time', $ini.ToString('yyyy-MM-ddTHH:mm:ssZ'), '--end-time', $fim.ToString('yyyy-MM-ddTHH:mm:ssZ'), '--aggregation', 'Average', 'Maximum', 'Total') }
        if (-not $r) { continue }
        $pts = @(G $r 'value' | Select-Object -First 1 | ForEach-Object { G $_ 'timeseries' } | Select-Object -First 1 | ForEach-Object { G $_ 'data' } | ForEach-Object {
                [pscustomobject]@{ t = "$(G $_ 'timeStamp')"; a = (G $_ 'average'); m = (G $_ 'maximum'); s = (G $_ 'total') } })
        $D.Metricas[$m] = $pts
    }

    # --- Banco de dados
    $D.Db = [ordered]@{}; $D.Wordpress = @()
    if ($SemBanco) { $D.DbStatus = 'Não coletado (opção -SemBanco).' }
    elseif (-not $Script:MySqlExe) { $D.DbStatus = 'Não coletado: cliente mysql não encontrado (instale o MySQL Workbench ou informe -MySqlExe).' }
    elseif (-not $senha) { $D.DbStatus = 'Não coletado: senha não informada.' }
    else {
        $usr = if ($Usuario) { $Usuario } else { "$($s.administratorLogin)" }
        $cnf = [IO.Path]::GetTempFileName()
        try {
            $txt = "[client]`nhost=$(Opcao-Cnf $s.fullyQualifiedDomainName)`nport=3306`nuser=$(Opcao-Cnf $usr)`npassword=$(Opcao-Cnf $senha)`n"
            [IO.File]::WriteAllText($cnf, $txt, (New-Object System.Text.UTF8Encoding($false)))
            Passo "Banco de dados ($usr@$($s.fullyQualifiedDomainName))"
            $ok = $true
            try { $D.Db['versao'] = Invoke-MySql $cnf $secoes['versao'] }
            catch { $ok = $false; $D.DbStatus = "Não coletado: falha ao conectar ($($_.Exception.Message))"; Nota 'Banco de dados' $D.DbStatus }
            if ($ok) {
                foreach ($k in $secoes.Keys) {
                    if ($k -eq 'versao') { continue }
                    $r = Coletar "SQL: $k" { Invoke-MySql $cnf $secoes[$k] }
                    $D.Db[$k] = @($r)
                }
                foreach ($w in @($D.Db['wordpress_tabelas'])) {
                    if (-not $w) { continue }
                    $db = "$($w.banco)".Replace('`', '``'); $tb = "$($w.tabela)".Replace('`', '``')
                    $f = '`' + $db + '`.`' + $tb + '`'
                    $l1 = "$($w.banco)".Replace("'", "''"); $l2 = "$($w.tabela)".Replace("'", "''")
                    $al = "('yes','on','auto-on','auto')"
                    $q = "SELECT '$l1' AS banco, '$l2' AS tabela, (SELECT option_value FROM $f WHERE option_name='siteurl' LIMIT 1) AS siteurl, " +
                    "(SELECT option_value FROM $f WHERE option_name='db_version' LIMIT 1) AS db_version, COUNT(*) AS opcoes, " +
                    "SUM(autoload IN $al) AS autoload_qtd, ROUND(SUM(IF(autoload IN $al, LENGTH(option_value), 0)) / 1024, 1) AS autoload_kb, " +
                    "SUM(option_name LIKE '\_transient\_%' OR option_name LIKE '\_site\_transient\_%') AS transients FROM $f;"
                    $r = Coletar "WordPress $($w.banco).$($w.tabela)" { Invoke-MySql $cnf $q }
                    if ($r) { $D.Wordpress += @($r) }
                }
                $D.DbStatus = 'Coletado'
            }
        } finally { Remove-Item -LiteralPath $cnf -ErrorAction SilentlyContinue }
    }
    $D['Notas'] = $Script:Notas.ToArray()
    return $D
}

# =================================================================================================
#  Análise e geração do HTML (a partir dos dados brutos; também usado com -ArquivoColeta)
# =================================================================================================
function Resumo-Metrica($D, [string]$nome) {
    $pts = @(Lista (G $D.Metricas $nome))
    if ($pts.Count -eq 0) { return $null }
    $av = @($pts | Where-Object { $null -ne $_.a } | ForEach-Object { [double]$_.a })
    $mx = @($pts | Where-Object { $null -ne $_.m } | ForEach-Object { [double]$_.m })
    $tt = @($pts | Where-Object { $null -ne $_.s } | ForEach-Object { [double]$_.s })
    if ($av.Count -eq 0 -and $mx.Count -eq 0) { return $null }
    [pscustomobject]@{
        Media = $(if ($av.Count) { ($av | Measure-Object -Average).Average } else { $null })
        Max   = $(if ($mx.Count) { ($mx | Measure-Object -Maximum).Maximum } else { $null })
        Total = $(if ($tt.Count) { ($tt | Measure-Object -Sum).Sum } else { $null })
        Ultimo = $(if ($av.Count) { $av[-1] } else { $null })
        Pontos = $pts
    }
}

# Gráfico de linhas (média e máxima por hora). $escala = valor do topo (100 para %).
function Grafico($res, [string]$unid = '%', [double]$escala = 100) {
    if (-not $res) { return '<p class="empty">Sem dados de métrica.</p>' }
    $pts = @($res.Pontos)
    if ($escala -le 0) { $escala = [math]::Max([double]1, [double]$res.Max) * 1.1 }
    $W = 640; $H = 170; $x0 = 34; $y0 = 10; $gw = $W - $x0 - 8; $gh = $H - $y0 - 22
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="cpu"><svg viewBox="0 0 ' + $W + ' ' + $H + '" preserveAspectRatio="none">')
    foreach ($q in 0, 0.25, 0.5, 0.75, 1) {
        $y = ($y0 + $gh - $gh * $q).ToString('0.#', $inv)
        [void]$sb.Append('<line class="grid" x1="' + $x0 + '" x2="' + ($x0 + $gw) + '" y1="' + $y + '" y2="' + $y + '"/><text class="ax" x="' + ($x0 - 4) + '" y="' + $y + '" text-anchor="end" dy="3">' + (Num ($escala * $q) 0) + '</text>')
    }
    $n = [math]::Max([double]1, $pts.Count - 1)
    foreach ($campo in 'm', 'a') {
        $cl = if ($campo -eq 'a') { 'l-sql' } else { 'l-oth' }
        $ls = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $pts.Count; $i++) {
            $v = $pts[$i].$campo; if ($null -eq $v) { continue }
            $x = $x0 + $gw * $i / $n; $y = $y0 + $gh - $gh * [math]::Min([double]1, [double]$v / $escala)
            $ls.Add($x.ToString('0.#', $inv) + ',' + $y.ToString('0.#', $inv))
        }
        if ($ls.Count) { [void]$sb.Append('<polyline class="' + $cl + '" points="' + ($ls -join ' ') + '"/>') }
    }
    if ($pts.Count) {
        [void]$sb.Append('<text class="ax" x="' + $x0 + '" y="' + ($H - 4) + '">' + (Esc (Dt $pts[0].t)) + '</text><text class="ax" x="' + ($x0 + $gw) + '" y="' + ($H - 4) + '" text-anchor="end">' + (Esc (Dt $pts[-1].t)) + '</text>')
    }
    [void]$sb.Append('</svg><div class="legend"><span class="ls">média por hora</span><span class="lo">máxima por hora</span></div></div>')
    $sb.ToString()
}

function Rows($D, [string]$k) { @(Lista (G $D.Db $k)) }

function Gerar-Html($D) {
    $Script:Checks = New-Object System.Collections.Generic.List[object]
    $Script:SecN = 0
    $s = $D.Servidor
    $nome = "$(G $s 'name')"; $fqdn = "$(G $s 'fullyQualifiedDomainName')"
    $temDb = ("$($D.DbStatus)" -eq 'Coletado')

    # --- Variáveis e status do MySQL / parâmetros do Azure
    $VarG = @{}; foreach ($r in (Rows $D 'variaveis')) { $VarG["$($r.Variable_name)"] = "$($r.Value)" }
    $StatG = @{}; foreach ($r in (Rows $D 'status')) { $StatG["$($r.Variable_name)"] = "$($r.Value)" }
    $ParAz = @{}; foreach ($r in @(Lista $D.Parametros)) { $ParAz["$($r.name)"] = $r }
    function Par([string]$k) { if ($ParAz.ContainsKey($k)) { return "$($ParAz[$k].value)" }; if ($VarG.ContainsKey($k)) { return $VarG[$k] }; return $null }

    $verDb = if ($temDb) { "$((Rows $D 'versao')[0].versao)" } else { '' }
    $verAz = "$(G $s 'version')"; $verFull = "$(G $s 'fullVersion')"
    $versao = if ($verDb) { $verDb } elseif ($verFull) { $verFull } else { $verAz }
    $major = if ("$verAz$versao" -match '(\d+\.\d+)') { $Matches[1] } else { '' }
    if ($verAz -match '^(\d+\.\d+)') { $major = $Matches[1] }
    $tier = "$(G $s 'sku.tier')"; $skuN = "$(G $s 'sku.name')"; $rec = Sku-Recursos $skuN
    $stGB = Int (G $s 'storage.storageSizeGb'); $iops = G $s 'storage.iops'
    $haMode = "$(G $s 'highAvailability.mode')"; if (-not $haMode) { $haMode = 'Disabled' }
    $ret = Int (G $s 'backup.backupRetentionDays'); $geo = "$(G $s 'backup.geoRedundantBackup')"
    $pub = "$(G $s 'network.publicNetworkAccess')"; $subnet = "$(G $s 'network.delegatedSubnetResourceId')"
    $mw = G $s 'maintenanceWindow'
    $agora = [datetime]$D.ColetadoEm
    $fimP = [datetime]::ParseExact("$($D.Ciclo.FimPadrao80)", 'yyyy-MM-dd', $null)
    $fimDoc = [datetime]::ParseExact("$($D.Ciclo.FimPadrao80Doc)", 'yyyy-MM-dd', $null)
    $fimE = [datetime]::ParseExact("$($D.Ciclo.FimEstendido80)", 'yyyy-MM-dd', $null)
    $dias = [math]::Ceiling(($fimP - $agora).TotalDays)
    $dfmt = { param($d) $d.ToString('dd/MM/yyyy') }

    $mCpu = Resumo-Metrica $D 'cpu_percent'; $mMem = Resumo-Metrica $D 'memory_percent'; $mIo = Resumo-Metrica $D 'io_consumption_percent'
    $mSt = Resumo-Metrica $D 'storage_percent'; $mStU = Resumo-Metrica $D 'storage_used'; $mCon = Resumo-Metrica $D 'active_connections'
    $mAb = Resumo-Metrica $D 'aborted_connections'; $mQ = Resumo-Metrica $D 'Queries'; $mSlow = Resumo-Metrica $D 'Slow_queries'
    $mCred = Resumo-Metrica $D 'cpu_credits_remaining'; $mLag = Resumo-Metrica $D 'replication_lag'

    $bancos = Rows $D 'bancos'
    $totDb = ($bancos | ForEach-Object { (Int $_.dados_mb) + (Int $_.indices_mb) } | Measure-Object -Sum).Sum
    $usuarios = Rows $D 'usuarios'
    $sysUser = { param($u) "$($u.usuario)" -match '^(mysql\.(infoschema|session|sys)|azure_superuser|azure_.*)$' }
    $admin = "$(G $s 'administratorLogin')"
    $usrApp = @($usuarios | Where-Object { -not (& $sysUser $_) })
    $semPk = Rows $D 'tabelas_sem_pk'; $naoInno = Rows $D 'tabelas_nao_innodb'
    $nativos = @($usrApp | Where-Object { $_.plugin -eq 'mysql_native_password' -and $_.bloqueada -ne 'Y' })
    $reserv = Rows $D 'palavras_reservadas_84'; $orfaos = Rows $D 'definers_orfaos'; $utf3 = Rows $D 'colunas_utf8mb3'
    $tls = Rows $D 'conexoes_tls'
    $semTls = @($tls | Where-Object { $_.tls -eq 'SEM TLS' -and $_.origem -notin 'localhost', '127.0.0.1', '' })
    $regras = @(Lista $D.Firewall)
    $ipNum = { param($ip) $b = ([Net.IPAddress]::Parse("$ip")).GetAddressBytes(); [double]$b[0] * 16777216 + $b[1] * 65536 + $b[2] * 256 + $b[3] }

    # =========================== Verificações ===========================
    # Ciclo de vida
    if ($major -eq '8.0') {
        Add-Check 'geral' 'Ciclo de vida' 'Versão do MySQL' $versao 'CRIT' ("MySQL 8.0 perde o suporte padrão do Azure em {0} ({1} dias). Depois disso o Azure aplica e cobra o suporte estendido automaticamente. Planejar o upgrade para 8.4." -f (& $dfmt $fimP), $dias)
    } elseif ($major -eq '5.7') {
        Add-Check 'geral' 'Ciclo de vida' 'Versão do MySQL' $versao 'CRIT' 'MySQL 5.7 já está fora do suporte padrão (suporte estendido pago). Atualizar para 8.0 e em seguida 8.4.'
    } elseif ($major) {
        Add-Check 'geral' 'Ciclo de vida' 'Versão do MySQL' $versao 'OK' 'Versão com suporte padrão do Azure.'
    }
    $estado = "$(G $s 'state')"
    Add-Check 'geral' 'Plataforma' 'Estado do servidor' $estado $(if ($estado -match '^(Ready|Succeeded)$') { 'OK' } else { 'WARN' }) 'Estado informado pelo Azure no momento da coleta.'
    if ($temDb -and $StatG['Uptime']) {
        $up = [timespan]::FromSeconds((Int $StatG['Uptime']))
        Add-Check 'geral' 'Plataforma' 'Tempo desde o último reinício do MySQL' ("{0} d {1} h" -f $up.Days, $up.Hours) $(if ($up.TotalDays -lt 1) { 'INFO' } else { 'OK' }) $(if ($up.TotalDays -lt 1) { 'Menos de 1 dia: contadores de desempenho ainda pouco representativos.' } else { 'Contadores de status e performance_schema acumulados desde o último reinício.' })
    }

    # Plataforma
    Add-Check 'plataforma' 'Computação' 'Camada / SKU' "$tier · $skuN" $(if ($tier -eq 'Burstable') { 'WARN' } else { 'OK' }) $(if ($tier -eq 'Burstable') { 'Burstable usa créditos de CPU e não suporta alta disponibilidade; não recomendado para produção.' } else { 'Camada adequada para produção.' })
    if ($mCpu) { Add-Check 'plataforma' 'Computação' "CPU (média / máx. em $($D.DiasMetricas) dias)" ("{0}% / {1}%" -f (Num $mCpu.Media 1), (Num $mCpu.Max 0)) $(if ($mCpu.Media -gt 85) { 'CRIT' } elseif ($mCpu.Media -gt 70) { 'WARN' } else { 'OK' }) 'Média acima de 70% indica necessidade de otimização ou de mais vCores.' }
    if ($mMem) { Add-Check 'plataforma' 'Computação' "Memória (média / máx. em $($D.DiasMetricas) dias)" ("{0}% / {1}%" -f (Num $mMem.Media 1), (Num $mMem.Max 0)) $(if ($mMem.Media -gt 95) { 'WARN' } else { 'OK' }) 'No MySQL é normal a memória ficar alta (buffer pool). Avaliar só se houver swap/lentidão.' }
    if ($mCred) { Add-Check 'plataforma' 'Computação' 'Créditos de CPU (mínimo)' (Num ($mCred.Pontos | Where-Object { $null -ne $_.a } | ForEach-Object { [double]$_.a } | Measure-Object -Minimum).Minimum 0) 'INFO' 'Créditos zerados limitam a CPU ao valor base do SKU Burstable.' }
    if ($mIo) { Add-Check 'plataforma' 'Armazenamento' "Consumo de IO (média / máx.)" ("{0}% / {1}%" -f (Num $mIo.Media 1), (Num $mIo.Max 0)) $(if ($mIo.Media -gt 80) { 'CRIT' } elseif ($mIo.Max -gt 90) { 'WARN' } else { 'OK' }) 'Percentual dos IOPS provisionados. Picos frequentes em 100% causam lentidão.' }
    if ($mSt) { Add-Check 'plataforma' 'Armazenamento' 'Uso do storage (máx.)' ("{0}% de {1} GB" -f (Num $mSt.Max 1), $stGB) $(if ($mSt.Max -gt 90) { 'CRIT' } elseif ($mSt.Max -gt 80) { 'WARN' } else { 'OK' }) 'Acima de 95% o servidor entra em modo somente leitura.' }
    $ag = "$(G $s 'storage.autoGrow')"
    Add-Check 'plataforma' 'Armazenamento' 'Crescimento automático do storage' $ag $(if ($ag -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Com auto-grow desligado, storage cheio deixa o servidor somente leitura.'
    $aio = "$(G $s 'storage.autoIoScaling')"
    if ($aio) { Add-Check 'plataforma' 'Armazenamento' 'IOPS automáticos (autoscale IOPS)' ("{0} · {1} IOPS provisionados" -f $aio, $iops) $(if ($aio -eq 'Enabled') { 'OK' } else { 'INFO' }) 'Autoscale de IOPS ajusta os IOPS à carga e cobra só o que exceder o gratuito.' }
    Add-Check 'plataforma' 'Continuidade' 'Alta disponibilidade (HA)' $haMode $(if ($haMode -eq 'Disabled') { 'WARN' } else { 'OK' }) $(if ($haMode -eq 'Disabled') { 'Sem servidor standby: falha de host ou zona deixa o banco indisponível até a recuperação automática. Avaliar HA (zone-redundant ou mesma zona); dobra o custo de computação.' } else { "Standby: $(G $s 'highAvailability.standbyAvailabilityZone') · estado $(G $s 'highAvailability.state')" })
    Add-Check 'plataforma' 'Continuidade' 'Retenção de backup' "$ret dias" $(if ($ret -lt 7) { 'WARN' } else { 'OK' }) 'Recomendado no mínimo 7 dias (máximo 35).'
    Add-Check 'plataforma' 'Continuidade' 'Backup geo-redundante' $geo $(if ($geo -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Desabilitado: os backups ficam só na região do servidor. Só pode ser habilitado na criação (ou via restauração para um novo servidor).'
    $er = G $s 'backup.earliestRestoreDate'
    if ($er) { Add-Check 'plataforma' 'Continuidade' 'Ponto de restauração mais antigo' (Dt $er) 'INFO' 'Restauração point-in-time disponível a partir desta data.' }
    Add-Check 'plataforma' 'Continuidade' 'Réplicas de leitura' (@(Lista $D.Replicas).Count) 'INFO' 'Réplicas devem ser atualizadas antes do servidor primário no upgrade de versão.'
    $cw = "$(G $mw 'customWindow')"
    Add-Check 'plataforma' 'Operação' 'Janela de manutenção' $(if ($cw -eq 'Enabled') { "Personalizada ({0} {1:00}:{2:00} UTC)" -f (@('Dom', 'Seg', 'Ter', 'Qua', 'Qui', 'Sex', 'Sáb')[(Int (G $mw 'dayOfWeek'))]), (Int (G $mw 'startHour')), (Int (G $mw 'startMinute')) } else { 'Gerenciada pelo sistema' }) $(if ($cw -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Janela do sistema pode cair em horário comercial. Definir janela personalizada fora do expediente.'
    Add-Check 'plataforma' 'Monitoramento' 'Configurações de diagnóstico (logs)' (@(Lista $D.Diagnostico).Count) $(if (@(Lista $D.Diagnostico).Count) { 'OK' } else { 'WARN' }) 'Sem diagnóstico, os logs (consultas lentas, auditoria, erros) não vão para Log Analytics/Storage.'
    Add-Check 'plataforma' 'Monitoramento' 'Alertas de métricas configurados' (@(Lista $D.Alertas).Count) $(if (@(Lista $D.Alertas).Count) { 'OK' } else { 'WARN' }) 'Recomendado: CPU, storage, conexões ativas, conexões abortadas e disponibilidade.'
    Add-Check 'plataforma' 'Operação' 'Bloqueio contra exclusão (resource lock)' (@(Lista $D.Locks).Count) $(if (@(Lista $D.Locks).Count) { 'OK' } else { 'INFO' }) 'Um lock CanNotDelete no grupo de recursos evita exclusão acidental do servidor.'
    if (@(Lista $D.Advisor).Count) { Add-Check 'plataforma' 'Operação' 'Recomendações do Azure Advisor' (@(Lista $D.Advisor).Count) 'INFO' 'Ver detalhamento.' }

    # Segurança
    $todaInternet = @($regras | Where-Object { "$($_.startIpAddress)" -eq '0.0.0.0' -and "$($_.endIpAddress)" -eq '255.255.255.255' })
    $azureSvc = @($regras | Where-Object { "$($_.startIpAddress)" -eq '0.0.0.0' -and "$($_.endIpAddress)" -eq '0.0.0.0' })
    $amplas = @($regras | Where-Object { $_ -notin $todaInternet -and $_ -notin $azureSvc } | Where-Object { try { ((& $ipNum $_.endIpAddress) - (& $ipNum $_.startIpAddress)) -ge 65535 } catch { $false } })
    if ($pub -eq 'Enabled') {
        Add-Check 'seguranca' 'Rede' 'Acesso de rede' 'Público (internet) com firewall' 'INFO' ("{0} regra(s) de firewall. Preferir acesso privado (VNet ou Private Endpoint) quando a aplicação estiver no Azure." -f $regras.Count)
    } elseif ($subnet) {
        Add-Check 'seguranca' 'Rede' 'Acesso de rede' 'Privado (integração com VNet)' 'OK' 'Servidor sem endpoint público.'
    } else { Add-Check 'seguranca' 'Rede' 'Acesso de rede' $(if ($pub) { "Público: $pub" } else { '-' }) 'OK' 'Acesso público desabilitado.' }
    if ($pub -eq 'Enabled') {
        Add-Check 'seguranca' 'Rede' 'Regra de firewall liberando toda a internet' $todaInternet.Count $(if ($todaInternet.Count) { 'CRIT' } else { 'OK' }) 'Faixa 0.0.0.0 - 255.255.255.255 expõe o MySQL a qualquer endereço.'
        Add-Check 'seguranca' 'Rede' 'Acesso liberado a todos os serviços do Azure (0.0.0.0)' $(if ($azureSvc.Count) { 'SIM' } else { 'NÃO' }) $(if ($azureSvc.Count) { 'WARN' } else { 'OK' }) 'Permite conexões de qualquer recurso do Azure, inclusive de outros clientes. Preferir os IPs de saída da aplicação ou rede privada.'
        Add-Check 'seguranca' 'Rede' 'Regras de firewall com faixas amplas (/16 ou maior)' $amplas.Count $(if ($amplas.Count) { 'WARN' } else { 'OK' }) 'Restringir às origens necessárias.'
    }
    $rst = Par 'require_secure_transport'
    if ($rst) { Add-Check 'seguranca' 'Criptografia' 'Conexão criptografada obrigatória (require_secure_transport)' $rst $(if (Ativo $rst) { 'OK' } else { 'CRIT' }) 'Com OFF, aplicações podem conectar sem TLS (senha e dados trafegam em texto claro).' }
    $tv = Par 'tls_version'
    if ($tv) { Add-Check 'seguranca' 'Criptografia' 'Versões de TLS aceitas (tls_version)' $tv $(if ($tv -match 'TLSv1(\.1)?(,|$)') { 'WARN' } else { 'OK' }) 'Aceitar somente TLSv1.2 e TLSv1.3.' }
    if ($temDb) { Add-Check 'seguranca' 'Criptografia' 'Conexões externas sem TLS no momento' (($semTls | Measure-Object conexoes -Sum).Sum + 0) $(if ($semTls.Count) { 'WARN' } else { 'OK' }) 'Conexões ativas na coleta sem criptografia (performance_schema.status_by_thread).' }
    $aud = Par 'audit_log_enabled'
    if ($aud) { Add-Check 'seguranca' 'Auditoria' 'Log de auditoria (audit_log_enabled)' $aud $(if (Ativo $aud) { 'OK' } else { 'WARN' }) 'Habilitar com audit_log_events = CONNECTION,DCL,DDL e enviar para Log Analytics.' }
    if ("$($D.Atp)") { Add-Check 'seguranca' 'Auditoria' 'Microsoft Defender para bancos (proteção avançada)' $D.Atp $(if ($D.Atp -eq 'Enabled') { 'OK' } else { 'INFO' }) 'Detecta acessos anômalos e ataques de força bruta (custo adicional).' }
    Add-Check 'seguranca' 'Autenticação' 'Administrador Microsoft Entra ID' $(if (@(Lista $D.AdAdmins).Count) { (@($D.AdAdmins | ForEach-Object { $_.login }) -join ', ') } else { 'Não configurado' }) $(if (@(Lista $D.AdAdmins).Count) { 'OK' } else { 'INFO' }) 'Entra ID permite contas nominais com MFA em vez de senha compartilhada.'
    if ($temDb) {
        $vazia = @($usrApp | Where-Object { $_.senha_vazia -eq 'SIM' -and $_.bloqueada -ne 'Y' })
        Add-Check 'seguranca' 'Autenticação' 'Contas com senha em branco' $vazia.Count $(if ($vazia.Count) { 'CRIT' } else { 'OK' }) $(if ($vazia.Count) { 'Contas: ' + ((@($vazia | ForEach-Object { "$($_.usuario)@$($_.host)" })) -join ', ') } else { 'Nenhuma conta ativa sem senha.' })
        $amplo = @($usrApp | Where-Object { $_.host -eq '%' -and $_.usuario -ne $admin -and $_.bloqueada -ne 'Y' -and ((Int $_.privilegios_globais) -ge 10 -or "$($_.privilegios_sensiveis)" -match 'GRANT|CREATE USER|SUPER|FILE|SHUTDOWN') })
        Add-Check 'seguranca' 'Autorização' "Contas de qualquer origem (%) com privilégios globais amplos (exceto o admin $admin)" $amplo.Count $(if ($amplo.Count) { 'WARN' } else { 'OK' }) $(if ($amplo.Count) { 'Contas: ' + ((@($amplo | ForEach-Object { "$($_.usuario)@$($_.host)" })) -join ', ') + '. Aplicações devem ter privilégios só no próprio banco.' } else { 'Contas de aplicação sem privilégios globais amplos.' })
        Add-Check 'seguranca' 'Autenticação' 'Contas com mysql_native_password' $nativos.Count $(if ($nativos.Count) { 'WARN' } else { 'OK' }) $(if ($nativos.Count) { 'Plugin legado (SHA-1). No MySQL 8.4 vem desabilitado por padrão: migrar para caching_sha2_password. Contas: ' + ((@($nativos | ForEach-Object { "$($_.usuario)@$($_.host)" })) -join ', ') } else { 'Todas as contas usam caching_sha2_password ou outro plugin atual.' })
        $velhas = @($usrApp | Where-Object { $_.senha_alterada_em -and $_.bloqueada -ne 'Y' -and ([datetime]$_.senha_alterada_em) -lt $agora.AddDays(-365) })
        Add-Check 'seguranca' 'Autenticação' 'Senhas sem troca há mais de 1 ano' $velhas.Count $(if ($velhas.Count) { 'INFO' } else { 'OK' }) $(if ($velhas.Count) { 'Contas: ' + ((@($velhas | ForEach-Object { "$($_.usuario)@$($_.host)" })) -join ', ') } else { '' })
    }

    # Bancos
    if ($temDb) {
        Add-Check 'bancos' 'Estrutura' 'Tabelas sem chave primária' $(if ($semPk.Count -ge 300) { '300+' } else { $semPk.Count }) $(if ($semPk.Count) { 'WARN' } else { 'OK' }) 'Sem PK a replicação (réplicas e HA) fica lenta e pode atrasar muito. Criar PK ou habilitar sql_generate_invisible_primary_key.'
        Add-Check 'bancos' 'Estrutura' 'Tabelas fora do InnoDB (ex.: MyISAM)' $naoInno.Count $(if ($naoInno.Count) { 'WARN' } else { 'OK' }) 'No Azure só InnoDB tem backup consistente e suporte a HA; converter com ALTER TABLE ... ENGINE=InnoDB.'
        $u3 = ($utf3 | ForEach-Object { Int $_.colunas } | Measure-Object -Sum).Sum
        Add-Check 'bancos' 'Estrutura' 'Colunas em utf8mb3 (utf8 antigo)' ([int]$u3) $(if ($u3) { 'INFO' } else { 'OK' }) 'utf8mb3 está obsoleto e não grava emojis; padrão atual é utf8mb4.'
        $ai = Rows $D 'auto_increment'
        $aiMax = ($ai | ForEach-Object { [double]$_.pct_usado } | Measure-Object -Maximum).Maximum
        Add-Check 'bancos' 'Estrutura' 'Colunas AUTO_INCREMENT perto do limite (≥ 75%)' (@($ai | Where-Object { [double]$_.pct_usado -ge 75 }).Count) $(if ($aiMax -ge 90) { 'CRIT' } elseif ($aiMax -ge 75) { 'WARN' } else { 'OK' }) 'Ao atingir o máximo do tipo, os INSERTs falham. Alterar a coluna para BIGINT.'
        $livre = ($bancos | ForEach-Object { Int $_.livre_mb } | Measure-Object -Sum).Sum
        Add-Check 'bancos' 'Espaço' 'Espaço livre dentro das tabelas (DATA_FREE)' ((Num ($livre / 1024) 2) + ' GB') $(if ($livre -gt 5120) { 'WARN' } elseif ($livre -gt 1024) { 'INFO' } else { 'OK' }) 'Recuperável com OPTIMIZE TABLE nas tabelas da seção Fragmentação (fora do horário).'
        Add-Check 'bancos' 'Estrutura' 'Objetos com DEFINER inexistente' $orfaos.Count $(if ($orfaos.Count) { 'WARN' } else { 'OK' }) 'Views, procedures, triggers ou events cujo dono foi excluído falham ao executar.'
        foreach ($w in @(Lista $D.Wordpress)) {
            $kb = Int $w.autoload_kb
            Add-Check 'bancos' 'WordPress' ("Autoload em {0}.{1}" -f $w.banco, $w.tabela) ((Num $kb 0) + ' KB') $(if ($kb -gt 2048) { 'CRIT' } elseif ($kb -gt 800) { 'WARN' } else { 'OK' }) ("Opções carregadas em toda página ({0}). Acima de 800 KB o WordPress (Site Health) já alerta." -f $(if ($w.siteurl) { $w.siteurl } else { 'site' }))
            if ((Int $w.transients) -gt 1000) { Add-Check 'bancos' 'WordPress' ("Transients em {0}.{1}" -f $w.banco, $w.tabela) $w.transients 'INFO' 'Muitos transients indicam cache de objetos ausente ou limpeza que não roda.' }
        }
    }

    # Desempenho
    if ($temDb) {
        $rr = Int $StatG['Innodb_buffer_pool_read_requests']; $rd = Int $StatG['Innodb_buffer_pool_reads']
        if ($rr -gt 0) { $hit = 100.0 * (1 - $rd / $rr); Add-Check 'performance' 'Memória' 'Acerto no buffer pool (leituras em memória)' ((Num $hit 2) + '%') $(if ($hit -lt 95) { 'CRIT' } elseif ($hit -lt 99) { 'WARN' } else { 'OK' }) 'Abaixo de 99% muitas leituras vão para o disco: avaliar SKU com mais memória ou otimizar consultas.' }
        $bp = Int $VarG['innodb_buffer_pool_size']
        if ($bp -gt 0) { Add-Check 'performance' 'Memória' 'Buffer pool x volume de dados' ("{0} x {1}" -f (Bytes $bp), (Bytes ($totDb * 1MB))) $(if ($totDb * 1MB -gt 3 * $bp) { 'INFO' } else { 'OK' }) 'Dados muito maiores que o buffer pool exigem que a parte usada (working set) caiba na memória.' }
        $ct = Int $StatG['Created_tmp_tables']; $cd = Int $StatG['Created_tmp_disk_tables']
        if ($ct -gt 100) { $r = 100.0 * $cd / $ct; Add-Check 'performance' 'Consultas' 'Tabelas temporárias criadas em disco' ((Num $r 1) + '%') $(if ($r -gt 25) { 'WARN' } else { 'OK' }) 'Acima de 25%: consultas com GROUP BY/ORDER BY grandes ou colunas TEXT/BLOB.' }
        $mc = Int $VarG['max_connections']; $mu = Int $StatG['Max_used_connections']
        if ($mc) { $r = 100.0 * $mu / $mc; Add-Check 'performance' 'Conexões' 'Pico de conexões x max_connections' ("{0} / {1} ({2}%)" -f $mu, $mc, (Num $r 0)) $(if ($r -ge 95) { 'CRIT' } elseif ($r -ge 80) { 'WARN' } else { 'OK' }) "Pico desde o reinício$(if ($StatG['Max_used_connections_time']) { ' (' + $StatG['Max_used_connections_time'] + ')' })." }
        $cem = Int $StatG['Connection_errors_max_connections']
        Add-Check 'performance' 'Conexões' 'Conexões recusadas por limite (max_connections)' $cem $(if ($cem) { 'WARN' } else { 'OK' }) 'Aplicação recebeu "Too many connections".'
        $up = [math]::Max([double]1, (Int $StatG['Uptime']) / 86400)
        $ac = Int $StatG['Aborted_connects']
        Add-Check 'performance' 'Conexões' 'Tentativas de conexão com falha (por dia)' (Num ($ac / $up) 0) $(if ($ac / $up -gt 100) { 'WARN' } else { 'OK' }) 'Senha errada, origem bloqueada ou timeout. Muitas por dia podem indicar tentativa de invasão ou aplicação mal configurada.'
        $sql = Par 'slow_query_log'
        if ($sql) { Add-Check 'performance' 'Consultas' 'Log de consultas lentas (slow_query_log)' ("{0} · long_query_time {1}s" -f $sql, (Par 'long_query_time')) $(if (Ativo $sql) { 'OK' } else { 'WARN' }) 'Habilitar para identificar consultas lentas (enviar via configurações de diagnóstico).' }
        $ps = $VarG['performance_schema']
        if ($ps) { Add-Check 'performance' 'Consultas' 'performance_schema' $ps $(if (Ativo $ps) { 'OK' } else { 'WARN' }) 'Necessário para top queries, índices não usados e Query Store do Azure.' }
        $lw = Int $StatG['Innodb_log_waits']
        Add-Check 'performance' 'InnoDB' 'Esperas por espaço no log de redo (Innodb_log_waits)' $lw $(if ($lw -gt 0) { 'WARN' } else { 'OK' }) 'Maior que zero: log buffer pequeno para a carga de escrita.'
        $rla = Int $StatG['Innodb_row_lock_time_avg']
        Add-Check 'performance' 'InnoDB' 'Tempo médio de espera por lock de linha' "$rla ms" $(if ($rla -gt 500) { 'WARN' } else { 'OK' }) ("{0} esperas desde o reinício." -f (Num $StatG['Innodb_row_lock_waits'] 0))
        $tl = Rows $D 'transacoes_longas'
        Add-Check 'performance' 'InnoDB' 'Transações abertas há mais de 60 s' $tl.Count $(if ($tl.Count) { 'WARN' } else { 'OK' }) 'Transações longas seguram locks e impedem a limpeza (purge) do InnoDB.'
        $bl = Rows $D 'bloqueios'
        if ($bl.Count) { $nb = Int $bl[0].esperas_de_lock; Add-Check 'performance' 'InnoDB' 'Sessões esperando lock no momento' $nb $(if ($nb) { 'WARN' } else { 'OK' }) '' }
        $nu = Rows $D 'indices_nao_usados'
        Add-Check 'performance' 'Índices' 'Índices sem uso desde o reinício' $nu.Count $(if ($nu.Count -gt 20) { 'INFO' } else { 'OK' }) 'Candidatos a remoção após validar (só vale com uptime longo).'
        $ri = Rows $D 'indices_redundantes'
        Add-Check 'performance' 'Índices' 'Índices redundantes' $ri.Count $(if ($ri.Count) { 'INFO' } else { 'OK' }) 'Índices cobertos por outro índice; ocupam espaço e deixam escritas mais lentas.'
    }

    # Upgrade
    Add-Check 'upgrade' 'Upgrade 8.4' 'Versão de destino' '8.4 (LTS)' $(if ($major -eq '8.4') { 'OK' } else { 'INFO' }) 'Upgrade in-place pelo portal/CLI (az mysql flexible-server upgrade --version 8.4). Sem volta: fazer backup sob demanda antes.'
    if ($temDb) {
        Add-Check 'upgrade' 'Upgrade 8.4' 'Contas que dependem de mysql_native_password' $nativos.Count $(if ($nativos.Count) { 'WARN' } else { 'OK' }) 'No 8.4 o plugin vem desabilitado por padrão. Migrar as contas (ALTER USER ... IDENTIFIED WITH caching_sha2_password) e testar os conectores (PHP/WordPress).'
        Add-Check 'upgrade' 'Upgrade 8.4' 'Tabelas/colunas com nomes que viram palavra reservada no 8.4' $reserv.Count $(if ($reserv.Count) { 'WARN' } else { 'OK' }) 'MANUAL, PARALLEL, QUALIFY e TABLESAMPLE passam a exigir crases (`nome`) nas consultas.'
        Add-Check 'upgrade' 'Upgrade 8.4' 'Objetos com DEFINER inexistente' $orfaos.Count $(if ($orfaos.Count) { 'WARN' } else { 'OK' }) 'Corrigir antes do upgrade para evitar falhas na validação e na execução.'
        Add-Check 'upgrade' 'Upgrade 8.4' 'Tabelas sem chave primária' $semPk.Count $(if ($semPk.Count) { 'WARN' } else { 'OK' }) 'O método recomendado (réplica de leitura) depende de replicação eficiente.'
        Add-Check 'upgrade' 'Upgrade 8.4' 'Tabelas fora do InnoDB' $naoInno.Count $(if ($naoInno.Count) { 'WARN' } else { 'OK' }) 'Converter para InnoDB antes do upgrade.'
    }
    Add-Check 'upgrade' 'Upgrade 8.4' 'Réplicas a atualizar antes do primário' (@(Lista $D.Replicas).Count) 'INFO' 'O portal só libera o upgrade do primário depois das réplicas.'
    Add-Check 'upgrade' 'Upgrade 8.4' 'Transações XA pendentes' 'verificar' 'INFO' 'Rodar XA RECOVER; antes do upgrade e finalizar o que existir.'

    # =========================== HTML ===========================
    Passo 'Gerando HTML'
    $abas = [ordered]@{ geral = 'Visão Geral'; atencao = 'Atenção'; plataforma = 'Plataforma Azure'; seguranca = 'Segurança'; bancos = 'Bancos de Dados'; performance = 'Desempenho'; upgrade = 'Fim de Suporte e Upgrade'; checklist = 'Checklist' }
    $nCrit = @($Script:Checks | Where-Object { $_.Status -eq 'CRIT' }).Count
    $nWarn = @($Script:Checks | Where-Object { $_.Status -eq 'WARN' }).Count
    $nOk   = @($Script:Checks | Where-Object { $_.Status -eq 'OK' }).Count
    $nInfo = @($Script:Checks | Where-Object { $_.Status -eq 'INFO' }).Count
    $conf = if (($nOk + $nWarn + $nCrit) -gt 0) { [math]::Round(100.0 * $nOk / ($nOk + $nWarn + $nCrit)) } else { 100 }

    $out = New-Object System.Text.StringBuilder
    $cli = "$($D.Cliente)"
    $titulo = "Assessment MySQL · $nome" + $(if ($cli) { " · $cli" } else { '' })
    [void]$out.Append("<!DOCTYPE html>`r`n" + $Script:Cabecalho.Replace('{{TITULO}}', (Esc $titulo)))
    [void]$out.Append('<style>details>p.empty{margin:0 16px}.alerta{margin:22px 0 0;border:1px solid #F1C4C6;border-left:6px solid var(--crit);background:#FDF1F1;border-radius:8px;padding:16px 20px}.alerta h3{color:var(--crit);font-size:16px;margin:0 0 6px}.alerta p{margin:6px 0}.alerta ol{margin:6px 0 0 18px;padding:0}.alerta .datas{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin:12px 0 4px}.alerta .datas div{background:#fff;border-radius:6px;padding:8px 10px;border:1px solid #F1C4C6}.alerta .datas span{display:block;font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}.alerta .datas b{font-size:15px;color:var(--ink2)}.alerta.ok{border-left-color:var(--ok);background:#F1F8F3;border-color:#CFE6D7}.alerta.ok h3{color:var(--ok)}.legend .ls::before{background:var(--red)}.legend .lo::before{background:#9A9A94}.fonte{font-size:12px;color:var(--muted)}@media (max-width:900px){.alerta .datas{grid-template-columns:repeat(2,minmax(0,1fr))}}</style>')

    # --- Capa
    $meta = [ordered]@{
        'Data da coleta' = (Dt $agora)
        'Versão MySQL' = $versao
        'Computação' = ("{0} · {1}" -f $tier, ($skuN -replace '^Standard_', '')) + $(if ($rec.VCores) { " · $($rec.VCores) vCores / $($rec.MemGB) GiB" } else { '' })
        'Armazenamento' = ("{0} GB · {1} IOPS" -f $stGB, $iops)
        'Região / zona' = ("{0} · zona {1}" -f (G $s 'location'), (G $s 'availabilityZone'))
        'Grupo de recursos' = "$(G $s 'resourceGroup')"
        'Assinatura' = "$(G $D.Assinatura 'Nome')"
        'Script de coleta' = "$($D.Versao) (somente leitura)"
    }
    [void]$out.Append('<header class="cover"><div class="kicker">Assessment técnico · Azure Database for MySQL</div><h1>Levantamento do Servidor MySQL (Flexible Server)</h1>')
    [void]$out.Append('<div class="client">Cliente: <b>' + (Esc $(if ($cli) { $cli } else { '-' })) + '</b></div>')
    [void]$out.Append('<div class="server"><span class="lbl">Servidor MySQL</span><span class="val">' + (Esc $fqdn) + '</span></div><div class="meta">')
    foreach ($k in $meta.Keys) { [void]$out.Append('<div><span>' + (Esc $k) + '</span><b>' + (Esc $meta[$k]) + '</b></div>') }
    [void]$out.Append('</div></header>')

    # Alerta de fim de suporte (usado na capa e na guia de upgrade)
    $alerta = ''
    if ($major -eq '8.0' -or $major -eq '5.7') {
        $alerta = '<div class="alerta"><h3>&#9888; Fim do suporte padrão do MySQL ' + $major + ' no Azure</h3>' +
        '<p>O próprio portal do Azure exibe neste servidor: <b>“Sua versão de servidor perderá o suporte padrão do Azure em 31 de dezembro de 2026. Atualize para a versão mais recente para evitar cobranças de suporte estendido a partir de 1º de janeiro de 2027.”</b></p>' +
        '<div class="datas"><div><span>Fim do suporte da comunidade (Oracle)</span><b>30/04/2026</b></div><div><span>Fim do suporte padrão (aviso do portal)</span><b>' + (& $dfmt $fimP) + '</b></div><div><span>Política publicada (Microsoft Learn)</span><b>' + (& $dfmt $fimDoc) + '</b></div><div><span>Fim do suporte estendido (pago)</span><b>' + (& $dfmt $fimE) + '</b></div></div>' +
        '<p>Faltam <b>' + $dias + ' dias</b> para a data do aviso do portal. Após o fim do suporte padrão o Azure inscreve o servidor automaticamente no <b>suporte estendido</b>, cobrado por vCore/hora (inclusive réplicas e standby de HA). A cobrança termina quando o servidor é atualizado para uma versão com suporte padrão.</p>' +
        '<p><b>Recomendação:</b> atualizar para o <b>MySQL 8.4 (LTS)</b> antes de ' + (& $dfmt $fimP) + ', com upgrade in-place (Major Version Upgrade) após backup sob demanda e teste em uma cópia restaurada. Detalhes e pré-requisitos na guia <a href="#upgrade" onclick="tab(''upgrade'');return false">Fim de Suporte e Upgrade</a>.</p></div>'
    }

    # --- Guias
    [void]$out.Append('<nav class="tabs">')
    foreach ($k in $abas.Keys) {
        $c = @($Script:Checks | Where-Object { ($_.Area -eq $k -or $k -eq 'atencao') -and $_.Status -in 'CRIT', 'WARN' })
        $badge = ''
        if ($c.Count -and $k -ne 'checklist') {
            $cl = if ($c | Where-Object { $_.Status -eq 'CRIT' }) { 'crit' } else { 'warn' }
            $badge = '<span class="n ' + $cl + '">' + $c.Count + '</span>'
        }
        [void]$out.Append('<button data-t="' + $k + '" onclick="tab(''' + $k + ''')" type="button">' + (Esc $abas[$k]) + $badge + '</button>')
    }
    [void]$out.Append('</nav>')

    # --- Visão Geral
    $cor = if ($conf -ge 80) { '#2E7D4F' } elseif ($conf -ge 60) { '#A86400' } else { '#B3121B' }
    $arco = [math]::Round(326.73 * $conf / 100, 1).ToString([Globalization.CultureInfo]::InvariantCulture)
    [void]$out.Append('<div class="tabpane" id="t-geral">' + $(if ($alerta) { '<section style="margin-top:22px">' + $alerta + '</section>' } else { '' }) + '<section id="resumo"><h2><span class="num">01</span>Resumo executivo</h2><div class="exec"><div class="gauge"><svg viewbox="0 0 140 140"><circle cx="70" cy="70" fill="none" r="52" stroke="#E4E4E1" stroke-width="14"></circle><circle cx="70" cy="70" fill="none" r="52" stroke="' + $cor + '" stroke-dasharray="' + $arco + ' 326.73" stroke-linecap="round" stroke-width="14" transform="rotate(-90 70 70)"></circle><text class="pct" text-anchor="middle" x="70" y="80">' + $conf + '%</text></svg><div class="cap">das verificações automáticas em conformidade</div></div>')
    [void]$out.Append('<div class="counts"><div class="cnt crit"><span>Crítico</span><b>' + $nCrit + '</b><em>ação imediata</em></div><div class="cnt warn"><span>Atenção</span><b>' + $nWarn + '</b><em>revisar</em></div><div class="cnt ok"><span>OK</span><b>' + $nOk + '</b><em>em conformidade</em></div><div class="cnt"><span>Info</span><b>' + $nInfo + '</b><em>informativo</em></div></div></div><div class="kpis">')
    [void]$out.Append((Kpi 'Versão MySQL' $versao $(if ($major -eq '8.0') { "suporte padrão até $(& $dfmt $fimP)" } elseif ($major -eq '8.4') { 'LTS com suporte padrão' } else { '' })))
    [void]$out.Append((Kpi 'Computação' $(if ($rec.VCores) { "$($rec.VCores) vCores" } else { $skuN }) ("{0} · {1} GiB RAM" -f $tier, $rec.MemGB)))
    [void]$out.Append((Kpi 'Armazenamento' "$stGB GB" $(if ($mSt) { "uso máx. $(Num $mSt.Max 1)% · auto-grow $ag" } else { "auto-grow $ag" })))
    [void]$out.Append((Kpi 'Bancos de usuário' $(if ($temDb) { $bancos.Count } else { '-' }) $(if ($temDb) { "{0} em dados e índices" -f (Bytes ($totDb * 1MB)) } else { 'banco não coletado' })))
    [void]$out.Append((Kpi "CPU ($($D.DiasMetricas) dias)" $(if ($mCpu) { (Num $mCpu.Media 1) + '%' } else { '-' }) $(if ($mCpu) { "média · pico $(Num $mCpu.Max 0)%" } else { 'sem métrica' })))
    [void]$out.Append((Kpi 'Conexões' $(if ($temDb) { $StatG['Threads_connected'] } elseif ($mCon) { Num $mCon.Ultimo 0 } else { '-' }) $(if ($temDb) { "pico $($StatG['Max_used_connections']) de $($VarG['max_connections'])" } else { 'ativas' })))
    [void]$out.Append((Kpi 'Alta disponibilidade' $(if ($haMode -eq 'Disabled') { 'Desabilitada' } else { $haMode }) ("backup {0} dias · geo {1}" -f $ret, $(if ($geo -eq 'Enabled') { 'sim' } else { 'não' }))))
    [void]$out.Append((Kpi 'Rede' $(if ($pub -eq 'Enabled') { 'Pública' } elseif ($subnet) { 'Privada (VNet)' } else { 'Pública desabilitada' }) ("{0} regra(s) de firewall" -f $regras.Count)))
    [void]$out.Append('</div></section><section>' + (ChecksArea 'geral') + (Ferramentas))
    $kvS = [ordered]@{
        'Nome' = $nome; 'Endpoint' = $fqdn; 'Administrador' = $admin; 'Versão (Azure)' = "$verAz$(if ($verFull) { " ($verFull)" })"; 'Versão (banco)' = $verDb
        'SKU' = $skuN; 'Camada' = $tier; 'Região' = (G $s 'location'); 'Zona de disponibilidade' = (G $s 'availabilityZone'); 'Estado' = $estado
        'Função de replicação' = (G $s 'replicationRole'); 'Criptografia de dados' = $(if (G $s 'dataEncryption.type') { G $s 'dataEncryption.type' } else { 'Chave gerenciada pelo serviço' })
        'Criado em' = (Dt (G $s 'systemData.createdAt')); 'ID do recurso' = (G $s 'id')
    }
    if ($temDb) {
        $vr = (Rows $D 'versao')[0]
        $kvS['Comentário da versão'] = $vr.comentario; $kvS['Hora do servidor (UTC)'] = $vr.data_hora_utc; $kvS['Fuso (time_zone)'] = $VarG['time_zone']
        $kvS['Charset / collation padrão'] = "$($VarG['character_set_server']) / $($VarG['collation_server'])"; $kvS['Usuário da coleta'] = $vr.usuario_coleta
    }
    [void]$out.Append((Det '01' 'Servidor' 'Dados do recurso no Azure Resource Manager e do MySQL.' (KV $kvS) $null))
    $tags = G $s 'tags'
    if ($tags) { $rows = foreach ($p in $tags.PSObject.Properties) { [pscustomobject]@{ 'Tag' = $p.Name; 'Valor' = "$($p.Value)" } }; [void]$out.Append((Det '01' 'Marcações (tags)' '' (Tbl $rows 'Tag', 'Valor' -Data) @($rows).Count)) }
    [void]$out.Append('</section></div>')

    # --- Atenção
    $rows = foreach ($x in ($Script:Checks | Where-Object { $_.Status -in 'CRIT', 'WARN' } | Sort-Object @{ e = { if ($_.Status -eq 'CRIT') { 0 } else { 1 } } }, Cat)) {
        [pscustomobject]@{ 'Status' = (Badge $x.Status); 'Categoria' = $x.Cat; 'Indicador' = $x.Ind; 'Valor' = $x.Val; 'Observação' = $x.Obs }
    }
    [void]$out.Append('<div class="tabpane" id="t-atencao"><section id="atencao"><h2><span class="num">02</span>Pontos de atenção</h2><p class="lead">Itens classificados automaticamente como CRÍTICO ou ATENÇÃO. A classificação é indicativa e deve ser validada com o contexto do ambiente e do negócio.</p>')
    [void]$out.Append($(if (@($rows).Count) { Tbl $rows 'Status', 'Categoria', 'Indicador', 'Valor', 'Observação' -Raw 'Status' -Num 'Valor' } else { '<p class="empty">Nenhum ponto de atenção identificado.</p>' }))
    [void]$out.Append('</section></div>')

    # --- Plataforma Azure
    [void]$out.Append('<div class="tabpane" id="t-plataforma"><section><h2><span class="num">03</span>Plataforma Azure</h2><p class="lead">Computação, armazenamento, backup, alta disponibilidade, manutenção e monitoramento do servidor (Azure Resource Manager e Azure Monitor, últimos ' + $D.DiasMetricas + ' dias).</p>' + (ChecksArea 'plataforma'))
    [void]$out.Append('<div class="sub-h">Uso de recursos</div><div class="grid2">')
    $bars = @()
    foreach ($x in @(@('CPU', $mCpu), @('Memória', $mMem), @('IO (IOPS provisionados)', $mIo), @('Storage', $mSt))) {
        if ($x[1]) { $bars += [pscustomobject]@{ N = $x[0] + ' (média)'; P = $x[1].Media; C = $(if ($x[1].Media -gt 85) { 'crit' } elseif ($x[1].Media -gt 70) { 'warn' } else { 'ok' }); T = (Num $x[1].Media 1) + '%' }
            $bars += [pscustomobject]@{ N = $x[0] + ' (pico)'; P = $x[1].Max; C = $(if ($x[1].Max -gt 95) { 'crit' } elseif ($x[1].Max -gt 85) { 'warn' } else { 'db' }); T = (Num $x[1].Max 1) + '%' } }
    }
    [void]$out.Append((Card "Médias e picos em $($D.DiasMetricas) dias" (Bars $bars)))
    [void]$out.Append((Card 'CPU (%)' (Grafico $mCpu)))
    [void]$out.Append((Card 'Memória (%)' (Grafico $mMem)))
    [void]$out.Append((Card 'Consumo de IO (%)' (Grafico $mIo)))
    [void]$out.Append((Card 'Conexões ativas' (Grafico $mCon '' 0)))
    [void]$out.Append((Card 'Storage (%)' (Grafico $mSt)))
    [void]$out.Append('</div>' + (Ferramentas))
    $rows = foreach ($k in @($D.Metricas.PSObject.Properties | ForEach-Object { $_.Name })) { $m = Resumo-Metrica $D $k; if ($m) { [pscustomobject]@{ 'Métrica' = $k; 'Média' = (Num $m.Media 2); 'Máximo' = (Num $m.Max 2); 'Total no período' = $(if ($k -match 'connections|Queries|Slow') { Num $m.Total 0 } else { '' }); 'Pontos (horas)' = @($m.Pontos).Count } } }
    [void]$out.Append((Det '03' 'Métricas do Azure Monitor' "Agregação por hora nos últimos $($D.DiasMetricas) dias (az monitor metrics list). storage_used em bytes." (Tbl $rows 'Métrica', 'Média', 'Máximo', 'Total no período', 'Pontos (horas)' -Num 'Média', 'Máximo', 'Total no período', 'Pontos (horas)' -Data) @($rows).Count))
    $kv = [ordered]@{
        'SKU / camada' = "$skuN / $tier"; 'vCores / memória (estimado pelo SKU)' = "$($rec.VCores) / $($rec.MemGB) GiB"; 'Storage provisionado' = "$stGB GB"
        'Storage usado (último)' = $(if ($mStU) { Bytes $mStU.Ultimo } else { '' }); 'Tipo de storage' = (G $s 'storage.storageSku'); 'IOPS provisionados' = $iops
        'Autoscale de IOPS' = $aio; 'Auto-grow' = $ag; 'Log on disk' = (G $s 'storage.logOnDisk')
    }
    [void]$out.Append((Det '03' 'Computação e armazenamento' '' (KV $kv) $null))
    $kv = [ordered]@{
        'Retenção' = "$ret dias"; 'Geo-redundância' = $geo; 'Ponto de restauração mais antigo' = (Dt $er); 'Intervalo de backup (horas)' = (G $s 'backup.backupIntervalHours')
        'Alta disponibilidade' = $haMode; 'Estado do HA' = (G $s 'highAvailability.state'); 'Zona do standby' = (G $s 'highAvailability.standbyAvailabilityZone')
        'Função de replicação' = (G $s 'replicationRole'); 'Capacidade de réplicas' = (G $s 'replicaCapacity')
    }
    [void]$out.Append((Det '03' 'Backup, alta disponibilidade e replicação' '' (KV $kv) $null))
    $rows = foreach ($b in @(Lista $D.Backups)) { [pscustomobject]@{ 'Backup' = $b.name; 'Tipo' = $b.backupType; 'Concluído em' = (Dt $b.completedTime); 'Origem' = $b.source } }
    [void]$out.Append((Det '03' 'Backups disponíveis' 'az mysql flexible-server backup list (até 40 mais recentes).' (Tbl $rows 'Backup', 'Tipo', 'Concluído em', 'Origem' -Data) @($rows).Count))
    $rows = foreach ($r in @(Lista $D.Replicas)) { [pscustomobject]@{ 'Réplica' = $r.name; 'Região' = $r.location; 'Estado' = $r.state; 'Função' = $r.replicationRole; 'Versão' = $r.version } }
    [void]$out.Append((Det '03' 'Réplicas de leitura' '' (Tbl $rows 'Réplica', 'Região', 'Estado', 'Função', 'Versão' -Data) @($rows).Count))
    $kv = [ordered]@{ 'Janela personalizada' = $cw; 'Dia da semana (0 = domingo)' = (G $mw 'dayOfWeek'); 'Hora de início (UTC)' = ("{0:00}:{1:00}" -f (Int (G $mw 'startHour')), (Int (G $mw 'startMinute'))) }
    [void]$out.Append((Det '03' 'Janela de manutenção' 'Atualizações de plataforma e de versão menor são aplicadas nesta janela (horário UTC; Brasília = UTC-3).' (KV $kv) $null))
    $rows = foreach ($dg in @(Lista $D.Diagnostico)) { [pscustomobject]@{ 'Configuração' = $dg.name; 'Categorias de log' = $dg.logs; 'Destino' = (@($dg.workspace, $dg.storage, $dg.eventhub | Where-Object { $_ } | ForEach-Object { ($_ -split '/')[-1] }) -join ', ') } }
    [void]$out.Append((Det '03' 'Configurações de diagnóstico' 'az monitor diagnostic-settings list.' (Tbl $rows 'Configuração', 'Categorias de log', 'Destino' -Wide 'Categorias de log' -Data) @($rows).Count))
    $rows = foreach ($a in @(Lista $D.Alertas)) { [pscustomobject]@{ 'Alerta' = $a.name; 'Habilitado' = (SN $a.enabled); 'Severidade' = $a.severity; 'Critério' = $a.criterios } }
    [void]$out.Append((Det '03' 'Alertas de métricas' 'az monitor metrics alert list (alertas com escopo neste servidor).' (Tbl $rows 'Alerta', 'Habilitado', 'Severidade', 'Critério' -Data) @($rows).Count))
    $rows = foreach ($l in @(Lista $D.Locks)) { [pscustomobject]@{ 'Lock' = $l.name; 'Nível' = $l.level; 'Escopo' = (("$($l.id)" -split '/providers/Microsoft.Authorization')[0] -replace '^.*/resourceGroups/', 'rg: '); 'Notas' = $l.notes } }
    [void]$out.Append((Det '03' 'Bloqueios de recurso' 'az lock list no grupo de recursos.' (Tbl $rows 'Lock', 'Nível', 'Escopo', 'Notas' -Data) @($rows).Count))
    $rows = foreach ($a in @(Lista $D.Advisor)) { [pscustomobject]@{ 'Categoria' = $a.categoria; 'Impacto' = $a.impacto; 'Problema' = $a.problema; 'Solução' = $a.solucao } }
    [void]$out.Append((Det '03' 'Recomendações do Azure Advisor' '' (Tbl $rows 'Categoria', 'Impacto', 'Problema', 'Solução' -Wide 'Problema' -Data) @($rows).Count))
    $imp = 'require_secure_transport', 'tls_version', 'audit_log_enabled', 'audit_log_events', 'slow_query_log', 'long_query_time', 'log_output', 'innodb_buffer_pool_size', 'max_connections', 'wait_timeout', 'interactive_timeout', 'max_allowed_packet', 'binlog_expire_logs_seconds', 'character_set_server', 'collation_server', 'time_zone', 'sql_mode', 'sql_generate_invisible_primary_key', 'log_bin_trust_function_creators', 'lower_case_table_names', 'event_scheduler', 'innodb_lock_wait_timeout', 'innodb_io_capacity', 'innodb_redo_log_capacity', 'table_open_cache', 'thread_cache_size', 'aad_auth_only', 'performance_schema', 'innodb_flush_log_at_trx_commit', 'sync_binlog', 'gtid_mode', 'binlog_row_image'
    $rows = foreach ($k in $imp) { $p = $ParAz[$k]; $v = Par $k; if ($null -ne $v) { [pscustomobject]@{ 'Parâmetro' = $k; 'Valor' = $v; 'Padrão' = $(if ($p) { $p.defaultValue } else { '' }); 'Origem' = $(if ($p) { $p.source } else { 'SHOW VARIABLES' }); 'Reinício pendente' = $(if ($p -and $p.isConfigPendingRestart -eq $true) { 'SIM' } else { '' }) } } }
    [void]$out.Append((Det '03' 'Parâmetros importantes' 'Valor atual, padrão do Azure e origem (system-default ou user-override).' (Tbl $rows 'Parâmetro', 'Valor', 'Padrão', 'Origem', 'Reinício pendente' -Wide 'Valor' -Data) @($rows).Count))
    $rows = foreach ($p in (@(Lista $D.Parametros) | Where-Object { "$($_.source)" -eq 'user-override' } | Sort-Object name)) { [pscustomobject]@{ 'Parâmetro' = $p.name; 'Valor' = $p.value; 'Padrão' = $p.defaultValue; 'Reinício pendente' = $(if ($p.isConfigPendingRestart -eq $true) { 'SIM' } else { '' }) } }
    [void]$out.Append((Det '03' 'Parâmetros alterados do padrão' 'Parâmetros com origem user-override (az mysql flexible-server parameter list).' (Tbl $rows 'Parâmetro', 'Valor', 'Padrão', 'Reinício pendente' -Wide 'Valor' -Data) @($rows).Count))
    [void]$out.Append('</section></div>')

    # --- Segurança
    [void]$out.Append('<div class="tabpane" id="t-seguranca"><section><h2><span class="num">04</span>Segurança</h2><p class="lead">Exposição de rede, criptografia em trânsito, autenticação, contas e privilégios.</p>' + (ChecksArea 'seguranca') + (Ferramentas))
    $rows = foreach ($r in $regras) {
        $st = if ("$($r.startIpAddress)" -eq '0.0.0.0' -and "$($r.endIpAddress)" -eq '255.255.255.255') { 'CRIT' } elseif ("$($r.startIpAddress)" -eq '0.0.0.0' -and "$($r.endIpAddress)" -eq '0.0.0.0') { 'WARN' } elseif ($r -in $amplas) { 'WARN' } else { 'OK' }
        [pscustomobject]@{ 'Regra' = $r.name; 'IP inicial' = $r.startIpAddress; 'IP final' = $r.endIpAddress; 'Avaliação' = (Badge $st $(switch ($st) { 'CRIT' { 'Toda a internet' } 'WARN' { if ("$($r.endIpAddress)" -eq '0.0.0.0') { 'Serviços do Azure' } else { 'Faixa ampla' } } default { 'OK' } })) }
    }
    [void]$out.Append((Det '04' 'Regras de firewall' ("Acesso público: {0}. {1}" -f $pub, $(if ($subnet) { "Sub-rede delegada: $(($subnet -split '/')[-1])" } else { '' })) (Tbl $rows 'Regra', 'IP inicial', 'IP final', 'Avaliação' -Raw 'Avaliação' -Data) @($rows).Count))
    $kv = [ordered]@{}; foreach ($k in 'require_secure_transport', 'tls_version', 'ssl_cipher', 'audit_log_enabled', 'audit_log_events', 'audit_log_exclude_users', 'aad_auth_only', 'default_authentication_plugin', 'authentication_policy', 'validate_password.policy', 'validate_password.length') { $v = Par $k; if ($null -ne $v) { $kv[$k] = $v } }
    $kv['Microsoft Defender (ATP)'] = $D.Atp; $kv['Administrador Entra ID'] = (@(Lista $D.AdAdmins) | ForEach-Object { "$($_.login) ($($_.administratorType))" }) -join ', '
    [void]$out.Append((Det '04' 'Configurações de segurança' '' (KV $kv) $null))
    if ($temDb) {
        $rows = foreach ($r in $tls) { [pscustomobject]@{ 'Usuário' = $r.usuario; 'Origem' = $r.origem; 'TLS' = (Badge $(if ($r.tls -eq 'SEM TLS') { 'WARN' } else { 'OK' }) $r.tls); 'Conexões' = $r.conexoes } }
        [void]$out.Append((Det '04' 'Criptografia das conexões ativas' 'Versão de TLS de cada conexão no momento da coleta.' (Tbl $rows 'Usuário', 'Origem', 'TLS', 'Conexões' -Raw 'TLS' -Num 'Conexões' -Data) @($rows).Count))
        $rows = foreach ($u in $usuarios) {
            $sys = & $sysUser $u
            $st = if ($sys) { 'INFO' } elseif ($u.senha_vazia -eq 'SIM' -and $u.bloqueada -ne 'Y') { 'CRIT' } elseif ($u.plugin -eq 'mysql_native_password' -and $u.bloqueada -ne 'Y') { 'WARN' } else { 'OK' }
            [pscustomobject]@{ 'Usuário' = $u.usuario; 'Host' = $u.host; 'Tipo' = $(if ($sys) { 'Sistema/Azure' } elseif ($u.usuario -eq $admin) { 'Administrador' } else { 'Usuário' }); 'Plugin' = $u.plugin; 'Avaliação' = (Badge $st $(switch ($st) { 'CRIT' { 'Senha em branco' } 'WARN' { 'Plugin legado' } 'INFO' { 'Interno' } default { 'OK' } })); 'Bloqueada' = $u.bloqueada; 'Senha alterada em' = $u.senha_alterada_em; 'Exige SSL' = $u.exige_ssl; 'Privilégios globais' = $u.privilegios_globais; 'Sensíveis' = $u.privilegios_sensiveis }
        }
        [void]$out.Append((Det '04' 'Contas de usuário' 'mysql.user. Contas internas do Azure (azure_superuser, mysql.*) são gerenciadas pela Microsoft.' (Tbl $rows 'Usuário', 'Host', 'Tipo', 'Plugin', 'Avaliação', 'Bloqueada', 'Senha alterada em', 'Exige SSL', 'Privilégios globais', 'Sensíveis' -Raw 'Avaliação' -Num 'Privilégios globais' -Data) @($rows).Count))
        $rows = foreach ($r in (Rows $D 'privilegios_banco')) { [pscustomobject]@{ 'Usuário' = $r.usuario; 'Host' = $r.host; 'Banco' = $r.banco; 'Privilégios (de 19)' = $r.privilegios; 'GRANT OPTION' = $r.grant_option } }
        [void]$out.Append((Det '04' 'Privilégios por banco' 'mysql.db.' (Tbl $rows 'Usuário', 'Host', 'Banco', 'Privilégios (de 19)', 'GRANT OPTION' -Num 'Privilégios (de 19)' -Data) @($rows).Count))
    }
    [void]$out.Append('</section></div>')

    # --- Bancos
    [void]$out.Append('<div class="tabpane" id="t-bancos"><section><h2><span class="num">05</span>Bancos de dados</h2><p class="lead">Bancos de usuário, tamanhos, estrutura das tabelas e sites WordPress. Tamanhos vêm do information_schema (podem estar defasados em até 24 h).</p>' + (ChecksArea 'bancos'))
    if ($temDb) {
        $max = [math]::Max([double]1, ($bancos | ForEach-Object { (Int $_.dados_mb) + (Int $_.indices_mb) } | Measure-Object -Maximum).Maximum)
        $bb = foreach ($b in ($bancos | Select-Object -First 15)) { $t = (Int $b.dados_mb) + (Int $b.indices_mb); [pscustomobject]@{ N = $b.banco; P = (100.0 * $t / $max); C = 'db'; T = ("{0} · {1} tabelas" -f (Bytes ($t * 1MB)), $b.tabelas) } }
        [void]$out.Append('<div class="sub-h">Tamanho por banco</div>' + (Card 'Dados + índices' (Bars $bb)) + (Ferramentas))
        $rows = foreach ($b in $bancos) { [pscustomobject]@{ 'Banco' = $b.banco; 'Charset' = $b.charset; 'Collation' = $b.collation_padrao; 'Tabelas' = $b.tabelas; 'Linhas (estim.)' = (Num $b.linhas_estimadas 0); 'Dados' = (Bytes ((Int $b.dados_mb) * 1MB)); 'Índices' = (Bytes ((Int $b.indices_mb) * 1MB)); 'Livre' = (Bytes ((Int $b.livre_mb) * 1MB)); 'Engines' = $b.engines } }
        [void]$out.Append((Det '05' 'Bancos de usuário' '' (Tbl $rows 'Banco', 'Charset', 'Collation', 'Tabelas', 'Linhas (estim.)', 'Dados', 'Índices', 'Livre', 'Engines' -Num 'Tabelas', 'Linhas (estim.)', 'Dados', 'Índices', 'Livre' -Data) $bancos.Count))
        $rows = foreach ($w in @(Lista $D.Wordpress)) { [pscustomobject]@{ 'Banco' = $w.banco; 'Tabela' = $w.tabela; 'Site (siteurl)' = $w.siteurl; 'db_version' = $w.db_version; 'Opções' = $w.opcoes; 'Autoload (qtd)' = $w.autoload_qtd; 'Autoload' = ((Num $w.autoload_kb 0) + ' KB'); 'Transients' = $w.transients } }
        if (@($rows).Count) { [void]$out.Append((Det '05' 'Sites WordPress' 'Tabelas *_options: tamanho das opções carregadas automaticamente em toda requisição.' (Tbl $rows 'Banco', 'Tabela', 'Site (siteurl)', 'db_version', 'Opções', 'Autoload (qtd)', 'Autoload', 'Transients' -Num 'Opções', 'Autoload (qtd)', 'Autoload', 'Transients' -Data) @($rows).Count)) }
        $rows = foreach ($o in (Rows $D 'objetos')) { [pscustomobject]@{ 'Banco' = $o.banco; 'Tabelas' = $o.tabelas; 'Views' = $o.views; 'Rotinas' = $o.rotinas; 'Triggers' = $o.triggers; 'Eventos' = $o.eventos } }
        [void]$out.Append((Det '05' 'Objetos por banco' '' (Tbl $rows 'Banco', 'Tabelas', 'Views', 'Rotinas', 'Triggers', 'Eventos' -Num 'Tabelas', 'Views', 'Rotinas', 'Triggers', 'Eventos' -Data) @($rows).Count))
        $rows = foreach ($e in (Rows $D 'engines')) { [pscustomobject]@{ 'Engine' = $e.engine; 'Tabelas' = $e.tabelas; 'Tamanho' = (Bytes ((Int $e.tamanho_mb) * 1MB)) } }
        [void]$out.Append((Det '05' 'Engines de armazenamento' '' (Tbl $rows 'Engine', 'Tabelas', 'Tamanho' -Num 'Tabelas', 'Tamanho' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'maiores_tabelas')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Engine' = $t.engine; 'Linhas (estim.)' = (Num $t.linhas_estimadas 0); 'Dados' = (Bytes ((Int $t.dados_mb) * 1MB)); 'Índices' = (Bytes ((Int $t.indices_mb) * 1MB)); 'Livre' = (Bytes ((Int $t.livre_mb) * 1MB)); 'Row format' = $t.row_format; 'Collation' = $t.collation_tabela; 'Atualizada em' = $t.atualizada_em } }
        [void]$out.Append((Det '05' 'Maiores tabelas' 'Top 30 por dados + índices.' (Tbl $rows 'Banco', 'Tabela', 'Engine', 'Linhas (estim.)', 'Dados', 'Índices', 'Livre', 'Row format', 'Collation', 'Atualizada em' -Num 'Linhas (estim.)', 'Dados', 'Índices', 'Livre' -Data) @($rows).Count))
        $rows = foreach ($t in $semPk) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Engine' = $t.engine; 'Linhas (estim.)' = (Num $t.linhas_estimadas 0); 'Tamanho' = (Bytes ((Int $t.tamanho_mb) * 1MB)); 'Tem índice único' = $t.tem_indice_unico } }
        [void]$out.Append((Det '05' 'Tabelas sem chave primária' 'Até 300, maiores primeiro.' (Tbl $rows 'Banco', 'Tabela', 'Engine', 'Linhas (estim.)', 'Tamanho', 'Tem índice único' -Num 'Linhas (estim.)', 'Tamanho' -Data) $semPk.Count))
        $rows = foreach ($t in $naoInno) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Engine' = $t.engine; 'Linhas (estim.)' = (Num $t.linhas_estimadas 0); 'Tamanho' = (Bytes ((Int $t.tamanho_mb) * 1MB)) } }
        [void]$out.Append((Det '05' 'Tabelas fora do InnoDB' '' (Tbl $rows 'Banco', 'Tabela', 'Engine', 'Linhas (estim.)', 'Tamanho' -Num 'Linhas (estim.)', 'Tamanho' -Data) $naoInno.Count))
        $rows = foreach ($t in (Rows $D 'fragmentacao')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Dados' = (Bytes ((Int $t.dados_mb) * 1MB)); 'Índices' = (Bytes ((Int $t.indices_mb) * 1MB)); 'Livre' = (Bytes ((Int $t.livre_mb) * 1MB)); '% livre' = $t.pct_livre } }
        [void]$out.Append((Det '05' 'Fragmentação (espaço livre > 64 MB)' 'Espaço recuperável com OPTIMIZE TABLE.' (Tbl $rows 'Banco', 'Tabela', 'Dados', 'Índices', 'Livre', '% livre' -Num 'Dados', 'Índices', 'Livre', '% livre' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'auto_increment')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Coluna' = $t.coluna; 'Tipo' = $t.tipo; 'Próximo valor' = (Num $t.proximo_valor 0); 'Máximo' = (Num $t.valor_maximo 0); '% usado' = $t.pct_usado } }
        [void]$out.Append((Det '05' 'AUTO_INCREMENT acima de 50%' 'sys.schema_auto_increment_columns.' (Tbl $rows 'Banco', 'Tabela', 'Coluna', 'Tipo', 'Próximo valor', 'Máximo', '% usado' -Num 'Próximo valor', 'Máximo', '% usado' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'collations')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Collation' = $t.collation_tabela; 'Tabelas' = $t.tabelas } }
        [void]$out.Append((Det '05' 'Collation das tabelas' '' (Tbl $rows 'Banco', 'Collation', 'Tabelas' -Num 'Tabelas' -Data) @($rows).Count))
        $rows = foreach ($t in $utf3) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabelas' = $t.tabelas; 'Colunas' = $t.colunas } }
        [void]$out.Append((Det '05' 'Colunas em utf8mb3' '' (Tbl $rows 'Banco', 'Tabelas', 'Colunas' -Num 'Tabelas', 'Colunas' -Data) @($rows).Count))
    } else { [void]$out.Append('<p class="note warn">' + (Esc $D.DbStatus) + '</p>') }
    [void]$out.Append('</section></div>')

    # --- Desempenho
    [void]$out.Append('<div class="tabpane" id="t-performance"><section><h2><span class="num">06</span>Desempenho</h2><p class="lead">Contadores acumulados desde o último reinício do MySQL e estatísticas do performance_schema.</p>' + (ChecksArea 'performance'))
    if ($temDb) {
        $upS = [math]::Max([double]1, (Int $StatG['Uptime']))
        $ind = [ordered]@{
            'Uptime' = (Span ([timespan]::FromSeconds($upS))); 'Consultas por segundo (média)' = (Num ((Int $StatG['Questions']) / $upS) 1)
            'Conexões atuais / em execução' = "$($StatG['Threads_connected']) / $($StatG['Threads_running'])"; 'Pico de conexões' = "$($StatG['Max_used_connections']) ($($StatG['Max_used_connections_time']))"
            'max_connections' = $VarG['max_connections']; 'Conexões abertas desde o início' = (Num $StatG['Connections'] 0); 'Aborted_connects / Aborted_clients' = "$(Num $StatG['Aborted_connects'] 0) / $(Num $StatG['Aborted_clients'] 0)"
            'Threads criadas (thread cache)' = (Num $StatG['Threads_created'] 0); 'innodb_buffer_pool_size' = (Bytes (Int $VarG['innodb_buffer_pool_size']))
            'Páginas do buffer pool (total / livres / sujas)' = "$(Num $StatG['Innodb_buffer_pool_pages_total'] 0) / $(Num $StatG['Innodb_buffer_pool_pages_free'] 0) / $(Num $StatG['Innodb_buffer_pool_pages_dirty'] 0)"
            'Leituras lógicas / físicas (buffer pool)' = "$(Num $StatG['Innodb_buffer_pool_read_requests'] 0) / $(Num $StatG['Innodb_buffer_pool_reads'] 0)"
            'Tabelas temporárias (memória / disco)' = "$(Num $StatG['Created_tmp_tables'] 0) / $(Num $StatG['Created_tmp_disk_tables'] 0)"
            'Joins sem índice (Select_full_join)' = (Num $StatG['Select_full_join'] 0); 'Sort_merge_passes' = (Num $StatG['Sort_merge_passes'] 0)
            'Consultas lentas (Slow_queries)' = (Num $StatG['Slow_queries'] 0); 'Locks de linha (esperas / tempo médio ms)' = "$(Num $StatG['Innodb_row_lock_waits'] 0) / $($StatG['Innodb_row_lock_time_avg'])"
            'Table open cache (hits / misses)' = "$(Num $StatG['Table_open_cache_hits'] 0) / $(Num $StatG['Table_open_cache_misses'] 0)"
            'Bytes recebidos / enviados' = "$(Bytes (Int $StatG['Bytes_received'])) / $(Bytes (Int $StatG['Bytes_sent']))"
        }
        [void]$out.Append((Ferramentas) + (Det '06' 'Indicadores do servidor' 'SHOW GLOBAL STATUS / VARIABLES.' (KV $ind) $null))
        $rows = foreach ($q in (Rows $D 'top_queries')) { [pscustomobject]@{ 'Banco' = $q.banco; 'Consulta (normalizada)' = $q.consulta; 'Execuções' = (Num $q.execucoes 0); 'Tempo total (s)' = (Num $q.tempo_total_s 1); 'Médio (ms)' = (Num $q.tempo_medio_ms 2); 'Máx. (ms)' = (Num $q.tempo_max_ms 0); 'Linhas lidas (média)' = (Num $q.linhas_lidas_media 0); 'Linhas retornadas (média)' = (Num $q.linhas_retornadas_media 0); 'Sem índice' = (Num $q.sem_indice 0); 'Tmp em disco' = (Num $q.tmp_em_disco 0); 'Última vez' = $q.ultima_vez } }
        [void]$out.Append((Det '06' 'Top 25 consultas por tempo total' 'performance_schema.events_statements_summary_by_digest.' (Tbl $rows 'Banco', 'Consulta (normalizada)', 'Execuções', 'Tempo total (s)', 'Médio (ms)', 'Máx. (ms)', 'Linhas lidas (média)', 'Linhas retornadas (média)', 'Sem índice', 'Tmp em disco', 'Última vez' -Wide 'Consulta (normalizada)' -Num 'Execuções', 'Tempo total (s)', 'Médio (ms)', 'Máx. (ms)', 'Linhas lidas (média)', 'Linhas retornadas (média)', 'Sem índice', 'Tmp em disco' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'tabelas_mais_acessadas')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Latência total (s)' = (Num $t.latencia_total_s 1); 'Linhas lidas' = (Num $t.linhas_lidas 0); 'Inseridas' = (Num $t.linhas_inseridas 0); 'Atualizadas' = (Num $t.linhas_atualizadas 0); 'Excluídas' = (Num $t.linhas_excluidas 0) } }
        [void]$out.Append((Det '06' 'Tabelas com mais tempo de IO' 'sys.schema_table_statistics.' (Tbl $rows 'Banco', 'Tabela', 'Latência total (s)', 'Linhas lidas', 'Inseridas', 'Atualizadas', 'Excluídas' -Num 'Latência total (s)', 'Linhas lidas', 'Inseridas', 'Atualizadas', 'Excluídas' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'full_scans')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Linhas lidas em full scan' = (Num $t.linhas_lidas_em_full_scan 0); 'Latência (s)' = (Num $t.latencia_s 1) } }
        [void]$out.Append((Det '06' 'Tabelas com leitura completa (full scan)' 'sys.schema_tables_with_full_table_scans: candidatas a novo índice.' (Tbl $rows 'Banco', 'Tabela', 'Linhas lidas em full scan', 'Latência (s)' -Num 'Linhas lidas em full scan', 'Latência (s)' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'indices_nao_usados')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Índice' = $t.indice } }
        [void]$out.Append((Det '06' 'Índices sem uso desde o reinício' 'sys.schema_unused_indexes.' (Tbl $rows 'Banco', 'Tabela', 'Índice' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'indices_redundantes')) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = $t.tabela; 'Índice redundante' = "$($t.indice_redundante) ($($t.colunas_redundante))"; 'Coberto por' = "$($t.indice_dominante) ($($t.colunas_dominante))" } }
        [void]$out.Append((Det '06' 'Índices redundantes' 'sys.schema_redundant_indexes.' (Tbl $rows 'Banco', 'Tabela', 'Índice redundante', 'Coberto por' -Data) @($rows).Count))
        $rows = foreach ($c in (Rows $D 'conexoes')) { [pscustomobject]@{ 'Usuário' = $c.usuario; 'Origem' = $c.origem; 'Banco' = $c.banco; 'Comando' = $c.comando; 'Conexões' = $c.qtd; 'Maior tempo (s)' = $c.maior_tempo_s } }
        [void]$out.Append((Det '06' 'Conexões no momento da coleta' 'information_schema.PROCESSLIST agrupado.' (Tbl $rows 'Usuário', 'Origem', 'Banco', 'Comando', 'Conexões', 'Maior tempo (s)' -Num 'Conexões', 'Maior tempo (s)' -Data) @($rows).Count))
        $rows = foreach ($t in (Rows $D 'transacoes_longas')) { [pscustomobject]@{ 'Thread' = $t.thread; 'Estado' = $t.estado; 'Início' = $t.inicio; 'Duração (s)' = $t.duracao_s; 'Linhas bloqueadas' = $t.linhas_bloqueadas; 'Linhas modificadas' = $t.linhas_modificadas; 'Consulta' = $t.consulta } }
        [void]$out.Append((Det '06' 'Transações abertas há mais de 60 s' 'information_schema.INNODB_TRX.' (Tbl $rows 'Thread', 'Estado', 'Início', 'Duração (s)', 'Linhas bloqueadas', 'Linhas modificadas', 'Consulta' -Wide 'Consulta' -Num 'Duração (s)', 'Linhas bloqueadas', 'Linhas modificadas' -Data) @($rows).Count))
        $rows = foreach ($m in (Rows $D 'memoria')) { [pscustomobject]@{ 'Evento' = $m.evento; 'Memória em uso' = (Bytes (Int $m.bytes)) } }
        [void]$out.Append((Det '06' 'Maiores consumidores de memória' 'performance_schema.memory_summary_global_by_event_name.' (Tbl $rows 'Evento', 'Memória em uso' -Num 'Memória em uso' -Data) @($rows).Count))
        $rows = foreach ($e in (Rows $D 'erros_log')) { [pscustomobject]@{ 'Data/hora' = $e.data_hora; 'Prioridade' = $e.prioridade; 'Código' = $e.codigo; 'Subsistema' = $e.subsistema; 'Mensagem' = $e.mensagem } }
        [void]$out.Append((Det '06' 'Log de erros do MySQL (recentes)' 'performance_schema.error_log: últimas 60 entradas de prioridade System/Error/Warning.' (Tbl $rows 'Data/hora', 'Prioridade', 'Código', 'Subsistema', 'Mensagem' -Wide 'Mensagem' -Data) @($rows).Count))
    } else { [void]$out.Append('<p class="note warn">' + (Esc $D.DbStatus) + '</p>') }
    [void]$out.Append('</section></div>')

    # --- Fim de suporte e upgrade
    [void]$out.Append('<div class="tabpane" id="t-upgrade"><section id="upgrade"><h2><span class="num">07</span>Fim de suporte e upgrade para MySQL 8.4</h2><p class="lead">Ciclo de vida da versão no Azure, prontidão do ambiente e roteiro recomendado.</p>')
    if ($alerta) { [void]$out.Append($alerta) } else { [void]$out.Append('<div class="alerta ok"><h3>Versão com suporte padrão</h3><p>O servidor está na versão ' + (Esc $versao) + '.</p></div>') }
    [void]$out.Append((ChecksArea 'upgrade'))
    [void]$out.Append('<div class="sub-h">Roteiro recomendado</div><div class="card"><ol style="margin:0;padding-left:18px">' +
        '<li>Corrigir os pontos de prontidão acima (contas com mysql_native_password, tabelas sem PK e fora do InnoDB, DEFINER inexistente, nomes reservados).</li>' +
        '<li>Rodar o verificador oficial da Oracle a partir de uma máquina com MySQL Shell 8.4: <code>mysqlsh ' + (Esc $admin) + '@' + (Esc $fqdn) + ' -- util checkForServerUpgrade --target-version=8.4</code> (avisos sobre procedures mysql.az_* podem ser ignorados).</li>' +
        '<li>Testar: restaurar uma cópia point-in-time deste servidor, fazer o upgrade da cópia e validar os sites (plugins/PHP do WordPress) e o tempo de indisponibilidade.</li>' +
        '<li>Antes do upgrade em produção: backup sob demanda (portal: Backup e restauração &gt; Backup agora), comunicar a janela e verificar <code>XA RECOVER;</code>.</li>' +
        '<li>Se houver réplicas de leitura, atualizar as réplicas primeiro.</li>' +
        '<li>Executar o upgrade in-place: portal (Visão geral &gt; Versão MySQL &gt; Atualizar) ou <code>az mysql flexible-server upgrade -g ' + (Esc (G $s 'resourceGroup')) + ' -n ' + (Esc $nome) + ' --version 8.4</code>. Há indisponibilidade durante o processo e não existe downgrade (volta só por restauração do backup em novo servidor).</li>' +
        '<li>Para reduzir a indisponibilidade em bancos grandes: criar réplica de leitura, atualizar a réplica para 8.4, parar as escritas, promover a réplica e apontar a aplicação para ela.</li>' +
        '<li>Após o upgrade: conferir parâmetros do servidor, conexões das aplicações e métricas por alguns dias.</li></ol></div>')
    [void]$out.Append('<p class="fonte">Fontes: aviso exibido no portal do Azure para este servidor; <a href="https://learn.microsoft.com/azure/mysql/concepts-version-policy">Azure Database for MySQL version support policy</a>; <a href="https://learn.microsoft.com/azure/mysql/flexible-server/how-to-upgrade">Major version upgrade in Azure Database for MySQL</a>. Datas do ciclo de vida conferidas em 10/12/2026 (ajustáveis pelos parâmetros -FimSuportePadrao80, -FimSuportePadrao80Doc e -FimSuporteEstendido80).</p>' + (Ferramentas))
    if ($temDb) {
        $rows = foreach ($u in $nativos) { [pscustomobject]@{ 'Usuário' = $u.usuario; 'Host' = $u.host; 'Senha alterada em' = $u.senha_alterada_em; 'Ajuste sugerido' = ("ALTER USER '{0}'@'{1}' IDENTIFIED WITH caching_sha2_password BY '<nova senha>';" -f $u.usuario, $u.host) } }
        [void]$out.Append((Det '07' 'Contas com mysql_native_password' 'Validar antes se o conector da aplicação suporta caching_sha2_password (PHP 7.4+ com mysqlnd suporta).' (Tbl $rows 'Usuário', 'Host', 'Senha alterada em', 'Ajuste sugerido' -Wide 'Ajuste sugerido' -Data) @($rows).Count))
        $rows = foreach ($r in $reserv) { [pscustomobject]@{ 'Tipo' = $r.tipo; 'Banco' = $r.banco; 'Tabela' = $r.tabela; 'Coluna' = $r.coluna } }
        [void]$out.Append((Det '07' 'Nomes que viram palavra reservada no 8.4' '' (Tbl $rows 'Tipo', 'Banco', 'Tabela', 'Coluna' -Data) @($rows).Count))
        $rows = foreach ($r in $orfaos) { [pscustomobject]@{ 'Tipo' = $r.tipo; 'Banco' = $r.banco; 'Objeto' = $r.objeto; 'DEFINER' = $r.definer } }
        [void]$out.Append((Det '07' 'Objetos com DEFINER inexistente' '' (Tbl $rows 'Tipo', 'Banco', 'Objeto', 'DEFINER' -Data) @($rows).Count))
    }
    [void]$out.Append('</section></div>')

    # --- Checklist e observações
    [void]$out.Append('<div class="tabpane" id="t-checklist"><section id="checklist"><h2><span class="num">08</span>Checklist do assessment</h2><p class="lead">Todas as verificações executadas, agrupadas por categoria.</p><div class="tw"><table><thead><tr><th>Indicador</th><th>Valor</th><th>Status</th><th>Observação</th></tr></thead><tbody>')
    foreach ($g in ($Script:Checks | Group-Object Cat | Sort-Object Name)) {
        [void]$out.Append('<tr class="grp"><td colspan="4">' + (Esc $g.Name) + '</td></tr>')
        foreach ($x in $g.Group) { [void]$out.Append('<tr><td>' + (Esc $x.Ind) + '</td><td class="n">' + (Esc $x.Val) + '</td><td>' + (Badge $x.Status) + '</td><td class="obs">' + (Esc $x.Obs) + '</td></tr>') }
    }
    [void]$out.Append('</tbody></table></div></section><section id="coleta"><h2><span class="num">09</span>Observações da coleta</h2><p class="lead">Itens que não puderam ser coletados (sem permissão, recurso indisponível ou versão do Azure CLI). Nenhuma alteração foi feita no Azure nem no banco.</p>')
    [void]$out.Append('<p class="note' + $(if ($temDb) { '' } else { ' warn' }) + '">Banco de dados: ' + (Esc $D.DbStatus) + '</p>')
    $notas = @(Lista $D.Notas | Sort-Object 'Seção' -Unique)
    [void]$out.Append($(if ($notas.Count) { Tbl $notas 'Seção', 'Mensagem' -Wide 'Mensagem' } else { '<p class="empty">Todas as coletas foram concluídas sem erro.</p>' }))
    [void]$out.Append('</section></div>')

    [void]$out.Append('<footer class="foot"><img alt="Solo Network - Rod. João Leopoldo Jacomel, 12.162 - Pinhais/PR - 0800 604 9596 - www.solonetwork.com.br" src="data:image/png;base64,' + $Script:RodapeB64 + '"/><div class="gen">' + (Esc $D.Versao) + ' · dados coletados em ' + (Dt $agora) + '</div></footer></div></body></html>')
    Write-Host ("  Crítico: {0} · Atenção: {1} · OK: {2} · Info: {3}" -f $nCrit, $nWarn, $nOk, $nInfo) -ForegroundColor Yellow
    return $out.ToString()
}

# =================================================================================================
#  Execução
# =================================================================================================
function Salvar-Html($D, [string]$html) {
    $nome = ("$(G $D.Servidor 'name')" -replace '[\\/:*?"<>|]', '_')
    $stamp = ([datetime]$D.ColetadoEm).ToString('yyyyMMdd_HHmm')
    $arq = Join-Path $PastaSaida ("Assessment_MySQL_{0}_{1}.html" -f $nome, $stamp)
    [IO.File]::WriteAllText($arq, $html, (New-Object System.Text.UTF8Encoding($true)))
    Write-Host "  Relatório: $arq" -ForegroundColor Green
    if ($Abrir) { Invoke-Item -LiteralPath $arq }
    return $arq
}

function Main {
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
    $Global:OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    if (-not (Test-Path -LiteralPath $PastaSaida)) { New-Item -ItemType Directory -Path $PastaSaida -Force | Out-Null }
    Write-Host "$($Script:Versao) - Solo Network" -ForegroundColor Cyan

    # Modo reprocessamento: só gera o HTML a partir de .json
    if ($ArquivoColeta.Count) {
        foreach ($f in $ArquivoColeta) {
            $D = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($Cliente) { $D.Cliente = $Cliente }
            Write-Host "Coleta $f" -ForegroundColor Cyan
            [void](Salvar-Html $D (Gerar-Html $D))
        }
        return
    }

    $Script:AzExe = Get-Command az -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if (-not $Script:AzExe) {
        Write-Error 'Azure CLI (az) não encontrado. Instale (https://aka.ms/installazurecliwindows) ou rode no Azure Cloud Shell.'
        return
    }
    if ($Assinatura) { & $Script:AzExe account set --subscription $Assinatura --only-show-errors; if ($LASTEXITCODE -ne 0) { Write-Error "Não foi possível selecionar a assinatura '$Assinatura'. Rode 'az login' antes."; return } }
    $conta = $null
    try { $conta = Invoke-Az @('account', 'show') } catch { }
    if (-not $conta) { Write-Error "Azure CLI sem login. Rode 'az login' e tente de novo."; return }
    Write-Host "Assinatura: $($conta.name) ($($conta.id))"

    $a = @('mysql', 'flexible-server', 'list')
    if ($GrupoRecursos) { $a += @('-g', $GrupoRecursos) }
    $lista = @(Invoke-Az $a | Where-Object { $null -ne $_ })
    if ($Servidores.Count) { $lista = @($lista | Where-Object { $_.name -in $Servidores }) }
    if ($lista.Count -eq 0) { Write-Warning 'Nenhum Azure Database for MySQL Flexible Server encontrado com os filtros informados.'; return }
    Write-Host ("Servidores: {0}" -f (($lista | ForEach-Object { $_.name }) -join ', '))

    # Script SQL
    $secoes = [ordered]@{}
    if (-not $SemBanco) {
        $sqlArq = if ($ArquivoSql) { $ArquivoSql } else { Join-Path $PSScriptRoot 'MySQL_Assessment_Coleta.sql' }
        if (Test-Path -LiteralPath $sqlArq) {
            $txt = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $sqlArq).Path, [System.Text.Encoding]::UTF8)
            $partes = [regex]::Split($txt, '(?m)^--\s*@secao\s+(\S+)\s*$')
            for ($i = 1; $i -lt $partes.Count; $i += 2) { $secoes[$partes[$i]] = $partes[$i + 1].Trim() }
        } else { Write-Warning "Script SQL não encontrado ($sqlArq). Será gerado só com dados de plataforma." }
        $Script:MySqlExe = if ($secoes.Count) { Find-MySql } else { $null }
        if ($secoes.Count -and -not $Script:MySqlExe) { Write-Warning 'Cliente mysql não encontrado (instale o MySQL Workbench ou use -MySqlExe). Será gerado só com dados de plataforma.' }
        if ($Script:MySqlExe) {
            $ver = (& $Script:MySqlExe --version 2>&1 | Out-String)
            $Script:SslArgs = if ($ver -match 'MariaDB') { @('--ssl') } else { @('--ssl-mode=REQUIRED') }
            Write-Host "Cliente mysql: $($Script:MySqlExe)"
        }
    }

    $senhaComum = $null
    foreach ($s in $lista) {
        $senha = ''
        if (-not $SemBanco -and $Script:MySqlExe) {
            if ($env:MYSQL_ASSESSMENT_SENHA) { $senha = $env:MYSQL_ASSESSMENT_SENHA }
            elseif ($MesmaSenha -and $null -ne $senhaComum) { $senha = $senhaComum }
            else {
                $u = if ($Usuario) { $Usuario } else { $s.administratorLogin }
                $sec = Read-Host -AsSecureString ("Senha de '{0}' em {1} (Enter = pular o banco)" -f $u, $s.name)
                $senha = Senha-Texto $sec
                if ($MesmaSenha) { $senhaComum = $senha }
            }
        }
        $D = Coletar-Servidor $s $conta $senha $secoes
        $nome = ("$($s.name)" -replace '[\\/:*?"<>|]', '_')
        $json = Join-Path $PastaSaida ("Coleta_MySQL_{0}_{1}.json" -f $nome, $Script:Agora.ToString('yyyyMMdd_HHmm'))
        [IO.File]::WriteAllText($json, ($D | ConvertTo-Json -Depth 12 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "  Dados brutos: $json" -ForegroundColor DarkGray
        $D2 = Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json   # mesmo caminho do reprocessamento
        [void](Salvar-Html $D2 (Gerar-Html $D2))
    }
    Write-Host ''
    Write-Host 'Concluído. Envie os arquivos .html (e os .json, se quiser reprocessar) para a Solo Network.' -ForegroundColor Green
}

# =================================================================================================
#  Recursos visuais Solo Network (papel timbrado e estilo do relatório padrão). Não editar.
# =================================================================================================
$Script:Cabecalho = @'
<html lang="pt-BR"><head><meta charset="utf-8"/><meta content="width=device-width, initial-scale=1" name="viewport"/><title>{{TITULO}}</title><link href="https://fonts.googleapis.com/css2?family=Lato:wght@400;700&amp;display=swap" rel="stylesheet"/><style>:root{--red:#D32225;--red-dk:#A72A2B;--ink:#2F2F2E;--ink2:#3C3C3B;--muted:#76766F;--line:#E4E4E1;--soft:#F6F6F4;--bg:#EDEDEA;--ok:#2E7D4F;--ok-bg:#E6F2EA;--warn:#A86400;--warn-bg:#FFF2DB;--crit:#B3121B;--crit-bg:#FBE3E4;--info:#4F6272;--info-bg:#E9EEF2}
*{box-sizing:border-box}
html{background:var(--bg)}
body{margin:0;padding:32px 16px;background:var(--bg);color:var(--ink);font:14px/1.5 "Lato","Segoe UI",Roboto,Helvetica,Arial,sans-serif;-webkit-print-color-adjust:exact;print-color-adjust:exact}
.page{position:relative;max-width:1180px;margin:0 auto;background:#fff url(data:image/png;base64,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) no-repeat right 0 top 28px;background-size:190px auto;box-shadow:0 2px 24px rgba(0,0,0,.08);padding:56px 64px 28px 76px;overflow:hidden}
.page::before{content:"";position:absolute;left:0;top:92px;width:30px;height:168px;background:url(data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADoAAAE+CAYAAADcXQOKAAADLUlEQVR42u3awW2jUBDG8c+R70kHDpflwCEuwR04JTgVrDvYlEAHSzogFYR0gKXlwAnTAa6APSxICDmJLewsvPmP5IMPHH4eZt578zyr61oW4kZG4kaSMs9fZp5/7zJ09uf+Ryxp3XzfSUraT1DklUvQz4r0vYNOXIZ249DLduoqtB9lD753FdqPUdf3JaGjru9rQkdV398FPQaPv7O+/xf0WGOLJUXXyvZYoH102KArl6Hd1zuUFF4CPGboRcFTOL3cSvolKc08f2XhmLaQ9JZ5fph5/p2F8+hPSUnm+UsLB++HBrtyHdrW7lvm+RvXoW38PgXryszoS6xLw7HwswblEvRWUvzR0uPauHMhKbIAlaT1sWXH1QF2ZAW66Hdhl68ktlagD93lxvVLpo0V6KMV6KK9JbRwP7qyAjWT0aUV6J0VqIACBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoU6PCorEBTK9C9FWhiAVoGRW4io4mVrhtagJZBkacWoM8WNgxlUOSRBejWwhbwNSjy2HXoQdLGwqZ+FRR55Tr0qbucuAp96ndZF6FfIiVpPvHG8xgUeeLyhGHXNJ7k1AemCH1pkOk5D03p1S0lbY9tBlyBHprjVvjRGukC9EXSczslGBLzkb6i0dAMjhVaSoolRec2mbFDD/o3z4klJZd4NccEfe/A0u/+Za8J3bVZO2dhnwK0rbOkyVqlEcV8YJ11YXuNOM6FvnZgqSYU8xPqrG0giSYc8yZL6ynU2ZCY1XWtzPOXkqqx19lgqIUw8x+GvxtS+i0JqTS8AAAAAElFTkSuQmCC) no-repeat left top;background-size:100% 100%}
a{color:inherit}
h1,h2,h3{font-weight:700;color:var(--ink2);margin:0}
.cover{position:relative;padding:8px 210px 30px 0;border-bottom:1px solid var(--line)}
.kicker{font-size:12px;letter-spacing:.18em;text-transform:uppercase;color:var(--red);font-weight:700}
.cover h1{font-size:30px;line-height:1.2;margin:10px 0 4px;letter-spacing:-.01em}
.client{font-size:16px;color:var(--muted)}
.client b{color:var(--ink2)}
.server{margin:22px 0 0;display:flex;flex-direction:column}
.server .lbl{font-size:11px;letter-spacing:.14em;text-transform:uppercase;color:var(--muted)}
.server .val{font-size:26px;font-weight:700;color:var(--ink2);font-variant-numeric:tabular-nums;word-break:break-all}
.meta{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px 24px;margin-top:22px}
.meta div{border-left:3px solid var(--red);padding:2px 0 2px 10px}
.meta span{display:block;font-size:11px;letter-spacing:.08em;text-transform:uppercase;color:var(--muted)}
.meta b{display:block;font-size:14px;color:var(--ink2);word-break:break-word}
.toc{display:flex;flex-wrap:wrap;gap:6px 18px;padding:14px 0;border-bottom:1px solid var(--line);font-size:13px}
.toc a{text-decoration:none;color:var(--muted)}
.toc a:hover{color:var(--red)}
.toc a b{color:var(--red);margin-right:6px}
section{margin-top:40px}
h2{display:flex;align-items:baseline;gap:12px;font-size:21px;margin-bottom:16px;padding-bottom:8px;border-bottom:2px solid var(--ink2)}
h2 .num{color:var(--red);font-size:15px;letter-spacing:.06em}
h3{font-size:15px;margin-bottom:12px}
.lead{color:var(--muted);margin:-6px 0 16px;max-width:820px}
.exec{display:grid;grid-template-columns:230px 1fr;gap:24px;align-items:stretch}
.gauge{display:flex;flex-direction:column;align-items:center;justify-content:center;background:var(--soft);border-radius:10px;padding:18px}
.gauge svg{width:150px;height:150px}
.gauge .pct{font-size:30px;font-weight:700;fill:var(--ink2)}
.gauge .cap{font-size:12px;color:var(--muted);text-align:center;margin-top:6px;max-width:170px}
.counts{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px}
.cnt{border-radius:10px;padding:16px 18px;background:var(--soft);display:flex;flex-direction:column;justify-content:space-between;border-top:4px solid var(--info)}
.cnt span{font-size:12px;letter-spacing:.1em;text-transform:uppercase;color:var(--muted);font-weight:700}
.cnt b{font-size:40px;line-height:1.1;color:var(--ink2);font-variant-numeric:tabular-nums}
.cnt em{font-style:normal;font-size:12px;color:var(--muted)}
.cnt.crit{border-top-color:var(--crit)}.cnt.crit b{color:var(--crit)}
.cnt.warn{border-top-color:var(--warn)}.cnt.warn b{color:var(--warn)}
.cnt.ok{border-top-color:var(--ok)}.cnt.ok b{color:var(--ok)}
.kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px;margin-top:16px}
.kpi{border:1px solid var(--line);border-radius:10px;padding:14px 16px;background:#fff}
.kpi .k{display:block;font-size:11px;letter-spacing:.08em;text-transform:uppercase;color:var(--muted)}
.kpi .v{display:block;font-size:24px;font-weight:700;color:var(--ink2);line-height:1.3;font-variant-numeric:tabular-nums;word-break:break-word}
.kpi .s{display:block;font-size:12px;color:var(--muted)}
.grid2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px}
.card{border:1px solid var(--line);border-radius:10px;padding:18px 20px;background:#fff}
.card+.card{margin-top:0}
.grid2+.card{margin-top:16px}
.hb{display:grid;grid-template-columns:minmax(0,34%) 1fr auto;gap:4px 12px;align-items:center;font-size:13px}
.hb .n{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--ink2)}
.hb .t{color:var(--muted);font-variant-numeric:tabular-nums;white-space:nowrap;text-align:right}
.bar{height:10px;border-radius:5px;background:var(--line);overflow:hidden}
.bar i{display:block;height:100%;border-radius:5px;background:var(--ink2);font-size:0;line-height:0;color:transparent}
.bar i.ok{background:var(--ok)}.bar i.warn{background:var(--warn)}.bar i.crit{background:var(--crit)}.bar i.db{background:var(--red)}
.empty{color:var(--muted);font-style:italic;font-size:13px}
.cpu svg{width:100%;height:170px;display:block}
.cpu .grid{stroke:var(--line);stroke-width:1}
.cpu .ax{font-size:10px;fill:var(--muted)}
.cpu .l-sql{fill:none;stroke:var(--red);stroke-width:2}
.cpu .l-oth{fill:none;stroke:#9A9A94;stroke-width:1.5;stroke-dasharray:4 3}
.legend{display:flex;gap:18px;font-size:12px;color:var(--muted);margin-top:6px}
.legend span::before{content:"";display:inline-block;width:14px;height:3px;margin-right:6px;vertical-align:middle;background:var(--red)}
.legend span.o::before{background:#9A9A94}
.tw{overflow-x:auto;border:1px solid var(--line);border-radius:8px}
table{width:100%;border-collapse:collapse;font-size:12.5px}
th{background:var(--ink2);color:#fff;text-align:left;font-weight:700;padding:8px 10px;white-space:nowrap;font-size:11.5px;letter-spacing:.02em}
td{padding:7px 10px;border-top:1px solid var(--line);vertical-align:top}
tbody tr:nth-child(even) td{background:#FAFAF8}
td.n{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}
table.data td{white-space:nowrap;max-width:520px;overflow:hidden;text-overflow:ellipsis}
table.data td.w{white-space:normal;min-width:260px}
tr.grp td{background:var(--soft)!important;font-weight:700;color:var(--ink2);font-size:12px;letter-spacing:.06em;text-transform:uppercase;border-top:1px solid #d6d6d2}
.b{display:inline-block;padding:1px 8px;border-radius:10px;font-size:11px;font-weight:700;letter-spacing:.03em;white-space:nowrap;background:var(--info-bg);color:var(--info)}
.b.ok{background:var(--ok-bg);color:var(--ok)}
.b.warn{background:var(--warn-bg);color:var(--warn)}
.b.crit{background:var(--crit-bg);color:var(--crit)}
td.obs{color:var(--muted)}
.chips{display:flex;flex-wrap:wrap;gap:6px;margin-bottom:16px}
.chips a{text-decoration:none;font-size:12px;border:1px solid var(--line);border-radius:14px;padding:3px 10px;color:var(--ink2);background:#fff}
.chips a:hover{border-color:var(--red);color:var(--red)}
.chips a b{color:var(--red);margin-right:4px}
details{border:1px solid var(--line);border-radius:10px;margin-bottom:10px;background:#fff}
details[open]{padding-bottom:14px}
summary{cursor:pointer;list-style:none;padding:12px 16px;display:flex;align-items:center;gap:12px;font-weight:700;color:var(--ink2)}
summary::-webkit-details-marker{display:none}
summary::before{content:"+";width:18px;height:18px;border-radius:50%;background:var(--soft);color:var(--red);display:inline-flex;align-items:center;justify-content:center;font-size:14px;flex:none}
details[open]>summary::before{content:"\2212"}
summary .g{color:var(--red);font-size:12px;letter-spacing:.05em}
summary .c{margin-left:auto;font-weight:400;font-size:12px;color:var(--muted)}
details>.desc,details>.tw,details>.note{margin:0 16px}
details>.desc{color:var(--muted);font-size:13px;margin-bottom:10px}
.note{background:var(--soft);border-left:3px solid var(--info);padding:10px 14px;border-radius:4px;font-size:13px}
.note.warn{border-left-color:var(--warn)}
.foot{margin-top:48px;padding-top:18px}
.foot img{display:block;width:100%;max-width:1106px;height:auto}
.gen{margin-top:10px;font-size:11px;color:var(--muted);text-align:right}
@media (max-width:900px){.page{padding:36px 20px 20px 34px;background-size:120px auto}.page::before{width:18px;height:110px;top:60px}.cover{padding-right:0}.meta,.counts,.kpis{grid-template-columns:repeat(2,minmax(0,1fr))}.exec,.grid2{grid-template-columns:1fr}.cover h1{font-size:24px}}
@media print{html,body{background:#fff}body{padding:0;font-size:11px}.page{box-shadow:none;max-width:none;padding:10mm 8mm 10mm 14mm}.toc,.chips{display:none}details{break-inside:auto}details>summary::before{display:none}section{break-inside:auto}h2{break-after:avoid}.card,.kpi,.cnt,tr{break-inside:avoid}table.data td{white-space:normal;max-width:none}.tw{overflow:visible;border:0}}
@page{size:A4;margin:10mm}
.kv tbody th{vertical-align:top;padding:7px 10px;background:#FAFAF8;color:var(--ink2);font-weight:700;font-size:12px;letter-spacing:0;border-top:1px solid var(--line);width:1%;white-space:nowrap}
table.kv td{white-space:normal}
.sub{margin:-6px 0 10px;font-size:12px;color:var(--muted)}
.cpu svg{height:auto}
p.empty{margin:0}
details>.note{margin-top:10px}
.tools{display:flex;gap:8px;margin:-4px 0 12px}
.tools button{font:inherit;font-size:12px;border:1px solid var(--line);background:#fff;color:var(--ink2);border-radius:6px;padding:4px 12px;cursor:pointer}
.tools button:hover{border-color:var(--red);color:var(--red)}
@media print{.tools{display:none}}
table.data td.w{min-width:460px}</style><script>function tg(o){document.querySelectorAll("details").forEach(function(d){d.open=o})}function ab(){var e=document.getElementById(location.hash.substring(1));if(e){if(e.tagName=="DETAILS"){e.open=true}}}window.addEventListener("hashchange",ab);window.addEventListener("load",ab);window.addEventListener("beforeprint",function(){tg(true)});</script><style>
.tabs{position:sticky;top:0;z-index:5;display:flex;flex-wrap:wrap;gap:0 2px;background:#fff;border-bottom:1px solid var(--line);margin:0 -8px;padding:0 8px}
.tabs button{font:inherit;font-size:12.5px;color:var(--muted);background:none;border:0;border-bottom:3px solid transparent;padding:12px 7px 10px;cursor:pointer;white-space:nowrap}
.tabs button:hover{color:var(--ink2)}
.tabs button.on{color:var(--red);border-bottom-color:var(--red);font-weight:700}
.tabs button .n{display:inline-block;min-width:17px;height:17px;line-height:17px;border-radius:9px;font-size:10px;font-weight:700;text-align:center;margin-left:4px;padding:0 4px}
.tabs button .n.crit{background:var(--crit-bg);color:var(--crit)} .tabs button .n.warn{background:var(--warn-bg);color:var(--warn)}
.tabpane{display:none}
.tabpane.on{display:block}
.tabpane>section:first-child{margin-top:28px}
.sub-h{font-size:15px;font-weight:700;color:var(--ink2);margin:26px 0 10px}
@media print{.tabs{display:none}.tabpane{display:block!important;break-before:page}.tabpane:first-of-type{break-before:auto}}
</style><script>function tab(id){document.querySelectorAll('.tabpane').forEach(function(p){p.classList.toggle('on',p.id=='t-'+id)});document.querySelectorAll('.tabs button').forEach(function(b){b.classList.toggle('on',b.getAttribute('data-t')==id)});if(history.replaceState){history.replaceState(null,'','#'+id)}window.scrollTo(0,document.querySelector('.tabs').offsetTop)}window.addEventListener('load',function(){var h=location.hash.substring(1);tab(document.getElementById('t-'+h)?h:'geral')});window.addEventListener('beforeprint',function(){document.querySelectorAll('details').forEach(function(d){d.open=true})});</script></head><body><div class="page">
'@

$Script:RodapeB64 = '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'

Main
