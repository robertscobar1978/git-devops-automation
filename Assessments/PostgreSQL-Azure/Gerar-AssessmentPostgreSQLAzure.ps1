<#
.SYNOPSIS
    PostgreSQL Assessment v1 (Solo Network) para Azure Database for PostgreSQL - Flexible Server.
    Coleta somente leitura (plataforma Azure + banco de dados) e gera um relatório HTML por servidor no padrão Solo.

.DESCRIPTION
    Plataforma (Azure CLI, precisa de 'az login' com permissão de leitura na assinatura):
      - SKU, camada, vCores, storage, IOPS, crescimento automático, versão e estado.
      - Backup (retenção, geo-redundância, backups existentes), alta disponibilidade e réplicas de leitura.
      - Rede (acesso público/privado, VNet, regras de firewall), janela de manutenção, autenticação (senha / Entra ID).
      - Parâmetros do servidor (valores alterados do padrão), administradores Microsoft Entra, Defender.
      - Configurações de diagnóstico, alertas de métricas, bloqueios de recurso, Azure Advisor.
      - Métricas do Azure Monitor (CPU, memória, IOPS, storage, conexões, IDs de transação) dos últimos N dias.
    Banco de dados (cliente psql, usuário administrador do servidor; opcional):
      - Executa as seções de PostgreSQL_Assessment_Coleta.sql (somente SELECT), no banco postgres e em cada banco de usuário.
      - Parâmetros, bancos e tamanhos, roles, conexões e TLS, sessões longas, bloqueios, replicação e slots, checkpoints,
        top queries (pg_stat_statements), extensões, tuplas mortas/vacuum, wraparound, tabelas sem PK, índices não usados,
        duplicados e inválidos, FKs sem índice, sequências perto do limite.
    Relatório: ciclo de vida da versão no Azure (suporte padrão / suporte estendido pago) e prontidão para upgrade de versão principal.

    Nenhuma configuração do Azure ou do PostgreSQL é alterada.
    Além do HTML, grava um arquivo .json com os dados brutos da coleta (pode ser reprocessado com -ArquivoColeta).

.EXAMPLE
    # Todos os servidores PostgreSQL Flexible da assinatura (pede a senha do admin de cada servidor; Enter pula o banco)
    .\Gerar-AssessmentPostgreSQLAzure.ps1 -Assinatura "Azure - PROD" -Cliente "Solo Network"

.EXAMPLE
    # Só dois servidores, abrindo os relatórios no final
    .\Gerar-AssessmentPostgreSQLAzure.ps1 -Servidores aigovernance-prd-postgresql-server, cloudsailor-prd-postgresql-server -Abrir

.EXAMPLE
    # Login com a sua conta Microsoft Entra (servidor com autenticação Entra habilitada)
    .\Gerar-AssessmentPostgreSQLAzure.ps1 -Servidores aigovernance-prd-postgresql-server -EntraId -Usuario "nome@empresa.com.br"

.EXAMPLE
    # Regerar o HTML a partir de um .json de coleta já existente
    .\Gerar-AssessmentPostgreSQLAzure.ps1 -ArquivoColeta .\Coleta_PostgreSQL_aigovernance-prd-postgresql-server_20261216_1030.json
#>
[CmdletBinding()]
param(
    # Nome ou ID da assinatura. Vazio = assinatura atual do 'az account show'.
    [string]$Assinatura = '',

    # Filtra por grupo de recursos (opcional).
    [string]$GrupoRecursos = '',

    # Nomes dos servidores a avaliar (opcional). Vazio = todos os PostgreSQL Flexible Server da assinatura.
    [string[]]$Servidores = @(),

    [string]$Cliente = '',

    [string]$PastaSaida = (Get-Location).Path,

    # Script SQL de coleta. Padrão: PostgreSQL_Assessment_Coleta.sql na mesma pasta deste script.
    [string]$ArquivoSql = '',

    # Caminho do psql (psql.exe). Vazio = procura no PATH, no PostgreSQL e no pgAdmin 4.
    [string]$PsqlExe = '',

    # Usuário para conectar no banco. Vazio = administrador do servidor (administratorLogin).
    [string]$Usuario = '',

    # Usa um token da conta logada no 'az login' como senha (autenticação Microsoft Entra). Exige -Usuario.
    [switch]$EntraId,

    # Pede a senha uma vez e usa para todos os servidores.
    [switch]$MesmaSenha,

    # Não conecta no banco: só dados de plataforma (Azure).
    [switch]$SemBanco,

    # Bancos a analisar (opcional). Vazio = todos os bancos de usuário que aceitam conexão.
    [string[]]$Bancos = @(),

    # Limite de bancos analisados por servidor.
    [int]$MaxBancos = 60,

    # Janela (dias) das métricas do Azure Monitor.
    [int]$DiasMetricas = 7,

    # Gera o HTML a partir de arquivos .json de coleta (não acessa Azure nem banco).
    [string[]]$ArquivoColeta = @(),

    # Versão principal recomendada como destino de upgrade.
    [string]$VersaoDestino = '18',

    # Abre o relatório no navegador ao final.
    [switch]$Abrir
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$Script:Versao  = 'PostgreSQL Azure Assessment v1'
$Script:CI      = [Globalization.CultureInfo]::GetCultureInfo('pt-BR')
$Script:Agora   = Get-Date
$Script:Checks  = New-Object System.Collections.Generic.List[object]
$Script:Notas   = New-Object System.Collections.Generic.List[object]
$Script:SecN    = 0
$Script:BancosSistema = @('azure_maintenance', 'azure_sys', 'template0', 'template1')

# Ciclo de vida das versões no Azure Database for PostgreSQL (Microsoft Learn, consultado em 16/12/2026).
#  Padrao = fim do suporte padrão do Azure; Cobranca = início da cobrança do suporte estendido; Estendido = fim do suporte estendido.
$Script:CicloPg = [ordered]@{
    '11' = @{ Padrao = '2026-07-31'; Cobranca = '2026-09-01'; Estendido = '2027-03-31' }
    '12' = @{ Padrao = '2026-07-31'; Cobranca = '2026-09-01'; Estendido = '2027-11-13' }
    '13' = @{ Padrao = '2026-07-31'; Cobranca = '2026-09-01'; Estendido = '2028-11-12' }
    '14' = @{ Padrao = '2027-01-31'; Cobranca = '2027-02-01'; Estendido = '2029-11-11' }
    '15' = @{ Padrao = '2027-11-11'; Cobranca = ''; Estendido = '' }
    '16' = @{ Padrao = '2028-11-09'; Cobranca = ''; Estendido = '' }
    '17' = @{ Padrao = '2029-11-08'; Cobranca = ''; Estendido = '' }
    '18' = @{ Padrao = '2030-11-14'; Cobranca = ''; Estendido = '' }
    '19' = @{ Padrao = '2031-11-12'; Cobranca = ''; Estendido = '' }
}

# =================================================================================================
#  Funções auxiliares (mesmo padrão visual dos assessments SQL Server, Hyper-V e MySQL)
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

function Sim($v) { "$v" -match '^(?i)(t|true|1|on|yes)$' }

# Executa um comando SQL no psql (saída CSV) e devolve as linhas como objetos. Conexão pelas variáveis PG* do ambiente.
function Invoke-Psql([string]$banco, [string]$sql) {
    $q = [IO.Path]::GetTempFileName(); $o = [IO.Path]::GetTempFileName(); $err = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($q, $sql, (New-Object System.Text.UTF8Encoding($false)))
        $env:PGDATABASE = $banco
        & $Script:PsqlExe --csv -X -q -v ON_ERROR_STOP=1 -f $q -o $o 2> $err | Out-Null
        if ($LASTEXITCODE -ne 0) {
            $m = (Get-Content -LiteralPath $err -Encoding UTF8 -ErrorAction SilentlyContinue | Where-Object { $_ -notmatch '^\s*(LINE|\^|HINT)' }) -join ' '
            throw ("$m".Trim() -replace '^psql:[^:]*:\d+:\s*', '')
        }
        $txt = [IO.File]::ReadAllText($o, [System.Text.Encoding]::UTF8)
        if (-not $txt.Trim()) { return , @() }
        return , @($txt | ConvertFrom-Csv)
    } finally { Remove-Item -LiteralPath $q, $o, $err -ErrorAction SilentlyContinue }
}

function Find-Psql {
    if ($PsqlExe) { if (Test-Path -LiteralPath $PsqlExe) { return (Resolve-Path -LiteralPath $PsqlExe).Path }; Write-Warning "psql não encontrado em $PsqlExe"; return $null }
    $c = Get-Command psql -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path "$env:LOCALAPPDATA" 'Programs')) | Where-Object { $_ }
    foreach ($b in $bases) {
        foreach ($pad in 'PostgreSQL\*\bin\psql.exe', 'pgAdmin 4\runtime\psql.exe', 'pgAdmin 4\*\runtime\psql.exe') {
            $f = Get-ChildItem -Path (Join-Path $b $pad) -ErrorAction SilentlyContinue | Sort-Object { [int](($_.FullName -replace '^.*PostgreSQL\\(\d+).*$', '$1') -replace '\D', '0') } -Descending | Select-Object -First 1
            if ($f) { return $f.FullName }
        }
    }
    return $null
}

# Lê o arquivo .sql e separa as seções ("-- @secao nome [escopo=banco|pgss] [min=N] [max=N]").
function Ler-Secoes([string]$arq) {
    $txt = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $arq).Path, [System.Text.Encoding]::UTF8)
    $partes = [regex]::Split($txt, '(?m)^--\s*@secao\s+(.+?)\s*$')
    $lista = New-Object System.Collections.Generic.List[object]
    for ($i = 1; $i -lt $partes.Count; $i += 2) {
        $tk = $partes[$i].Split(' ', [StringSplitOptions]::RemoveEmptyEntries)
        $o = [ordered]@{ Nome = $tk[0]; Escopo = 'servidor'; Min = 0; Max = 999999; Sql = '' }
        foreach ($t in ($tk | Select-Object -Skip 1)) {
            $kv = $t.Split('=', 2)
            switch ($kv[0]) { 'escopo' { $o.Escopo = $kv[1] } 'min' { $o.Min = [int]$kv[1] } 'max' { $o.Max = [int]$kv[1] } }
        }
        $sql = $partes[$i + 1] -replace '(?ms)^--\s*=+.*?^--\s*=+\s*$', ''
        $o.Sql = $sql.Trim()
        $lista.Add([pscustomobject]$o)
    }
    return , $lista.ToArray()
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
        Servidor = $s; DiasMetricas = $DiasMetricas; VersaoDestino = $VersaoDestino
    }
    Passo 'Parâmetros do servidor'
    $D.Parametros = @(Coletar 'Parâmetros do servidor' { Invoke-Az @('postgres', 'flexible-server', 'parameter', 'list', '-g', $g, '-s', $n) } |
        ForEach-Object { $_ } | Select-Object name, value, defaultValue, source, isConfigPendingRestart, isReadOnly)
    Passo 'Firewall, Entra ID, réplicas, bancos e backups'
    $D.Firewall = @(Coletar 'Regras de firewall' { Invoke-Az @('postgres', 'flexible-server', 'firewall-rule', 'list', '-g', $g, '-n', $n) } | Where-Object { $null -ne $_ } | Select-Object name, startIpAddress, endIpAddress)
    $ad = $null
    try { $ErrorActionPreference = 'Stop'; $ad = Invoke-Az @('postgres', 'flexible-server', 'microsoft-entra-admin', 'list', '-g', $g, '-s', $n) }
    catch { $ad = Coletar 'Administradores Microsoft Entra' { Invoke-Az @('postgres', 'flexible-server', 'ad-admin', 'list', '-g', $g, '-s', $n) } }
    finally { $ErrorActionPreference = 'Continue' }
    $D.AdAdmins = @($ad | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ login = (PV $_ 'principalName', 'login'); tipo = (PV $_ 'principalType', 'administratorType'); objectId = (PV $_ 'objectId', 'sid') } })
    $D.Replicas = @(Coletar 'Réplicas de leitura' { Invoke-Az @('postgres', 'flexible-server', 'replica', 'list', '-g', $g, '--name', $n) } | Where-Object { $null -ne $_ } |
        ForEach-Object { [pscustomobject]@{ name = $_.name; location = $_.location; state = $_.state; replicationRole = $_.replicationRole; version = $_.version } })
    $D.Backups = @(Coletar 'Backups' { Invoke-Az @('postgres', 'flexible-server', 'backup', 'list', '-g', $g, '-n', $n) } | Where-Object { $null -ne $_ } |
        Select-Object name, backupType, completedTime, source | Sort-Object { "$($_.completedTime)" } -Descending | Select-Object -First 40)
    $D.BancosAz = @(Coletar 'Bancos (Azure)' { Invoke-Az @('postgres', 'flexible-server', 'db', 'list', '-g', $g, '-s', $n) } | Where-Object { $null -ne $_ } | Select-Object name, charset, collation)
    $def = Coletar 'Microsoft Defender (assinatura)' { Invoke-Az @('security', 'pricing', 'show', '-n', 'OpenSourceRelationalDatabases') }
    $D.Defender = if ($def) { "$(PV $def 'pricingTier')" } else { '' }
    Passo 'Diagnóstico, alertas, bloqueios e Advisor'
    $diag = Coletar 'Configurações de diagnóstico' { Invoke-Az @('monitor', 'diagnostic-settings', 'list', '--resource', $id) }
    if ($diag -and $diag.PSObject.Properties['value']) { $diag = $diag.value }
    $D.Diagnostico = @($diag | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{ name = $_.name; workspace = $_.workspaceId; storage = $_.storageAccountId; eventhub = $_.eventHubAuthorizationRuleId
                logs = (@($_.logs | Where-Object { $_.enabled } | ForEach-Object { if ($_.category) { $_.category } else { $_.categoryGroup } }) -join ', ') }
        })
    $D.Alertas = @(Coletar 'Alertas de métricas' { Invoke-Az @('monitor', 'metrics', 'alert', 'list', '-g', $g) } | Where-Object { $null -ne $_ } |
        Where-Object { @($_.scopes) | Where-Object { "$_" -ieq $id } } |
        ForEach-Object { [pscustomobject]@{ name = $_.name; enabled = $_.enabled; severity = $_.severity; description = $_.description
                criterios = (@($_.criteria.allOf | ForEach-Object { "$($_.metricName) $($_.operator) $($_.threshold)" }) -join '; ') } })
    $D.Locks = @(Coletar 'Bloqueios de recurso' { Invoke-Az @('lock', 'list', '-g', $g) } | Where-Object { $null -ne $_ } | Select-Object name, level, notes, id)
    $D.Advisor = @(Coletar 'Azure Advisor' { Invoke-Az @('advisor', 'recommendation', 'list', '--ids', $id) } | Where-Object { $null -ne $_ } |
        ForEach-Object { [pscustomobject]@{ categoria = $_.category; impacto = $_.impact; problema = (G $_ 'shortDescription.problem'); solucao = (G $_ 'shortDescription.solution') } })

    Passo "Métricas do Azure Monitor ($DiasMetricas dias)"
    $fim = (Get-Date).ToUniversalTime(); $ini = $fim.AddDays(-$DiasMetricas)
    $nomes = @('cpu_percent', 'memory_percent', 'disk_iops_consumed_percentage', 'storage_percent', 'storage_used', 'active_connections', 'connections_failed', 'maximum_used_transactionIDs', 'txlogs_storage_used')
    if ("$(G $s 'sku.tier')" -eq 'Burstable') { $nomes += 'cpu_credits_remaining' }
    if ("$(G $s 'replicationRole')" -match 'Replica') { $nomes += 'physical_replication_delay_in_seconds' }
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
    $D.Db = [ordered]@{}; $D.BancosAnalisados = @()
    if ($SemBanco) { $D.DbStatus = 'Não coletado (opção -SemBanco).' }
    elseif (-not $Script:PsqlExe) { $D.DbStatus = 'Não coletado: psql não encontrado (instale as ferramentas de linha de comando do PostgreSQL ou informe -PsqlExe).' }
    elseif (-not $senha) { $D.DbStatus = 'Não coletado: senha não informada.' }
    else {
        $usr = if ($Usuario) { $Usuario } else { "$($s.administratorLogin)" }
        $envAnt = @{}; foreach ($k in 'PGHOST', 'PGPORT', 'PGUSER', 'PGPASSWORD', 'PGSSLMODE', 'PGCONNECT_TIMEOUT', 'PGAPPNAME', 'PGDATABASE', 'PGCLIENTENCODING', 'PGOPTIONS') { $envAnt[$k] = [Environment]::GetEnvironmentVariable($k) }
        try {
            $env:PGHOST = "$($s.fullyQualifiedDomainName)"; $env:PGPORT = '5432'; $env:PGUSER = $usr; $env:PGPASSWORD = $senha
            $env:PGSSLMODE = 'require'; $env:PGCONNECT_TIMEOUT = '20'; $env:PGAPPNAME = 'solo-assessment'; $env:PGCLIENTENCODING = 'UTF8'
            $env:PGOPTIONS = '-c statement_timeout=120000 -c default_transaction_read_only=on'
            Passo "Banco de dados ($usr@$($s.fullyQualifiedDomainName))"
            $vsec = @($secoes | Where-Object { $_.Nome -eq 'versao' })[0]
            $ok = $true
            try { $D.Db['versao'] = Invoke-Psql 'postgres' $vsec.Sql }
            catch { $ok = $false; $D.DbStatus = "Não coletado: falha ao conectar ($($_.Exception.Message))"; Nota 'Banco de dados' $D.DbStatus }
            if ($ok) {
                $vn = [int]("$(@($D.Db['versao'])[0].versao_num)")
                $vale = { param($x) $x.Min -le $vn -and $x.Max -ge $vn }
                foreach ($x in ($secoes | Where-Object { $_.Escopo -eq 'servidor' -and $_.Nome -ne 'versao' -and (& $vale $_) })) {
                    $D.Db[$x.Nome] = @(Coletar "SQL: $($x.Nome)" { Invoke-Psql 'postgres' $x.Sql })
                }
                # Bancos a analisar
                $lst = @(@($D.Db['bancos']) | Where-Object { (Sim $_.permite_conexao) -and $_.banco -notin $Script:BancosSistema } | ForEach-Object { $_.banco })
                if ($Bancos.Count) { $lst = @($lst | Where-Object { $_ -in $Bancos }) }
                if ($lst.Count -gt $MaxBancos) { Nota 'Bancos' ("{0} bancos encontrados; analisados os {1} maiores (parâmetro -MaxBancos)." -f $lst.Count, $MaxBancos); $lst = @($lst | Select-Object -First $MaxBancos) }
                $porBanco = @($secoes | Where-Object { $_.Escopo -eq 'banco' -and (& $vale $_) })
                foreach ($x in $porBanco) { $D.Db[$x.Nome] = @() }
                foreach ($b in $lst) {
                    Passo "  banco $b"
                    try { [void](Invoke-Psql $b 'SELECT 1 AS ok;') }
                    catch { Nota "Banco $b" "Sem acesso: $($_.Exception.Message)"; continue }
                    $D.BancosAnalisados += $b
                    foreach ($x in $porBanco) {
                        $r = Coletar "SQL: $($x.Nome) ($b)" { Invoke-Psql $b $x.Sql }
                        if ($r) { $D.Db[$x.Nome] = @($D.Db[$x.Nome]) + @($r) }
                    }
                }
                # Top queries: no banco onde a extensão pg_stat_statements existe (prefere postgres)
                $comPgss = @(@($D.Db['db_extensoes']) | Where-Object { $_.extensao -eq 'pg_stat_statements' } | ForEach-Object { $_.banco })
                $D.PgssBanco = ''
                if ($comPgss.Count) {
                    $alvo = if ($comPgss -contains 'postgres') { 'postgres' } else { $comPgss[0] }
                    if ($alvo -eq 'postgres' -and $D.BancosAnalisados -notcontains 'postgres') { $alvo = $comPgss[0] }
                    $D.PgssBanco = $alvo
                    foreach ($x in ($secoes | Where-Object { $_.Escopo -eq 'pgss' -and (& $vale $_) })) {
                        $D.Db[$x.Nome] = @(Coletar "SQL: $($x.Nome) ($alvo)" { Invoke-Psql $alvo $x.Sql })
                    }
                }
                $D.DbStatus = 'Coletado'
            }
        } finally {
            foreach ($k in $envAnt.Keys) { [Environment]::SetEnvironmentVariable($k, $envAnt[$k]) }
        }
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
    $dest = "$($D.VersaoDestino)"; if (-not $dest) { $dest = '18' }

    # --- Parâmetros (pg_settings tem prioridade; sem banco usa os parâmetros do Azure)
    $Set = @{}; foreach ($r in (Rows $D 'parametros')) { $Set["$($r.name)"] = $r }
    $ParAz = @{}; foreach ($r in @(Lista $D.Parametros)) { $ParAz["$($r.name)"] = $r }
    function Par([string]$k) { if ($Set.ContainsKey($k)) { return "$($Set[$k].setting)" }; if ($ParAz.ContainsKey($k)) { return "$($ParAz[$k].value)" }; return $null }
    function ParU([string]$k) {
        if ($Set.ContainsKey($k) -and $Set[$k].unit) {
            $v = "$($Set[$k].setting)"; $u = "$($Set[$k].unit)"
            $mult = switch -CaseSensitive ($u) { '8kB' { 8KB } 'kB' { 1KB } 'MB' { 1MB } 'B' { 1 } default { 0 } }
            if ($mult -and $v -match '^\d+$') { return (Bytes ([double]$v * $mult)) }
            return "$v $u"
        }
        return (Par $k)
    }

    $vr = if ($temDb) { (Rows $D 'versao')[0] } else { $null }
    $verAz = "$(G $s 'version')"; $verMin = "$(G $s 'minorVersion')"
    $versao = if ($vr) { "$($vr.versao)" -replace '\s*\(.*$', '' } elseif ($verMin) { $verMin } else { $verAz }
    $major = if ($verAz -match '^(\d+)') { $Matches[1] } elseif ("$versao" -match '^(\d+)') { $Matches[1] } else { '' }
    $jaNoDestino = ($major -and [int]$major -ge [int]$dest)
    $ciclo = if ($major -and $Script:CicloPg.Contains($major)) { $Script:CicloPg[$major] } else { $null }
    $tier = "$(G $s 'sku.tier')"; $skuN = "$(G $s 'sku.name')"; $rec = Sku-Recursos $skuN
    $stGB = Int (G $s 'storage.storageSizeGb'); $iops = G $s 'storage.iops'; $stTier = "$(G $s 'storage.tier')"; $stType = "$(G $s 'storage.type')"
    $haMode = "$(G $s 'highAvailability.mode')"; if (-not $haMode) { $haMode = 'Disabled' }
    $ret = Int (G $s 'backup.backupRetentionDays'); $geo = "$(G $s 'backup.geoRedundantBackup')"
    $pub = "$(G $s 'network.publicNetworkAccess')"; $subnet = "$(G $s 'network.delegatedSubnetResourceId')"
    $pe = @(Lista (G $s 'privateEndpointConnections'))
    $mw = G $s 'maintenanceWindow'
    $authEntra = "$(G $s 'authConfig.activeDirectoryAuth')"; $authSenha = "$(G $s 'authConfig.passwordAuth')"
    $agora = [datetime]$D.ColetadoEm
    $dfmt = { param($d) if ($d) { ([datetime]::ParseExact("$d", 'yyyy-MM-dd', $null)).ToString('dd/MM/yyyy') } else { '-' } }
    $admin = "$(G $s 'administratorLogin')"

    $mCpu = Resumo-Metrica $D 'cpu_percent'; $mMem = Resumo-Metrica $D 'memory_percent'; $mIo = Resumo-Metrica $D 'disk_iops_consumed_percentage'
    $mSt = Resumo-Metrica $D 'storage_percent'; $mStU = Resumo-Metrica $D 'storage_used'; $mCon = Resumo-Metrica $D 'active_connections'
    $mFail = Resumo-Metrica $D 'connections_failed'; $mXid = Resumo-Metrica $D 'maximum_used_transactionIDs'; $mWal = Resumo-Metrica $D 'txlogs_storage_used'
    $mCred = Resumo-Metrica $D 'cpu_credits_remaining'; $mLag = Resumo-Metrica $D 'physical_replication_delay_in_seconds'

    $bancos = Rows $D 'bancos'
    $bUsr = @($bancos | Where-Object { $_.banco -notin $Script:BancosSistema })
    $totDb = ($bUsr | ForEach-Object { Int $_.tamanho_bytes } | Measure-Object -Sum).Sum
    $roles = Rows $D 'roles'
    $sysRole = { param($r) "$($r.role)" -match '^(azure_.*|azuresu|replication|localadmin)$' }
    $rUsr = @($roles | Where-Object { -not (& $sysRole $_) })
    $ext = Rows $D 'db_extensoes'; $semPk = Rows $D 'db_sem_pk'; $vac = Rows $D 'db_vacuum'; $wrap = Rows $D 'db_wraparound'
    $naoUs = Rows $D 'db_indices_nao_usados'; $dup = Rows $D 'db_indices_duplicados'; $inval = Rows $D 'db_indices_invalidos'
    $fkSem = Rows $D 'db_fk_sem_indice'; $seqs = Rows $D 'db_sequencias'; $intSeq = Rows $D 'db_colunas_int_sequencia'
    $objs = Rows $D 'db_objetos'; $slots = Rows $D 'slots'; $tls = Rows $D 'conexoes_ssl'
    $semTls = @($tls | Where-Object { $_.tls -eq 'SEM TLS' -and $_.origem -ne 'local' })
    $regras = @(Lista $D.Firewall)
    $ipNum = { param($ip) $b = ([Net.IPAddress]::Parse("$ip")).GetAddressBytes(); [double]$b[0] * 16777216 + $b[1] * 65536 + $b[2] * 256 + $b[3] }
    $dbList = { param($rows, [int]$max = 8) $l = @($rows | ForEach-Object { "$($_.banco).$($_.esquema).$($_.tabela)" }); (($l | Select-Object -First $max) -join ', ') + $(if ($l.Count -gt $max) { " (+$($l.Count - $max))" } else { '' }) }

    # =========================== Verificações ===========================
    # Ciclo de vida
    if ($ciclo) {
        $fimP = [datetime]::ParseExact($ciclo.Padrao, 'yyyy-MM-dd', $null)
        $dias = [math]::Ceiling(($fimP - $agora).TotalDays)
        if ($dias -le 0) {
            Add-Check 'geral' 'Ciclo de vida' 'Versão do PostgreSQL' $versao 'CRIT' ("PostgreSQL {0} saiu do suporte padrão do Azure em {1}. O servidor está no suporte estendido, cobrado à parte (desde {2}), que termina em {3}. Fazer o upgrade de versão principal." -f $major, (& $dfmt $ciclo.Padrao), (& $dfmt $ciclo.Cobranca), (& $dfmt $ciclo.Estendido))
        } elseif ($dias -le 400) {
            Add-Check 'geral' 'Ciclo de vida' 'Versão do PostgreSQL' $versao 'CRIT' ("PostgreSQL {0} perde o suporte padrão do Azure em {1} ({2} dias). Depois disso o Azure inscreve o servidor no suporte estendido pago automaticamente. Planejar o upgrade para o PostgreSQL {3}." -f $major, (& $dfmt $ciclo.Padrao), $dias, $dest)
        } elseif ($dias -le 730) {
            Add-Check 'geral' 'Ciclo de vida' 'Versão do PostgreSQL' $versao 'WARN' ("Suporte padrão do Azure até {0} ({1} dias). Incluir o upgrade no planejamento do próximo ano." -f (& $dfmt $ciclo.Padrao), $dias)
        } else {
            Add-Check 'geral' 'Ciclo de vida' 'Versão do PostgreSQL' $versao 'OK' ("Suporte padrão do Azure até {0}." -f (& $dfmt $ciclo.Padrao))
        }
    } elseif ($major) { Add-Check 'geral' 'Ciclo de vida' 'Versão do PostgreSQL' $versao 'INFO' 'Versão fora da tabela de ciclo de vida do script; conferir a política de versões do Azure.' }
    $estado = "$(G $s 'state')"
    Add-Check 'geral' 'Plataforma' 'Estado do servidor' $estado $(if ($estado -match '^(Ready|Succeeded)$') { 'OK' } else { 'WARN' }) 'Estado informado pelo Azure no momento da coleta.'
    if ($vr -and $vr.uptime_s) {
        $up = [timespan]::FromSeconds((Int $vr.uptime_s))
        Add-Check 'geral' 'Plataforma' 'Tempo desde o último reinício do PostgreSQL' ("{0} d {1} h" -f $up.Days, $up.Hours) $(if ($up.TotalDays -lt 1) { 'INFO' } else { 'OK' }) $(if ($up.TotalDays -lt 1) { 'Menos de 1 dia: estatísticas de uso ainda pouco representativas.' } else { 'Estatísticas de uso (índices, tabelas, consultas) acumuladas desde o reinício ou o último reset.' })
    }

    # Plataforma
    Add-Check 'plataforma' 'Computação' 'Camada / SKU' "$tier · $skuN" $(if ($tier -eq 'Burstable') { 'WARN' } else { 'OK' }) $(if ($tier -eq 'Burstable') { 'Burstable usa créditos de CPU e não suporta alta disponibilidade; não recomendado para produção.' } else { 'Camada adequada para produção.' })
    if ($mCpu) { Add-Check 'plataforma' 'Computação' "CPU (média / máx. em $($D.DiasMetricas) dias)" ("{0}% / {1}%" -f (Num $mCpu.Media 1), (Num $mCpu.Max 0)) $(if ($mCpu.Media -gt 85) { 'CRIT' } elseif ($mCpu.Media -gt 70) { 'WARN' } else { 'OK' }) 'Média acima de 70% indica necessidade de otimização ou de mais vCores.' }
    if ($mMem) { Add-Check 'plataforma' 'Computação' "Memória (média / máx. em $($D.DiasMetricas) dias)" ("{0}% / {1}%" -f (Num $mMem.Media 1), (Num $mMem.Max 0)) $(if ($mMem.Media -gt 90) { 'WARN' } else { 'OK' }) 'Memória alta constante com queda de desempenho indica SKU pequeno ou work_mem/conexões em excesso.' }
    if ($mCred) { Add-Check 'plataforma' 'Computação' 'Créditos de CPU (mínimo)' (Num ($mCred.Pontos | Where-Object { $null -ne $_.a } | ForEach-Object { [double]$_.a } | Measure-Object -Minimum).Minimum 0) 'INFO' 'Créditos zerados limitam a CPU ao valor base do SKU Burstable.' }
    if ($mIo) { Add-Check 'plataforma' 'Armazenamento' 'Consumo de IOPS (média / máx.)' ("{0}% / {1}%" -f (Num $mIo.Media 1), (Num $mIo.Max 0)) $(if ($mIo.Media -gt 80) { 'CRIT' } elseif ($mIo.Max -gt 90) { 'WARN' } else { 'OK' }) 'Percentual dos IOPS provisionados. Picos frequentes em 100% causam lentidão.' }
    if ($mSt) { Add-Check 'plataforma' 'Armazenamento' 'Uso do storage (máx.)' ("{0}% de {1} GB" -f (Num $mSt.Max 1), $stGB) $(if ($mSt.Max -gt 90) { 'CRIT' } elseif ($mSt.Max -gt 80) { 'WARN' } else { 'OK' }) 'Com storage cheio o servidor passa a aceitar só leitura.' }
    $ag = "$(G $s 'storage.autoGrow')"
    Add-Check 'plataforma' 'Armazenamento' 'Crescimento automático do storage' $ag $(if ($ag -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Com auto-grow desligado, storage cheio deixa o servidor somente leitura.'
    Add-Check 'plataforma' 'Continuidade' 'Alta disponibilidade (HA)' $haMode $(if ($haMode -eq 'Disabled') { 'WARN' } else { 'OK' }) $(if ($haMode -eq 'Disabled') { 'Sem servidor standby: falha de host ou zona deixa o banco indisponível até a recuperação automática. Avaliar HA (zone-redundant ou mesma zona); dobra o custo de computação.' } else { "Standby: zona $(G $s 'highAvailability.standbyAvailabilityZone') · estado $(G $s 'highAvailability.state')" })
    Add-Check 'plataforma' 'Continuidade' 'Retenção de backup' "$ret dias" $(if ($ret -lt 7) { 'WARN' } else { 'OK' }) 'Recomendado no mínimo 7 dias (máximo 35).'
    Add-Check 'plataforma' 'Continuidade' 'Backup geo-redundante' $geo $(if ($geo -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Desabilitado: os backups ficam só na região do servidor. Só pode ser habilitado na criação (ou restaurando para um novo servidor).'
    $er = G $s 'backup.earliestRestoreDate'
    if ($er) { Add-Check 'plataforma' 'Continuidade' 'Ponto de restauração mais antigo' (Dt $er) 'INFO' 'Restauração point-in-time disponível a partir desta data.' }
    Add-Check 'plataforma' 'Continuidade' 'Réplicas de leitura' (@(Lista $D.Replicas).Count) 'INFO' 'Réplicas precisam ser removidas e recriadas no upgrade de versão principal.'
    if ($mLag) { Add-Check 'plataforma' 'Continuidade' 'Atraso de replicação (máx.)' ((Num $mLag.Max 0) + ' s') $(if ($mLag.Max -gt 300) { 'WARN' } else { 'OK' }) '' }
    $cw = "$(G $mw 'customWindow')"
    Add-Check 'plataforma' 'Operação' 'Janela de manutenção' $(if ($cw -eq 'Enabled') { "Personalizada ({0} {1:00}:{2:00} UTC)" -f (@('Dom', 'Seg', 'Ter', 'Qua', 'Qui', 'Sex', 'Sáb')[(Int (G $mw 'dayOfWeek'))]), (Int (G $mw 'startHour')), (Int (G $mw 'startMinute')) } else { 'Gerenciada pelo sistema' }) $(if ($cw -eq 'Enabled') { 'OK' } else { 'WARN' }) 'Janela do sistema pode cair em horário comercial. Definir janela personalizada fora do expediente.'
    Add-Check 'plataforma' 'Monitoramento' 'Configurações de diagnóstico (logs)' (@(Lista $D.Diagnostico).Count) $(if (@(Lista $D.Diagnostico).Count) { 'OK' } else { 'WARN' }) 'Sem diagnóstico, os logs do PostgreSQL (erros, consultas lentas, auditoria) não vão para Log Analytics/Storage.'
    Add-Check 'plataforma' 'Monitoramento' 'Alertas de métricas configurados' (@(Lista $D.Alertas).Count) $(if (@(Lista $D.Alertas).Count) { 'OK' } else { 'WARN' }) 'Recomendado: CPU, memória, storage, conexões, IDs de transação e disponibilidade.'
    Add-Check 'plataforma' 'Operação' 'Bloqueio contra exclusão (resource lock)' (@(Lista $D.Locks).Count) $(if (@(Lista $D.Locks).Count) { 'OK' } else { 'INFO' }) 'Um lock CanNotDelete no grupo de recursos evita exclusão acidental do servidor.'
    if (@(Lista $D.Advisor).Count) { Add-Check 'plataforma' 'Operação' 'Recomendações do Azure Advisor' (@(Lista $D.Advisor).Count) 'INFO' 'Ver detalhamento.' }
    $pgb = Par 'pgbouncer.enabled'
    if ($pgb) { Add-Check 'plataforma' 'Operação' 'PgBouncer integrado (pgbouncer.enabled)' $pgb $(if (Sim $pgb) { 'OK' } else { 'INFO' }) 'Pool de conexões nativo do Azure (porta 6432). Recomendado quando as aplicações abrem muitas conexões curtas.' }

    # Segurança
    $todaInternet = @($regras | Where-Object { "$($_.startIpAddress)" -eq '0.0.0.0' -and "$($_.endIpAddress)" -eq '255.255.255.255' })
    $azureSvc = @($regras | Where-Object { "$($_.startIpAddress)" -eq '0.0.0.0' -and "$($_.endIpAddress)" -eq '0.0.0.0' })
    $amplas = @($regras | Where-Object { $_ -notin $todaInternet -and $_ -notin $azureSvc } | Where-Object { try { ((& $ipNum $_.endIpAddress) - (& $ipNum $_.startIpAddress)) -ge 65535 } catch { $false } })
    if ($pub -eq 'Enabled') {
        Add-Check 'seguranca' 'Rede' 'Acesso de rede' 'Público (internet) com firewall' 'INFO' ("{0} regra(s) de firewall{1}. Preferir acesso privado (VNet ou Private Endpoint) quando a aplicação estiver no Azure." -f $regras.Count, $(if ($pe.Count) { " e $($pe.Count) private endpoint(s)" } else { '' }))
        Add-Check 'seguranca' 'Rede' 'Regra de firewall liberando toda a internet' $todaInternet.Count $(if ($todaInternet.Count) { 'CRIT' } else { 'OK' }) 'Faixa 0.0.0.0 - 255.255.255.255 expõe o PostgreSQL a qualquer endereço.'
        Add-Check 'seguranca' 'Rede' 'Acesso liberado a todos os serviços do Azure (0.0.0.0)' $(if ($azureSvc.Count) { 'SIM' } else { 'NÃO' }) $(if ($azureSvc.Count) { 'WARN' } else { 'OK' }) 'Permite conexões de qualquer recurso do Azure, inclusive de outros clientes. Preferir os IPs de saída da aplicação ou rede privada.'
        Add-Check 'seguranca' 'Rede' 'Regras de firewall com faixas amplas (/16 ou maior)' $amplas.Count $(if ($amplas.Count) { 'WARN' } else { 'OK' }) 'Restringir às origens necessárias.'
    } elseif ($subnet) {
        Add-Check 'seguranca' 'Rede' 'Acesso de rede' 'Privado (integração com VNet)' 'OK' 'Servidor sem endpoint público.'
    } else { Add-Check 'seguranca' 'Rede' 'Acesso de rede' $(if ($pe.Count) { 'Private Endpoint' } elseif ($pub) { "Público: $pub" } else { '-' }) 'OK' 'Acesso público desabilitado.' }
    $rst = Par 'require_secure_transport'
    if ($rst) { Add-Check 'seguranca' 'Criptografia' 'Conexão criptografada obrigatória (require_secure_transport)' $rst $(if (Ativo $rst) { 'OK' } else { 'CRIT' }) 'Com OFF, aplicações podem conectar sem TLS (senha e dados em texto claro).' }
    $tv = Par 'ssl_min_protocol_version'
    if ($tv) { Add-Check 'seguranca' 'Criptografia' 'Versão mínima de TLS (ssl_min_protocol_version)' $tv $(if ($tv -match 'TLSv1(\.1)?$') { 'WARN' } else { 'OK' }) 'Aceitar somente TLS 1.2 ou superior.' }
    if ($temDb) { Add-Check 'seguranca' 'Criptografia' 'Conexões externas sem TLS no momento' (($semTls | ForEach-Object { Int $_.conexoes } | Measure-Object -Sum).Sum + 0) $(if ($semTls.Count) { 'WARN' } else { 'OK' }) 'Conexões ativas na coleta sem criptografia (pg_stat_ssl).' }
    $pe2 = Par 'password_encryption'
    if ($pe2) { Add-Check 'seguranca' 'Autenticação' 'Criptografia de senhas (password_encryption)' $pe2 $(if ($pe2 -match 'scram') { 'OK' } else { 'WARN' }) 'MD5 é obsoleto (será removido em versões futuras do PostgreSQL). Usar scram-sha-256 e redefinir as senhas das contas.' }
    Add-Check 'seguranca' 'Autenticação' 'Métodos de autenticação' ("Senha: {0} · Entra ID: {1}" -f $(if ($authSenha) { $authSenha } else { '-' }), $(if ($authEntra) { $authEntra } else { '-' })) $(if ($authEntra -eq 'Enabled') { 'OK' } else { 'INFO' }) 'Microsoft Entra ID permite contas nominais com MFA em vez de senha compartilhada.'
    Add-Check 'seguranca' 'Autenticação' 'Administradores Microsoft Entra' $(if (@(Lista $D.AdAdmins).Count) { (@($D.AdAdmins | ForEach-Object { $_.login }) -join ', ') } else { 'Não configurado' }) $(if (@(Lista $D.AdAdmins).Count) { 'OK' } else { 'INFO' }) ''
    $spl = Par 'shared_preload_libraries'
    $temAudit = "$spl" -match 'pgaudit'
    Add-Check 'seguranca' 'Auditoria' 'Auditoria (pgaudit)' $(if ($temAudit) { "pgaudit.log = $(Par 'pgaudit.log')" } else { 'Não carregado' }) $(if ($temAudit -and (Par 'pgaudit.log') -and (Par 'pgaudit.log') -ne 'none') { 'OK' } else { 'WARN' }) 'Carregar pgaudit em shared_preload_libraries, criar a extensão e definir pgaudit.log (ex.: ddl, role) com envio para Log Analytics.'
    $lc = Par 'log_connections'
    if ($lc) { Add-Check 'seguranca' 'Auditoria' 'Registro de conexões (log_connections / log_disconnections)' ("{0} / {1}" -f $lc, (Par 'log_disconnections')) $(if (Ativo $lc) { 'OK' } else { 'INFO' }) 'Permite rastrear quem conectou e de onde (logs no Log Analytics).' }
    if ("$($D.Defender)") { Add-Check 'seguranca' 'Auditoria' 'Microsoft Defender para bancos open source (assinatura)' $D.Defender $(if ($D.Defender -eq 'Standard') { 'OK' } else { 'INFO' }) 'Detecta acessos anômalos e força bruta (custo adicional por servidor).' }
    if ($temDb) {
        $admins = @($rUsr | Where-Object { (Sim $_.login) -and $_.role -ne $admin -and ("$($_.membro_de)" -match 'azure_pg_admin' -or (Sim $_.superuser)) })
        Add-Check 'seguranca' 'Autorização' "Logins com papel de administrador (azure_pg_admin), além de $admin" $admins.Count $(if ($admins.Count) { 'WARN' } else { 'OK' }) $(if ($admins.Count) { 'Logins: ' + ((@($admins | ForEach-Object { $_.role })) -join ', ') + '. Aplicações devem ter só os privilégios do próprio banco.' } else { 'Somente o administrador do servidor tem papel administrativo.' })
        $cr = @($rUsr | Where-Object { (Sim $_.login) -and $_.role -ne $admin -and ((Sim $_.cria_role) -or (Sim $_.bypass_rls)) })
        Add-Check 'seguranca' 'Autorização' 'Logins com CREATEROLE ou BYPASSRLS (exceto o admin)' $cr.Count $(if ($cr.Count) { 'WARN' } else { 'OK' }) $(if ($cr.Count) { 'Logins: ' + ((@($cr | ForEach-Object { $_.role })) -join ', ') } else { '' })
        $pubc = @($objs | Where-Object { Sim $_.public_pode_criar })
        Add-Check 'seguranca' 'Autorização' 'Bancos onde qualquer usuário cria objetos no schema public' $pubc.Count $(if ($pubc.Count) { 'WARN' } else { 'OK' }) $(if ($pubc.Count) { 'Bancos: ' + ((@($pubc | ForEach-Object { $_.banco })) -join ', ') + '. Corrigir com REVOKE CREATE ON SCHEMA public FROM PUBLIC (padrão a partir do PostgreSQL 15).' } else { '' })
        $sd = ($objs | ForEach-Object { Int $_.funcoes_security_definer } | Measure-Object -Sum).Sum
        if ($sd) { Add-Check 'seguranca' 'Autorização' 'Funções SECURITY DEFINER' ([int]$sd) 'INFO' 'Executam com os privilégios do dono; revisar se definem search_path fixo.' }
        $lg = @($rUsr | Where-Object { Sim $_.login })
        Add-Check 'seguranca' 'Autenticação' 'Roles com login' $lg.Count 'INFO' (((@($lg | ForEach-Object { $_.role })) | Select-Object -First 15) -join ', ')
    }

    # Bancos
    if ($temDb) {
        $wMax = ($bancos | ForEach-Object { Int $_.idade_xid } | Measure-Object -Maximum).Maximum
        Add-Check 'bancos' 'Manutenção' 'Idade máxima de transação (wraparound)' ((Num ($wMax / 1e6) 0) + ' mi') $(if ($wMax -gt 1.2e9) { 'CRIT' } elseif ($wMax -gt 5e8) { 'WARN' } else { 'OK' }) 'Limite de 2,1 bilhões. Acima de 500 mi o autovacuum não está congelando as tabelas a tempo; perto do limite o banco para de aceitar escritas.'
        Add-Check 'bancos' 'Manutenção' 'Tabelas com muitas tuplas mortas ou sem estatísticas' $vac.Count $(if ($vac.Count -gt 5) { 'WARN' } elseif ($vac.Count) { 'INFO' } else { 'OK' }) $(if ($vac.Count) { 'Autovacuum não está acompanhando: ' + (& $dbList $vac 5) } else { 'Autovacuum em dia.' })
        $av = Par 'autovacuum'
        if ($av) { Add-Check 'bancos' 'Manutenção' 'Autovacuum' $av $(if (Ativo $av) { 'OK' } else { 'CRIT' }) 'Nunca desligar: é o que limpa tuplas mortas e evita o wraparound.' }
        Add-Check 'bancos' 'Estrutura' 'Tabelas sem chave primária' $(if ($semPk.Count -ge 300) { '300+' } else { $semPk.Count }) $(if ($semPk.Count) { 'WARN' } else { 'OK' }) $(if ($semPk.Count) { 'Sem PK, UPDATE/DELETE não replicam em replicação lógica e ferramentas de migração online. ' + (& $dbList $semPk 6) } else { '' })
        Add-Check 'bancos' 'Estrutura' 'Índices inválidos' $inval.Count $(if ($inval.Count) { 'WARN' } else { 'OK' }) 'Restos de CREATE INDEX CONCURRENTLY que falhou: ocupam espaço, custam nas escritas e não são usados. Recriar ou remover.'
        $sMax = (@($seqs) + @($intSeq) | ForEach-Object { [double]$_.pct_usado } | Measure-Object -Maximum).Maximum
        Add-Check 'bancos' 'Estrutura' 'Sequências / colunas serial perto do limite (≥ 75%)' (@(@($seqs) + @($intSeq) | Where-Object { [double]$_.pct_usado -ge 75 }).Count) $(if ($sMax -ge 90) { 'CRIT' } elseif ($sMax -ge 75) { 'WARN' } else { 'OK' }) 'Ao atingir o máximo, os INSERTs falham. Alterar a coluna e a sequência para BIGINT.'
        $up = @($ext | Where-Object { Sim $_.atualizacao_disponivel })
        Add-Check 'bancos' 'Extensões' 'Extensões com versão mais nova disponível' $up.Count $(if ($up.Count) { 'INFO' } else { 'OK' }) $(if ($up.Count) { ((@($up | ForEach-Object { "$($_.banco): $($_.extensao) $($_.versao) → $($_.versao_disponivel)" }) | Select-Object -First 8) -join '; ') + '. ALTER EXTENSION ... UPDATE.' } else { '' })
        $lo = ($objs | ForEach-Object { Int $_.large_objects } | Measure-Object -Sum).Sum
        if ($lo -gt 0) { Add-Check 'bancos' 'Estrutura' 'Large objects (pg_largeobject)' (Num $lo 0) $(if ($lo -gt 100000) { 'WARN' } else { 'INFO' }) 'Muitos large objects deixam backup, restauração e upgrade de versão bem mais lentos.' }
    }

    # Desempenho
    if ($temDb) {
        $hit = ($bancos | ForEach-Object { Int $_.blocos_lidos_cache } | Measure-Object -Sum).Sum; $rd = ($bancos | ForEach-Object { Int $_.blocos_lidos_disco } | Measure-Object -Sum).Sum
        if ($hit + $rd -gt 0) { $hr = 100.0 * $hit / ($hit + $rd); Add-Check 'performance' 'Memória' 'Leituras atendidas pelo cache (shared_buffers)' ((Num $hr 2) + '%') $(if ($hr -lt 95) { 'CRIT' } elseif ($hr -lt 99) { 'WARN' } else { 'OK' }) 'Abaixo de 99% muitas leituras vão para o disco: otimizar consultas/índices ou avaliar SKU com mais memória.' }
        $mc = Int (Par 'max_connections')
        $bl = (Rows $D 'bloqueios') | Select-Object -First 1
        $atual = if ($bl) { Int $bl.total_clientes } else { 0 }
        $pico = if ($mCon) { [math]::Max([double]$atual, [double]$mCon.Max) } else { $atual }
        if ($mc) { $r = 100.0 * $pico / $mc; Add-Check 'performance' 'Conexões' 'Pico de conexões x max_connections' ("{0} / {1} ({2}%)" -f (Num $pico 0), $mc, (Num $r 0)) $(if ($r -ge 90) { 'CRIT' } elseif ($r -ge 75) { 'WARN' } else { 'OK' }) "Pico nas métricas de $($D.DiasMetricas) dias ou na coleta. Cada conexão consome memória; usar pool (PgBouncer)." }
        if ($bl) {
            Add-Check 'performance' 'Conexões' 'Sessões "idle in transaction" há mais de 5 min' (Int $bl.idle_em_transacao_5min) $(if ((Int $bl.idle_em_transacao_5min) -gt 0) { 'WARN' } else { 'OK' }) 'Transações esquecidas abertas seguram locks e impedem o vacuum. Avaliar idle_in_transaction_session_timeout.'
            Add-Check 'performance' 'Conexões' 'Sessões bloqueadas no momento' (Int $bl.sessoes_bloqueadas) $(if ((Int $bl.sessoes_bloqueadas) -gt 0) { 'WARN' } else { 'OK' }) ''
        }
        $sl = Rows $D 'sessoes_longas'
        Add-Check 'performance' 'Conexões' 'Transações / consultas com mais de 5 min' $sl.Count $(if ($sl.Count) { 'WARN' } else { 'OK' }) 'Ver detalhamento.'
        if ($mFail) { Add-Check 'performance' 'Conexões' "Conexões com falha ($($D.DiasMetricas) dias)" (Num $mFail.Total 0) $(if ($mFail.Total -gt 1000) { 'WARN' } else { 'OK' }) 'Senha errada, origem bloqueada ou limite de conexões. Muitas podem indicar tentativa de invasão ou aplicação mal configurada.' }
        $dl = ($bancos | ForEach-Object { Int $_.deadlocks } | Measure-Object -Sum).Sum
        Add-Check 'performance' 'Consultas' 'Deadlocks desde o reset das estatísticas' (Num $dl 0) $(if ($dl -gt 100) { 'WARN' } elseif ($dl) { 'INFO' } else { 'OK' }) ''
        $tb = ($bancos | ForEach-Object { Int $_.bytes_temp } | Measure-Object -Sum).Sum
        Add-Check 'performance' 'Consultas' 'Arquivos temporários (ordenações/hash em disco)' (Bytes $tb) $(if ($tb -gt 100GB) { 'WARN' } elseif ($tb -gt 10GB) { 'INFO' } else { 'OK' }) ("work_mem atual: {0}. Volume alto indica consultas com ORDER BY/GROUP BY/hash grandes." -f (ParU 'work_mem'))
        $ck = (Rows $D 'checkpoints') | Select-Object -First 1
        if ($ck) { $tot = (Int $ck.agendados) + (Int $ck.solicitados); if ($tot -gt 10) { $r = 100.0 * (Int $ck.solicitados) / $tot; Add-Check 'performance' 'Escrita' 'Checkpoints forçados por volume de WAL' ((Num $r 0) + '%') $(if ($r -gt 30) { 'WARN' } else { 'OK' }) ("Acima de 30%: max_wal_size ({0}) pequeno para a carga de escrita." -f (ParU 'max_wal_size')) } }
        $pgss = Rows $D 'top_queries'
        Add-Check 'performance' 'Consultas' 'pg_stat_statements (estatística de consultas)' $(if ($D.PgssBanco) { "criada em $($D.PgssBanco)" } else { 'Não criada' }) $(if ($D.PgssBanco) { 'OK' } else { 'WARN' }) $(if ($D.PgssBanco) { '' } else { 'Criar com CREATE EXTENSION pg_stat_statements no banco postgres para identificar as consultas mais pesadas.' })
        $qs = Par 'pg_qs.query_capture_mode'
        if ($qs) { Add-Check 'performance' 'Consultas' 'Query Store do Azure (pg_qs.query_capture_mode)' $qs $(if ($qs -ne 'none') { 'OK' } else { 'INFO' }) 'Habilitar (top) para histórico de consultas e Query Performance Insight no portal.' }
        $lmd = Par 'log_min_duration_statement'
        if ($lmd) { Add-Check 'performance' 'Consultas' 'Log de consultas lentas (log_min_duration_statement)' $(if ($lmd -eq '-1') { 'desligado' } else { "$lmd ms" }) $(if ($lmd -eq '-1') { 'INFO' } else { 'OK' }) 'Ex.: 2000 ms, com envio dos logs para Log Analytics.' }
        $nu = ($naoUs | ForEach-Object { Int $_.tamanho_bytes } | Measure-Object -Sum).Sum
        Add-Check 'performance' 'Índices' 'Índices sem uso desde o reset' $naoUs.Count $(if ($naoUs.Count -gt 20) { 'INFO' } else { 'OK' }) ("{0} ocupados. Candidatos a remoção após validar (só vale com estatísticas de vários dias)." -f (Bytes $nu))
        Add-Check 'performance' 'Índices' 'Índices duplicados' $dup.Count $(if ($dup.Count) { 'WARN' } else { 'OK' }) 'Mesmas colunas e definição: um deles pode ser removido.'
        Add-Check 'performance' 'Índices' 'Chaves estrangeiras sem índice' $fkSem.Count $(if ($fkSem.Count -gt 10) { 'WARN' } elseif ($fkSem.Count) { 'INFO' } else { 'OK' }) 'DELETE/UPDATE na tabela referenciada faz leitura completa da tabela filha e causa lock.'
        $inat = @($slots | Where-Object { -not (Sim $_.ativo) })
        $walInat = ($inat | ForEach-Object { Int $_.wal_retido_bytes } | Measure-Object -Sum).Sum
        Add-Check 'performance' 'Escrita' 'Slots de replicação inativos' $inat.Count $(if ($walInat -gt 10GB) { 'CRIT' } elseif ($inat.Count) { 'WARN' } else { 'OK' }) $(if ($inat.Count) { ("Slots: {0}. Retêm {1} de WAL, que cresce até encher o storage. Remover se não forem mais usados (pg_drop_replication_slot)." -f ((@($inat | ForEach-Object { $_.slot })) -join ', '), (Bytes $walInat)) } else { '' })
        $sq = Rows $D 'db_seq_scan'
        Add-Check 'performance' 'Índices' 'Tabelas grandes lidas por varredura sequencial' $sq.Count $(if ($sq.Count) { 'INFO' } else { 'OK' }) 'Candidatas a novo índice (conferir as consultas no pg_stat_statements).'
    }

    # Upgrade
    $logicos = @($slots | Where-Object { $_.tipo -eq 'logical' })
    Add-Check 'upgrade' 'Upgrade de versão' 'Versão de destino recomendada' "PostgreSQL $dest" $(if ($major -and [int]$major -ge [int]$dest) { 'OK' } else { 'INFO' }) 'Upgrade in-place pelo portal ou az postgres flexible-server upgrade. Sem volta: o servidor faz backup automático antes, e o retorno é só por restauração em novo servidor.'
    Add-Check 'upgrade' 'Upgrade de versão' 'Réplicas de leitura' (@(Lista $D.Replicas).Count) $(if (@(Lista $D.Replicas).Count) { 'WARN' } else { 'OK' }) 'O upgrade in-place não é suportado com réplicas de leitura: remover antes e recriar depois.'
    if ($temDb) {
        Add-Check 'upgrade' 'Upgrade de versão' 'Slots de replicação lógica' $logicos.Count $(if ($logicos.Count) { 'WARN' } else { 'OK' }) 'Slots lógicos precisam ser removidos antes do upgrade (e recriados depois, com nova sincronização).'
        $ne = @($ext | Where-Object { $_.extensao -notin 'plpgsql' } | ForEach-Object { $_.extensao } | Sort-Object -Unique)
        Add-Check 'upgrade' 'Upgrade de versão' 'Extensões instaladas' $ne.Count 'INFO' $(if ($ne.Count) { ($ne -join ', ') + '. Conferir se todas existem na versão de destino; extensões como pgvector e timescaledb exigem ALTER EXTENSION ... UPDATE depois.' } else { 'Somente plpgsql.' })
        Add-Check 'upgrade' 'Upgrade de versão' 'Índices inválidos' $inval.Count $(if ($inval.Count) { 'WARN' } else { 'OK' }) 'Remover ou recriar antes do upgrade.'
        if ($pe2 -and $pe2 -notmatch 'scram') { Add-Check 'upgrade' 'Upgrade de versão' 'Senhas em MD5' $pe2 'WARN' 'Migrar para scram-sha-256 antes do upgrade (MD5 está sendo descontinuado).' }
    }

    # =========================== HTML ===========================
    Passo 'Gerando HTML'
    $abas = [ordered]@{ geral = 'Visão Geral'; atencao = 'Atenção'; plataforma = 'Plataforma Azure'; seguranca = 'Segurança'; bancos = 'Bancos de Dados'; performance = 'Desempenho'; upgrade = 'Versão e Upgrade'; checklist = 'Checklist' }
    $nCrit = @($Script:Checks | Where-Object { $_.Status -eq 'CRIT' }).Count
    $nWarn = @($Script:Checks | Where-Object { $_.Status -eq 'WARN' }).Count
    $nOk   = @($Script:Checks | Where-Object { $_.Status -eq 'OK' }).Count
    $nInfo = @($Script:Checks | Where-Object { $_.Status -eq 'INFO' }).Count
    $conf = if (($nOk + $nWarn + $nCrit) -gt 0) { [math]::Round(100.0 * $nOk / ($nOk + $nWarn + $nCrit)) } else { 100 }

    $out = New-Object System.Text.StringBuilder
    $cli = "$($D.Cliente)"
    $titulo = "Assessment PostgreSQL · $nome" + $(if ($cli) { " · $cli" } else { '' })
    [void]$out.Append("<!DOCTYPE html>`r`n" + $Script:Cabecalho.Replace('{{TITULO}}', (Esc $titulo)))
    [void]$out.Append($Script:EstiloExtra)

    # --- Capa
    $meta = [ordered]@{
        'Data da coleta' = (Dt $agora)
        'Versão PostgreSQL' = $versao
        'Computação' = ("{0} · {1}" -f $tier, ($skuN -replace '^Standard_', '')) + $(if ($rec.VCores) { " · $($rec.VCores) vCores / $($rec.MemGB) GiB" } else { '' })
        'Armazenamento' = ("{0} GB · {1} IOPS" -f $stGB, $iops) + $(if ($stTier) { " · $stTier" } else { '' })
        'Região / zona' = ("{0} · zona {1}" -f (G $s 'location'), (G $s 'availabilityZone'))
        'Grupo de recursos' = "$(G $s 'resourceGroup')"
        'Assinatura' = "$(G $D.Assinatura 'Nome')"
        'Script de coleta' = "$($D.Versao) (somente leitura)"
    }
    [void]$out.Append('<header class="cover"><div class="kicker">Assessment técnico · Azure Database for PostgreSQL</div><h1>Levantamento do Servidor PostgreSQL (Flexible Server)</h1>')
    [void]$out.Append('<div class="client">Cliente: <b>' + (Esc $(if ($cli) { $cli } else { '-' })) + '</b></div>')
    [void]$out.Append('<div class="server"><span class="lbl">Servidor PostgreSQL</span><span class="val">' + (Esc $fqdn) + '</span></div><div class="meta">')
    foreach ($k in $meta.Keys) { [void]$out.Append('<div><span>' + (Esc $k) + '</span><b>' + (Esc $meta[$k]) + '</b></div>') }
    [void]$out.Append('</div></header>')

    # Alerta de ciclo de vida (capa e guia de upgrade)
    $alerta = ''
    if ($ciclo -and $ciclo.Estendido) {
        $fimP = [datetime]::ParseExact($ciclo.Padrao, 'yyyy-MM-dd', $null)
        $dias = [math]::Ceiling(($fimP - $agora).TotalDays)
        $frase = if ($dias -le 0) { "O suporte padrão do Azure para o PostgreSQL $major terminou em <b>$(& $dfmt $ciclo.Padrao)</b>. O servidor foi inscrito automaticamente no <b>suporte estendido</b>, cobrado por vCore/hora (inclusive réplicas e standby de HA) desde $(& $dfmt $ciclo.Cobranca)." } else { "Faltam <b>$dias dias</b> para o fim do suporte padrão do Azure para o PostgreSQL $major. Depois dessa data o Azure inscreve o servidor automaticamente no <b>suporte estendido</b>, cobrado por vCore/hora (inclusive réplicas e standby de HA)." }
        $alerta = '<div class="alerta"><h3>&#9888; Ciclo de vida do PostgreSQL ' + $major + ' no Azure</h3>' +
        '<div class="datas"><div><span>Versão atual</span><b>' + (Esc $versao) + '</b></div><div><span>Fim do suporte padrão</span><b>' + (& $dfmt $ciclo.Padrao) + '</b></div><div><span>Início da cobrança estendida</span><b>' + (& $dfmt $ciclo.Cobranca) + '</b></div><div><span>Fim do suporte estendido</span><b>' + (& $dfmt $ciclo.Estendido) + '</b></div></div>' +
        '<p>' + $frase + ' A cobrança termina quando o servidor é atualizado para uma versão com suporte padrão. Depois do fim do suporte estendido o servidor deixa de receber correções de segurança.</p>' +
        '<p><b>Recomendação:</b> atualizar para o <b>PostgreSQL ' + (Esc $dest) + '</b> com upgrade in-place (Major Version Upgrade), depois de testar numa cópia restaurada. Detalhes e pré-requisitos na guia <a href="#upgrade" onclick="tab(''upgrade'');return false">Versão e Upgrade</a>.</p></div>'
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
    [void]$out.Append((Kpi 'Versão PostgreSQL' $versao $(if ($ciclo) { "suporte padrão até $(& $dfmt $ciclo.Padrao)" } else { '' })))
    [void]$out.Append((Kpi 'Computação' $(if ($rec.VCores) { "$($rec.VCores) vCores" } else { $skuN }) ("{0} · {1} GiB RAM" -f $tier, $rec.MemGB)))
    [void]$out.Append((Kpi 'Armazenamento' "$stGB GB" $(if ($mSt) { "uso máx. $(Num $mSt.Max 1)% · auto-grow $ag" } else { "auto-grow $ag" })))
    [void]$out.Append((Kpi 'Bancos de usuário' $(if ($temDb) { @($bUsr | Where-Object { $_.banco -ne 'postgres' }).Count } else { @(Lista $D.BancosAz | Where-Object { $_.name -notin $Script:BancosSistema -and $_.name -ne 'postgres' }).Count }) $(if ($temDb) { "{0} no total" -f (Bytes $totDb) } else { 'tamanhos não coletados' })))
    [void]$out.Append((Kpi "CPU ($($D.DiasMetricas) dias)" $(if ($mCpu) { (Num $mCpu.Media 1) + '%' } else { '-' }) $(if ($mCpu) { "média · pico $(Num $mCpu.Max 0)%" } else { 'sem métrica' })))
    [void]$out.Append((Kpi 'Conexões' $(if ($temDb -and $bl) { $bl.total_clientes } elseif ($mCon) { Num $mCon.Ultimo 0 } else { '-' }) $(if ($mCon) { "pico $(Num $mCon.Max 0) de $(Par 'max_connections')" } else { "max_connections $(Par 'max_connections')" })))
    [void]$out.Append((Kpi 'Alta disponibilidade' $(if ($haMode -eq 'Disabled') { 'Desabilitada' } else { $haMode }) ("backup {0} dias · geo {1}" -f $ret, $(if ($geo -eq 'Enabled') { 'sim' } else { 'não' }))))
    [void]$out.Append((Kpi 'Rede' $(if ($pub -eq 'Enabled') { 'Pública' } elseif ($subnet) { 'Privada (VNet)' } elseif ($pe.Count) { 'Private Endpoint' } else { 'Pública desabilitada' }) ("{0} regra(s) de firewall" -f $regras.Count)))
    [void]$out.Append('</div></section><section>' + (ChecksArea 'geral') + (Ferramentas))
    $kvS = [ordered]@{
        'Nome' = $nome; 'Endpoint' = $fqdn; 'Administrador' = $admin; 'Versão (Azure)' = "$verAz$(if ($verMin) { " ($verMin)" })"
        'SKU' = $skuN; 'Camada' = $tier; 'Região' = (G $s 'location'); 'Zona de disponibilidade' = (G $s 'availabilityZone'); 'Estado' = $estado
        'Função de replicação' = (G $s 'replicationRole'); 'Criptografia de dados' = $(if (G $s 'dataEncryption.type') { G $s 'dataEncryption.type' } else { 'Chave gerenciada pelo serviço' })
        'Autenticação' = ("senha {0} · Entra ID {1}" -f $authSenha, $authEntra); 'Criado em' = (Dt (G $s 'systemData.createdAt')); 'ID do recurso' = (G $s 'id')
    }
    if ($vr) {
        $kvS['Versão (banco)'] = $vr.versao_completa; $kvS['Iniciado em (UTC)'] = $vr.inicio_utc; $kvS['Hora do servidor (UTC)'] = $vr.data_hora_utc
        $kvS['Fuso (TimeZone)'] = $vr.fuso; $kvS['Data checksums'] = $vr.data_checksums; $kvS['Usuário da coleta'] = $vr.usuario_coleta
        $kvS['Bancos analisados'] = (@(Lista $D.BancosAnalisados) -join ', ')
    }
    [void]$out.Append((Det '01' 'Servidor' 'Dados do recurso no Azure Resource Manager e do PostgreSQL.' (KV $kvS) $null))
    $tags = G $s 'tags'
    if ($tags) { $rows = foreach ($p in $tags.PSObject.Properties) { [pscustomobject]@{ 'Tag' = $p.Name; 'Valor' = "$($p.Value)" } }; if (@($rows).Count) { [void]$out.Append((Det '01' 'Marcações (tags)' '' (Tbl $rows 'Tag', 'Valor' -Data) @($rows).Count)) } }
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
    foreach ($x in @(@('CPU', $mCpu), @('Memória', $mMem), @('IOPS provisionados', $mIo), @('Storage', $mSt))) {
        if ($x[1]) { $bars += [pscustomobject]@{ N = $x[0] + ' (média)'; P = $x[1].Media; C = $(if ($x[1].Media -gt 85) { 'crit' } elseif ($x[1].Media -gt 70) { 'warn' } else { 'ok' }); T = (Num $x[1].Media 1) + '%' }
            $bars += [pscustomobject]@{ N = $x[0] + ' (pico)'; P = $x[1].Max; C = $(if ($x[1].Max -gt 95) { 'crit' } elseif ($x[1].Max -gt 85) { 'warn' } else { 'db' }); T = (Num $x[1].Max 1) + '%' } }
    }
    [void]$out.Append((Card "Médias e picos em $($D.DiasMetricas) dias" (Bars $bars)))
    [void]$out.Append((Card 'CPU (%)' (Grafico $mCpu)))
    [void]$out.Append((Card 'Memória (%)' (Grafico $mMem)))
    [void]$out.Append((Card 'Consumo de IOPS (%)' (Grafico $mIo)))
    [void]$out.Append((Card 'Conexões ativas' (Grafico $mCon '' 0)))
    [void]$out.Append((Card 'Storage (%)' (Grafico $mSt)))
    [void]$out.Append('</div>' + (Ferramentas))
    $rows = foreach ($k in @($D.Metricas.PSObject.Properties | ForEach-Object { $_.Name })) { $m = Resumo-Metrica $D $k; if ($m) { [pscustomobject]@{ 'Métrica' = $k; 'Média' = (Num $m.Media 2); 'Máximo' = (Num $m.Max 2); 'Total no período' = $(if ($k -match 'connections_failed') { Num $m.Total 0 } else { '' }); 'Pontos (horas)' = @($m.Pontos).Count } } }
    $rows = @($rows | Sort-Object 'Métrica' -Unique)
    [void]$out.Append((Det '03' 'Métricas do Azure Monitor' "Agregação por hora nos últimos $($D.DiasMetricas) dias (az monitor metrics list). storage_used e txlogs_storage_used em bytes." (Tbl $rows 'Métrica', 'Média', 'Máximo', 'Total no período', 'Pontos (horas)' -Num 'Média', 'Máximo', 'Total no período', 'Pontos (horas)' -Data) @($rows).Count))
    $kv = [ordered]@{
        'SKU / camada' = "$skuN / $tier"; 'vCores / memória (estimado pelo SKU)' = "$($rec.VCores) / $($rec.MemGB) GiB"; 'Storage provisionado' = "$stGB GB"
        'Storage usado (último)' = $(if ($mStU) { Bytes $mStU.Ultimo } else { '' }); 'Log de transações (WAL) usado' = $(if ($mWal) { Bytes $mWal.Ultimo } else { '' })
        'Tipo de storage' = $stType; 'Camada de desempenho (tier)' = $stTier; 'IOPS provisionados' = $iops; 'Auto-grow' = $ag
        'Maior ID de transação usado (máx.)' = $(if ($mXid) { Num $mXid.Max 0 } else { '' })
    }
    [void]$out.Append((Det '03' 'Computação e armazenamento' '' (KV $kv) $null))
    $kv = [ordered]@{
        'Retenção' = "$ret dias"; 'Geo-redundância' = $geo; 'Ponto de restauração mais antigo' = (Dt $er)
        'Alta disponibilidade' = $haMode; 'Estado do HA' = (G $s 'highAvailability.state'); 'Zona do standby' = (G $s 'highAvailability.standbyAvailabilityZone')
        'Função de replicação' = (G $s 'replicationRole'); 'Capacidade de réplicas' = (G $s 'replicaCapacity')
    }
    [void]$out.Append((Det '03' 'Backup, alta disponibilidade e replicação' '' (KV $kv) $null))
    $rows = foreach ($b in @(Lista $D.Backups)) { [pscustomobject]@{ 'Backup' = $b.name; 'Tipo' = $b.backupType; 'Concluído em' = (Dt $b.completedTime); 'Origem' = $b.source } }
    [void]$out.Append((Det '03' 'Backups disponíveis' 'az postgres flexible-server backup list (até 40 mais recentes).' (Tbl $rows 'Backup', 'Tipo', 'Concluído em', 'Origem' -Data) @($rows).Count))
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
    $imp = 'max_connections', 'shared_buffers', 'effective_cache_size', 'work_mem', 'maintenance_work_mem', 'max_wal_size', 'min_wal_size', 'checkpoint_timeout', 'random_page_cost', 'effective_io_concurrency',
    'max_parallel_workers', 'max_parallel_workers_per_gather', 'autovacuum', 'autovacuum_max_workers', 'autovacuum_naptime', 'autovacuum_vacuum_scale_factor', 'autovacuum_analyze_scale_factor', 'autovacuum_vacuum_cost_limit',
    'idle_in_transaction_session_timeout', 'statement_timeout', 'lock_timeout', 'log_min_duration_statement', 'log_lock_waits', 'log_autovacuum_min_duration', 'log_checkpoints', 'track_io_timing',
    'shared_preload_libraries', 'azure.extensions', 'pg_qs.query_capture_mode', 'pgms_wait_sampling.query_capture_mode', 'metrics.collector_database_activity', 'pgbouncer.enabled', 'wal_level', 'max_replication_slots', 'max_wal_senders', 'timezone', 'TimeZone'
    $rows = foreach ($k in $imp) {
        $v = ParU $k; if ($null -eq $v) { continue }
        $p = $ParAz[$k]; $st = $Set[$k]
        [pscustomobject]@{ 'Parâmetro' = $k; 'Valor' = $v; 'Padrão' = $(if ($p) { $p.defaultValue } elseif ($st) { $st.boot_val } else { '' }); 'Origem' = $(if ($p) { $p.source } elseif ($st) { $st.source } else { '' }); 'Reinício pendente' = $(if (($p -and $p.isConfigPendingRestart -eq $true) -or ($st -and (Sim $st.pending_restart))) { 'SIM' } else { '' }) }
    }
    [void]$out.Append((Det '03' 'Parâmetros importantes' 'Valor atual (pg_settings), padrão e origem.' (Tbl $rows 'Parâmetro', 'Valor', 'Padrão', 'Origem', 'Reinício pendente' -Wide 'Valor' -Data) @($rows).Count))
    $rows = foreach ($p in (@(Lista $D.Parametros) | Where-Object { "$($_.source)" -eq 'user-override' } | Sort-Object name)) { [pscustomobject]@{ 'Parâmetro' = $p.name; 'Valor' = $p.value; 'Padrão' = $p.defaultValue; 'Reinício pendente' = $(if ($p.isConfigPendingRestart -eq $true) { 'SIM' } else { '' }) } }
    [void]$out.Append((Det '03' 'Parâmetros alterados do padrão' 'Parâmetros com origem user-override (az postgres flexible-server parameter list).' (Tbl $rows 'Parâmetro', 'Valor', 'Padrão', 'Reinício pendente' -Wide 'Valor' -Data) @($rows).Count))
    [void]$out.Append('</section></div>')

    # --- Segurança
    [void]$out.Append('<div class="tabpane" id="t-seguranca"><section><h2><span class="num">04</span>Segurança</h2><p class="lead">Exposição de rede, criptografia em trânsito, autenticação, auditoria, roles e privilégios.</p>' + (ChecksArea 'seguranca') + (Ferramentas))
    $rows = foreach ($r in $regras) {
        $st = if ("$($r.startIpAddress)" -eq '0.0.0.0' -and "$($r.endIpAddress)" -eq '255.255.255.255') { 'CRIT' } elseif ("$($r.startIpAddress)" -eq '0.0.0.0' -and "$($r.endIpAddress)" -eq '0.0.0.0') { 'WARN' } elseif ($r -in $amplas) { 'WARN' } else { 'OK' }
        [pscustomobject]@{ 'Regra' = $r.name; 'IP inicial' = $r.startIpAddress; 'IP final' = $r.endIpAddress; 'Avaliação' = (Badge $st $(switch ($st) { 'CRIT' { 'Toda a internet' } 'WARN' { if ("$($r.endIpAddress)" -eq '0.0.0.0') { 'Serviços do Azure' } else { 'Faixa ampla' } } default { 'OK' } })) }
    }
    [void]$out.Append((Det '04' 'Regras de firewall' ("Acesso público: {0}. {1}" -f $pub, $(if ($subnet) { "Sub-rede delegada: $(($subnet -split '/')[-1])" } else { '' })) (Tbl $rows 'Regra', 'IP inicial', 'IP final', 'Avaliação' -Raw 'Avaliação' -Data) @($rows).Count))
    $kv = [ordered]@{}; foreach ($k in 'require_secure_transport', 'ssl_min_protocol_version', 'ssl_max_protocol_version', 'password_encryption', 'log_connections', 'log_disconnections', 'pgaudit.log', 'pgaudit.log_catalog', 'pgaudit.log_relation', 'shared_preload_libraries', 'azure.extensions') { $v = ParU $k; if ($null -ne $v) { $kv[$k] = $v } }
    $kv['Autenticação por senha'] = $authSenha; $kv['Autenticação Microsoft Entra'] = $authEntra
    $kv['Administradores Entra'] = (@(Lista $D.AdAdmins) | ForEach-Object { "$($_.login) ($($_.tipo))" }) -join ', '
    $kv['Defender (assinatura)'] = $D.Defender
    [void]$out.Append((Det '04' 'Configurações de segurança' '' (KV $kv) $null))
    if ($temDb) {
        $rows = foreach ($r in $tls) { [pscustomobject]@{ 'Usuário' = $r.usuario; 'Origem' = $r.origem; 'TLS' = (Badge $(if ($r.tls -eq 'SEM TLS') { 'WARN' } else { 'OK' }) $r.tls); 'Conexões' = $r.conexoes } }
        [void]$out.Append((Det '04' 'Criptografia das conexões ativas' 'Versão de TLS de cada conexão no momento da coleta (pg_stat_ssl).' (Tbl $rows 'Usuário', 'Origem', 'TLS', 'Conexões' -Raw 'TLS' -Num 'Conexões' -Data) @($rows).Count))
        $rows = foreach ($r in $roles) {
            $sys = & $sysRole $r
            $adm = "$($r.membro_de)" -match 'azure_pg_admin' -or (Sim $r.superuser)
            $st = if ($sys) { 'INFO' } elseif ($r.role -eq $admin) { 'INFO' } elseif ((Sim $r.login) -and ($adm -or (Sim $r.cria_role) -or (Sim $r.bypass_rls))) { 'WARN' } else { 'OK' }
            [pscustomobject]@{ 'Role' = $r.role; 'Tipo' = $(if ($sys) { 'Sistema/Azure' } elseif ($r.role -eq $admin) { 'Administrador' } elseif (Sim $r.login) { 'Login' } else { 'Grupo' }); 'Avaliação' = (Badge $st $(switch ($st) { 'WARN' { 'Privilégio amplo' } 'OK' { 'OK' } default { '-' } }))
                'Membro de' = $r.membro_de; 'CREATEROLE' = (SN (Sim $r.cria_role)); 'CREATEDB' = (SN (Sim $r.cria_banco)); 'Replicação' = (SN (Sim $r.replicacao)); 'Limite conexões' = $r.limite_conexoes; 'Senha válida até' = $r.senha_valida_ate; 'Dono de bancos' = $r.bancos_dono; 'Configuração' = $r.configuracao }
        }
        [void]$out.Append((Det '04' 'Roles e usuários' 'pg_roles. Roles internas do Azure (azure_pg_admin, azuresu, replication) são gerenciadas pela Microsoft.' (Tbl $rows 'Role', 'Tipo', 'Avaliação', 'Membro de', 'CREATEROLE', 'CREATEDB', 'Replicação', 'Limite conexões', 'Senha válida até', 'Dono de bancos', 'Configuração' -Raw 'Avaliação' -Data) @($rows).Count))
        $rows = foreach ($o in $objs) { [pscustomobject]@{ 'Banco' = $o.banco; 'Dono do schema public' = $o.dono_schema_public; 'PUBLIC pode criar em public' = $(if (Sim $o.public_pode_criar) { (Badge 'WARN' 'SIM') } else { (Badge 'OK' 'NÃO') }); 'Funções SECURITY DEFINER' = $o.funcoes_security_definer } }
        [void]$out.Append((Det '04' 'Permissões no schema public' '' (Tbl $rows 'Banco', 'Dono do schema public', 'PUBLIC pode criar em public', 'Funções SECURITY DEFINER' -Raw 'PUBLIC pode criar em public' -Num 'Funções SECURITY DEFINER' -Data) @($rows).Count))
    }
    [void]$out.Append('</section></div>')

    # --- Bancos
    [void]$out.Append('<div class="tabpane" id="t-bancos"><section><h2><span class="num">05</span>Bancos de dados</h2><p class="lead">Bancos, tamanhos, extensões, estrutura das tabelas e manutenção (vacuum e wraparound).</p>' + (ChecksArea 'bancos'))
    if ($temDb) {
        $max = [math]::Max([double]1, ($bUsr | ForEach-Object { Int $_.tamanho_bytes } | Measure-Object -Maximum).Maximum)
        $bb = foreach ($b in ($bUsr | Select-Object -First 15)) { $t = Int $b.tamanho_bytes; [pscustomobject]@{ N = $b.banco; P = (100.0 * $t / $max); C = 'db'; T = (Bytes $t) } }
        [void]$out.Append('<div class="sub-h">Tamanho por banco</div>' + (Card 'Tamanho em disco (pg_database_size)' (Bars $bb)) + (Ferramentas))
        $rows = foreach ($b in $bancos) {
            $h = (Int $b.blocos_lidos_cache); $r = (Int $b.blocos_lidos_disco)
            [pscustomobject]@{ 'Banco' = $b.banco; 'Dono' = $b.dono; 'Encoding' = $b.encoding; 'Collate' = $b.collate; 'Tamanho' = (Bytes (Int $b.tamanho_bytes)); 'Conexões' = $b.conexoes; 'Cache %' = $(if ($h + $r) { Num (100.0 * $h / ($h + $r)) 2 } else { '' }); 'Commits' = (Num $b.commits 0); 'Rollbacks' = (Num $b.rollbacks 0); 'Deadlocks' = $b.deadlocks; 'Temp' = (Bytes (Int $b.bytes_temp)); 'Idade XID (mi)' = (Num ((Int $b.idade_xid) / 1e6) 0); 'Stats desde (UTC)' = $b.stats_reset_utc }
        }
        [void]$out.Append((Det '05' 'Bancos do servidor' 'pg_database + pg_stat_database (contadores desde o reset das estatísticas).' (Tbl $rows 'Banco', 'Dono', 'Encoding', 'Collate', 'Tamanho', 'Conexões', 'Cache %', 'Commits', 'Rollbacks', 'Deadlocks', 'Temp', 'Idade XID (mi)', 'Stats desde (UTC)' -Num 'Tamanho', 'Conexões', 'Cache %', 'Commits', 'Rollbacks', 'Deadlocks', 'Temp', 'Idade XID (mi)' -Data) $bancos.Count))
        $rows = foreach ($o in $objs) { [pscustomobject]@{ 'Banco' = $o.banco; 'Schemas' = $o.esquemas; 'Tabelas' = $o.tabelas; 'Particionadas' = $o.tabelas_particionadas; 'Views' = $o.views; 'Views mat.' = $o.views_materializadas; 'Índices' = $o.indices; 'Sequências' = $o.sequencias; 'Funções' = $o.funcoes; 'Triggers' = $o.triggers; 'Tabelas externas' = $o.tabelas_externas; 'Large objects' = $o.large_objects } }
        [void]$out.Append((Det '05' 'Objetos por banco' '' (Tbl $rows 'Banco', 'Schemas', 'Tabelas', 'Particionadas', 'Views', 'Views mat.', 'Índices', 'Sequências', 'Funções', 'Triggers', 'Tabelas externas', 'Large objects' -Num 'Schemas', 'Tabelas', 'Particionadas', 'Views', 'Views mat.', 'Índices', 'Sequências', 'Funções', 'Triggers', 'Tabelas externas', 'Large objects' -Data) @($rows).Count))
        $rows = foreach ($e in $ext) { [pscustomobject]@{ 'Banco' = $e.banco; 'Extensão' = $e.extensao; 'Versão' = $e.versao; 'Disponível' = $e.versao_disponivel; 'Schema' = $e.esquema; 'Atualizar' = $(if (Sim $e.atualizacao_disponivel) { (Badge 'INFO' 'SIM') } else { '' }) } }
        [void]$out.Append((Det '05' 'Extensões instaladas' 'pg_extension em cada banco. Extensões permitidas no servidor: parâmetro azure.extensions.' (Tbl $rows 'Banco', 'Extensão', 'Versão', 'Disponível', 'Schema', 'Atualizar' -Raw 'Atualizar' -Data) @($rows).Count))
        $rows = foreach ($e in (Rows $D 'db_esquemas')) { [pscustomobject]@{ 'Banco' = $e.banco; 'Schema' = $e.esquema; 'Dono' = $e.dono; 'Tabelas' = $e.tabelas; 'Tamanho' = (Bytes (Int $e.tamanho_bytes)) } }
        [void]$out.Append((Det '05' 'Schemas' '' (Tbl $rows 'Banco', 'Schema', 'Dono', 'Tabelas', 'Tamanho' -Num 'Tabelas', 'Tamanho' -Data) @($rows).Count))
        $rows = foreach ($t in ((Rows $D 'db_maiores_tabelas') | Sort-Object { Int $_.total_bytes } -Descending | Select-Object -First 40)) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Total' = (Bytes (Int $t.total_bytes)); 'Dados' = (Bytes (Int $t.dados_bytes)); 'Índices' = (Bytes (Int $t.indices_bytes)); 'Linhas vivas' = (Num $t.linhas_vivas 0); 'Mortas' = (Num $t.linhas_mortas 0); '% mortas' = $t.pct_mortas; 'Seq. scans' = (Num $t.leituras_seq 0); 'Index scans' = (Num $t.leituras_indice 0); 'Último vacuum (UTC)' = $t.ultimo_vacuum_utc; 'Último analyze (UTC)' = $t.ultimo_analyze_utc } }
        [void]$out.Append((Det '05' 'Maiores tabelas' 'Top 30 por banco (tabela + índices + TOAST), consolidadas.' (Tbl $rows 'Banco', 'Tabela', 'Total', 'Dados', 'Índices', 'Linhas vivas', 'Mortas', '% mortas', 'Seq. scans', 'Index scans', 'Último vacuum (UTC)', 'Último analyze (UTC)' -Num 'Total', 'Dados', 'Índices', 'Linhas vivas', 'Mortas', '% mortas', 'Seq. scans', 'Index scans' -Data) @($rows).Count))
        $rows = foreach ($t in $vac) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Total' = (Bytes (Int $t.total_bytes)); 'Linhas vivas' = (Num $t.linhas_vivas 0); 'Mortas' = (Num $t.linhas_mortas 0); '% mortas' = $t.pct_mortas; 'Modif. desde analyze' = (Num $t.modificadas_desde_analyze 0); 'Último vacuum (UTC)' = $t.ultimo_vacuum_utc; 'Último analyze (UTC)' = $t.ultimo_analyze_utc; 'Autovacuums' = $t.autovacuums } }
        [void]$out.Append((Det '05' 'Tuplas mortas e estatísticas desatualizadas' 'Tabelas com mais de 20% de tuplas mortas (mín. 10 mil) ou com mais de 10 mil linhas sem ANALYZE. Ajustar autovacuum por tabela (autovacuum_vacuum_scale_factor) ou rodar VACUUM (ANALYZE) fora do horário.' (Tbl $rows 'Banco', 'Tabela', 'Total', 'Linhas vivas', 'Mortas', '% mortas', 'Modif. desde analyze', 'Último vacuum (UTC)', 'Último analyze (UTC)', 'Autovacuums' -Num 'Total', 'Linhas vivas', 'Mortas', '% mortas', 'Modif. desde analyze', 'Autovacuums' -Data) $vac.Count))
        $rows = foreach ($t in $wrap) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Idade XID (mi)' = (Num ((Int $t.idade_xid) / 1e6) 0); 'Total' = (Bytes (Int $t.total_bytes)) } }
        [void]$out.Append((Det '05' 'Tabelas com idade de transação acima de 150 mi' 'Candidatas a VACUUM (FREEZE). O autovacuum força o congelamento em autovacuum_freeze_max_age (padrão 200 mi).' (Tbl $rows 'Banco', 'Tabela', 'Idade XID (mi)', 'Total' -Num 'Idade XID (mi)', 'Total' -Data) $wrap.Count))
        $rows = foreach ($t in $semPk) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Linhas (estim.)' = $(if ((Int $t.linhas_estimadas) -lt 0) { 'sem analyze' } else { Num $t.linhas_estimadas 0 }); 'Total' = (Bytes (Int $t.total_bytes)); 'Tem índice único' = (SN (Sim $t.tem_indice_unico)); 'REPLICA IDENTITY FULL' = (SN (Sim $t.replica_identity_full)) } }
        [void]$out.Append((Det '05' 'Tabelas sem chave primária' 'Até 300 por banco, maiores primeiro.' (Tbl $rows 'Banco', 'Tabela', 'Linhas (estim.)', 'Total', 'Tem índice único', 'REPLICA IDENTITY FULL' -Num 'Linhas (estim.)', 'Total' -Data) $semPk.Count))
        $rows = foreach ($t in (@($seqs) + @($intSeq))) { [pscustomobject]@{ 'Banco' = $t.banco; 'Objeto' = $(if ($t.sequencia) { "$($t.esquema).$($t.sequencia)" } else { "$($t.esquema).$($t.tabela).$($t.coluna)" }); 'Tipo' = $t.tipo; 'Último valor' = (Num $t.ultimo_valor 0); 'Máximo' = $(if ($t.valor_maximo) { Num $t.valor_maximo 0 } else { '2.147.483.647' }); '% usado' = $t.pct_usado } }
        [void]$out.Append((Det '05' 'Sequências acima de 50% do limite' 'pg_sequences e colunas integer ligadas a sequência (serial/identity).' (Tbl $rows 'Banco', 'Objeto', 'Tipo', 'Último valor', 'Máximo', '% usado' -Num 'Último valor', 'Máximo', '% usado' -Data) @($rows).Count))
    } else { [void]$out.Append('<p class="note warn">' + (Esc $D.DbStatus) + '</p>') }
    [void]$out.Append('</section></div>')

    # --- Desempenho
    [void]$out.Append('<div class="tabpane" id="t-performance"><section><h2><span class="num">06</span>Desempenho</h2><p class="lead">Estatísticas acumuladas desde o último reset (pg_stat_*), conexões no momento da coleta e consultas mais pesadas.</p>' + (ChecksArea 'performance'))
    if ($temDb) {
        $ind = [ordered]@{
            'Uptime' = $(if ($vr) { Span ([timespan]::FromSeconds((Int $vr.uptime_s))) } else { '' }); 'Conexões de clientes (total / ativas / ociosas)' = $(if ($bl) { "$($bl.total_clientes) / $($bl.ativas) / $($bl.ociosas)" } else { '' })
            'Idle in transaction (total / > 5 min)' = $(if ($bl) { "$($bl.idle_em_transacao) / $($bl.idle_em_transacao_5min)" } else { '' }); 'max_connections' = (Par 'max_connections')
            'shared_buffers' = (ParU 'shared_buffers'); 'effective_cache_size' = (ParU 'effective_cache_size'); 'work_mem' = (ParU 'work_mem'); 'maintenance_work_mem' = (ParU 'maintenance_work_mem')
            'Checkpoints (agendados / forçados)' = $(if ($ck) { "$(Num $ck.agendados 0) / $(Num $ck.solicitados 0)" } else { '' }); 'Buffers gravados (checkpoint / bgwriter / backends)' = $(if ($ck) { "$(Num $ck.buffers_checkpoint 0) / $(Num $ck.buffers_bgwriter 0) / $(Num $ck.buffers_backend 0)" } else { '' })
            'Transações (commits / rollbacks)' = "$(Num (($bancos | ForEach-Object { Int $_.commits } | Measure-Object -Sum).Sum) 0) / $(Num (($bancos | ForEach-Object { Int $_.rollbacks } | Measure-Object -Sum).Sum) 0)"
            'Arquivos temporários (qtd / volume)' = "$(Num (($bancos | ForEach-Object { Int $_.arquivos_temp } | Measure-Object -Sum).Sum) 0) / $(Bytes $tb)"
        }
        [void]$out.Append((Ferramentas) + (Det '06' 'Indicadores do servidor' 'pg_stat_database, pg_stat_bgwriter/pg_stat_checkpointer, pg_stat_activity, pg_settings.' (KV $ind) $null))
        $rows = foreach ($q in $pgss) { [pscustomobject]@{ 'Banco' = $q.banco; 'Usuário' = $q.usuario; 'Consulta (normalizada)' = $q.consulta; 'Execuções' = (Num $q.execucoes 0); 'Tempo total (s)' = (Num $q.tempo_total_s 1); 'Médio (ms)' = (Num $q.tempo_medio_ms 2); 'Máx. (ms)' = (Num $q.tempo_max_ms 0); 'Linhas' = (Num $q.linhas 0); '% cache' = $q.pct_cache; 'Blocos temp.' = (Num $q.blocos_temp_escritos 0) } }
        [void]$out.Append((Det '06' 'Top 25 consultas por tempo total' $(if ($D.PgssBanco) { "pg_stat_statements (lida no banco $($D.PgssBanco); cobre todos os bancos)." } else { 'pg_stat_statements não está criada em nenhum banco analisado.' }) (Tbl $rows 'Banco', 'Usuário', 'Consulta (normalizada)', 'Execuções', 'Tempo total (s)', 'Médio (ms)', 'Máx. (ms)', 'Linhas', '% cache', 'Blocos temp.' -Wide 'Consulta (normalizada)' -Num 'Execuções', 'Tempo total (s)', 'Médio (ms)', 'Máx. (ms)', 'Linhas', '% cache', 'Blocos temp.' -Data) @($rows).Count))
        $rows = foreach ($c in (Rows $D 'conexoes')) { [pscustomobject]@{ 'Banco' = $c.banco; 'Usuário' = $c.usuario; 'Aplicação' = $c.aplicacao; 'Origem' = $c.origem; 'Estado' = $c.estado; 'Conexões' = $c.qtd; 'Maior tempo no estado (s)' = (Num $c.maior_tempo_estado_s 0); 'Conexão mais antiga' = (Span ([timespan]::FromSeconds((Int $c.conexao_mais_antiga_s)))) } }
        [void]$out.Append((Det '06' 'Conexões no momento da coleta' 'pg_stat_activity agrupado (só conexões de clientes).' (Tbl $rows 'Banco', 'Usuário', 'Aplicação', 'Origem', 'Estado', 'Conexões', 'Maior tempo no estado (s)', 'Conexão mais antiga' -Num 'Conexões', 'Maior tempo no estado (s)' -Data) @($rows).Count))
        $rows = foreach ($t in $sl) { [pscustomobject]@{ 'PID' = $t.pid; 'Banco' = $t.banco; 'Usuário' = $t.usuario; 'Aplicação' = $t.aplicacao; 'Estado' = $t.estado; 'Transação (s)' = (Num $t.transacao_s 0); 'Consulta (s)' = (Num $t.consulta_s 0); 'Espera' = $t.espera; 'Consulta' = $t.consulta } }
        [void]$out.Append((Det '06' 'Transações e consultas com mais de 5 minutos' '' (Tbl $rows 'PID', 'Banco', 'Usuário', 'Aplicação', 'Estado', 'Transação (s)', 'Consulta (s)', 'Espera', 'Consulta' -Wide 'Consulta' -Num 'Transação (s)', 'Consulta (s)' -Data) @($rows).Count))
        $rows = foreach ($t in $naoUs) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Índice' = $t.indice; 'Tamanho' = (Bytes (Int $t.tamanho_bytes)) } }
        [void]$out.Append((Det '06' 'Índices sem uso desde o reset das estatísticas' 'pg_stat_user_indexes (idx_scan = 0), sem índices únicos e de PK. Até 50 por banco.' (Tbl $rows 'Banco', 'Tabela', 'Índice', 'Tamanho' -Num 'Tamanho' -Data) @($rows).Count))
        $rows = foreach ($t in $dup) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Índices iguais' = $t.indices; 'Tamanho total' = (Bytes (Int $t.tamanho_bytes)); 'Definição' = $t.definicao } }
        [void]$out.Append((Det '06' 'Índices duplicados' '' (Tbl $rows 'Banco', 'Tabela', 'Índices iguais', 'Tamanho total', 'Definição' -Wide 'Definição' -Num 'Tamanho total' -Data) @($rows).Count))
        $rows = foreach ($t in $inval) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Índice' = $t.indice; 'Tamanho' = (Bytes (Int $t.tamanho_bytes)) } }
        [void]$out.Append((Det '06' 'Índices inválidos' '' (Tbl $rows 'Banco', 'Tabela', 'Índice', 'Tamanho' -Num 'Tamanho' -Data) @($rows).Count))
        $rows = foreach ($t in $fkSem) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'FK' = $t.fk; 'Colunas' = $t.colunas; 'Referencia' = $t.referencia; 'Tamanho da tabela' = (Bytes (Int $t.total_bytes)) } }
        [void]$out.Append((Det '06' 'Chaves estrangeiras sem índice' 'Criar índice nas colunas da FK (CREATE INDEX CONCURRENTLY).' (Tbl $rows 'Banco', 'Tabela', 'FK', 'Colunas', 'Referencia', 'Tamanho da tabela' -Num 'Tamanho da tabela' -Data) @($rows).Count))
        $rows = foreach ($t in $sq) { [pscustomobject]@{ 'Banco' = $t.banco; 'Tabela' = "$($t.esquema).$($t.tabela)"; 'Seq. scans' = (Num $t.leituras_seq 0); 'Linhas lidas em seq. scan' = (Num $t.linhas_lidas_seq 0); 'Index scans' = (Num $t.leituras_indice 0); 'Linhas vivas' = (Num $t.linhas_vivas 0); 'Dados' = (Bytes (Int $t.dados_bytes)) } }
        [void]$out.Append((Det '06' 'Tabelas lidas por varredura sequencial' 'Tabelas com mais de 10 mil linhas em que a leitura sequencial domina.' (Tbl $rows 'Banco', 'Tabela', 'Seq. scans', 'Linhas lidas em seq. scan', 'Index scans', 'Linhas vivas', 'Dados' -Num 'Seq. scans', 'Linhas lidas em seq. scan', 'Index scans', 'Linhas vivas', 'Dados' -Data) @($rows).Count))
        $rows = foreach ($r in (Rows $D 'replicacao')) { [pscustomobject]@{ 'Aplicação' = $r.aplicacao; 'Origem' = $r.origem; 'Estado' = $r.estado; 'Sincronismo' = $r.sincronismo; 'Atraso' = (Bytes (Int $r.atraso_bytes)); 'Atraso replay (s)' = $r.atraso_replay_s } }
        [void]$out.Append((Det '06' 'Replicação física (pg_stat_replication)' 'Réplicas e standby de HA conectados.' (Tbl $rows 'Aplicação', 'Origem', 'Estado', 'Sincronismo', 'Atraso', 'Atraso replay (s)' -Num 'Atraso', 'Atraso replay (s)' -Data) @($rows).Count))
        $rows = foreach ($r in $slots) { [pscustomobject]@{ 'Slot' = $r.slot; 'Tipo' = $r.tipo; 'Plugin' = $r.plugin; 'Banco' = $r.banco; 'Ativo' = (SN (Sim $r.ativo)); 'WAL retido' = $(if ($r.wal_retido_bytes) { Bytes (Int $r.wal_retido_bytes) } else { '' }) } }
        [void]$out.Append((Det '06' 'Slots de replicação' 'Slot inativo retém WAL e enche o storage.' (Tbl $rows 'Slot', 'Tipo', 'Plugin', 'Banco', 'Ativo', 'WAL retido' -Num 'WAL retido' -Data) @($rows).Count))
    } else { [void]$out.Append('<p class="note warn">' + (Esc $D.DbStatus) + '</p>') }
    [void]$out.Append('</section></div>')

    # --- Versão e upgrade
    [void]$out.Append('<div class="tabpane" id="t-upgrade"><section id="upgrade"><h2><span class="num">07</span>Versão e upgrade do PostgreSQL</h2><p class="lead">Ciclo de vida da versão no Azure, prontidão do ambiente e roteiro recomendado para o upgrade de versão principal.</p>')
    if ($alerta) { [void]$out.Append($alerta) } else { [void]$out.Append('<div class="alerta ok"><h3>Versão com suporte padrão</h3><p>O servidor está no PostgreSQL ' + (Esc $versao) + $(if ($ciclo) { ', com suporte padrão do Azure até ' + (& $dfmt $ciclo.Padrao) } else { '' }) + '.</p></div>') }
    [void]$out.Append((ChecksArea 'upgrade'))
    $rows = foreach ($k in $Script:CicloPg.Keys) { $c = $Script:CicloPg[$k]; [pscustomobject]@{ 'Versão' = $(if ($k -eq $major) { "$k (este servidor)" } else { $k }); 'Fim do suporte padrão' = (& $dfmt $c.Padrao); 'Cobrança do suporte estendido' = $(if ($c.Cobranca) { & $dfmt $c.Cobranca } else { '-' }); 'Fim do suporte estendido' = $(if ($c.Estendido) { & $dfmt $c.Estendido } else { '-' }) } }
    [void]$out.Append('<div class="sub-h">Ciclo de vida das versões no Azure</div>' + (Tbl $rows 'Versão', 'Fim do suporte padrão', 'Cobrança do suporte estendido', 'Fim do suporte estendido' -Data))
    if ($jaNoDestino) { [void]$out.Append('<div class="sub-h">Roteiro recomendado</div><div class="card"><p style="margin:0">O servidor já está no PostgreSQL ' + (Esc $major) + ', versão principal mais recente recomendada. Não há upgrade de versão principal a planejar; manter as versões menores em dia pela janela de manutenção do Azure.</p></div>') } else {
    [void]$out.Append('<div class="sub-h">Roteiro recomendado</div><div class="card"><ol style="margin:0;padding-left:18px">' +
        '<li>Corrigir os pontos de prontidão acima (réplicas de leitura, slots lógicos, índices inválidos, senhas MD5) e listar as extensões de cada banco.</li>' +
        '<li>Testar: restaurar uma cópia point-in-time deste servidor (Backup e restauração &gt; Restaurar), fazer o upgrade da cópia para o PostgreSQL ' + (Esc $dest) + ' e validar as aplicações e o tempo de indisponibilidade.</li>' +
        '<li>Na cópia atualizada: rodar <code>ANALYZE</code> em todos os bancos (o upgrade não leva as estatísticas do otimizador) e <code>ALTER EXTENSION ... UPDATE</code> nas extensões não nativas.</li>' +
        '<li>Antes do upgrade em produção: comunicar a janela, remover réplicas de leitura e slots lógicos. O Azure faz um backup automático antes de iniciar.</li>' +
        '<li>Executar o upgrade in-place: portal (Visão geral &gt; Atualizar) ou <code>az postgres flexible-server upgrade -g ' + (Esc (G $s 'resourceGroup')) + ' -n ' + (Esc $nome) + ' --version ' + (Esc $dest) + '</code>. Há indisponibilidade durante o processo e não existe downgrade (volta só por restauração em novo servidor).</li>' +
        '<li>Após o upgrade: <code>ANALYZE</code>, atualizar extensões, recriar réplicas/slots e acompanhar métricas e logs por alguns dias.</li></ol></div>') }
    [void]$out.Append('<p class="fonte">Fontes: <a href="https://learn.microsoft.com/azure/postgresql/configure-maintain/concepts-version-policy">Azure Database for PostgreSQL version policy</a>; <a href="https://learn.microsoft.com/azure/postgresql/configure-maintain/extended-support">Extended support</a>; <a href="https://learn.microsoft.com/azure/postgresql/flexible-server/concepts-major-version-upgrade">Major version upgrade</a>. Datas conferidas em 16/12/2026 (ajustáveis na tabela $CicloPg do script).</p>')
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
    $arq = Join-Path $PastaSaida ("Assessment_PostgreSQL_{0}_{1}.html" -f $nome, $stamp)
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

    $a = @('postgres', 'flexible-server', 'list')
    if ($GrupoRecursos) { $a += @('-g', $GrupoRecursos) }
    $lista = @(Invoke-Az $a | Where-Object { $null -ne $_ })
    if ($Servidores.Count) { $lista = @($lista | Where-Object { $_.name -in $Servidores }) }
    if ($lista.Count -eq 0) { Write-Warning 'Nenhum Azure Database for PostgreSQL Flexible Server encontrado com os filtros informados (confira a assinatura com -Assinatura).'; return }
    Write-Host ("Servidores: {0}" -f (($lista | ForEach-Object { $_.name }) -join ', '))

    # Script SQL e psql
    $secoes = @()
    if (-not $SemBanco) {
        $sqlArq = if ($ArquivoSql) { $ArquivoSql } else { Join-Path $PSScriptRoot 'PostgreSQL_Assessment_Coleta.sql' }
        if (Test-Path -LiteralPath $sqlArq) { $secoes = Ler-Secoes $sqlArq }
        else { Write-Warning "Script SQL não encontrado ($sqlArq). Será gerado só com dados de plataforma." }
        $Script:PsqlExe = if ($secoes.Count) { Find-Psql } else { $null }
        if ($secoes.Count -and -not $Script:PsqlExe) { Write-Warning 'psql não encontrado (instale as ferramentas de linha de comando do PostgreSQL ou o pgAdmin 4, ou use -PsqlExe). Será gerado só com dados de plataforma.' }
        if ($Script:PsqlExe) {
            $ver = (& $Script:PsqlExe --version 2>&1 | Out-String)
            if ($ver -match '(\d+)\.' -and [int]$Matches[1] -lt 12) { Write-Warning "psql $($Matches[1]) é antigo (precisa ser 12 ou superior por causa da saída --csv). Será gerado só com dados de plataforma."; $Script:PsqlExe = $null }
            else { Write-Host "Cliente psql: $($Script:PsqlExe) ($("$ver".Trim()))" }
        }
    }

    $senhaComum = $null
    foreach ($s in $lista) {
        $senha = ''
        if (-not $SemBanco -and $Script:PsqlExe) {
            if ($EntraId) {
                if (-not $Usuario) { Write-Warning '-EntraId exige -Usuario (o nome do usuário/grupo Entra cadastrado como administrador no servidor).' }
                else { try { $senha = (Invoke-Az @('account', 'get-access-token', '--resource-type', 'oss-rdbms')).accessToken } catch { Write-Warning "Não foi possível obter o token Entra: $($_.Exception.Message)" } }
            }
            elseif ($env:PG_ASSESSMENT_SENHA) { $senha = $env:PG_ASSESSMENT_SENHA }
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
        $json = Join-Path $PastaSaida ("Coleta_PostgreSQL_{0}_{1}.json" -f $nome, $Script:Agora.ToString('yyyyMMdd_HHmm'))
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

$Script:EstiloExtra = '<style>details>p.empty{margin:0 16px}.alerta{margin:22px 0 0;border:1px solid #F1C4C6;border-left:6px solid var(--crit);background:#FDF1F1;border-radius:8px;padding:16px 20px}.alerta h3{color:var(--crit);font-size:16px;margin:0 0 6px}.alerta p{margin:6px 0}.alerta ol{margin:6px 0 0 18px;padding:0}.alerta .datas{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin:12px 0 4px}.alerta .datas div{background:#fff;border-radius:6px;padding:8px 10px;border:1px solid #F1C4C6}.alerta .datas span{display:block;font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}.alerta .datas b{font-size:15px;color:var(--ink2)}.alerta.ok{border-left-color:var(--ok);background:#F1F8F3;border-color:#CFE6D7}.alerta.ok h3{color:var(--ok)}.legend .ls::before{background:var(--red)}.legend .lo::before{background:#9A9A94}.fonte{font-size:12px;color:var(--muted)}@media (max-width:900px){.alerta .datas{grid-template-columns:repeat(2,minmax(0,1fr))}}</style>'

$Script:RodapeB64 = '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'

Main
