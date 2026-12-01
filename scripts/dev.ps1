# ============================================
# JobHunter AI — Dev Orchestrator (checksum + install + start)
# Uso (da raiz do projeto):
#   .\scripts\dev.ps1                 # analiza checksum, instala o que
#                                     # precisa e inicia tudo em 1 terminal
#   .\scripts\dev.ps1 checksum        # mostra os hashes da estrutura de código
#   .\scripts\dev.ps1 status          # status dos serviços + health check
#   .\scripts\dev.ps1 stop            # para todos os serviços
#   .\scripts\dev.ps1 restart         # para e inicia tudo
#   .\scripts\dev.ps1 --force         # reinstala tudo e recompila o gateway
#   .\scripts\dev.ps1 --no-install    # inicia só os serviços (sem instalar)
#
# Se o PowerShell bloquear a execução:
#   Set-ExecutionPolicy -Scope Process RemoteSigned
#
# Arquivos gerados (gitignored, em .dev\):
#   .dev\manifest.json   — checksum (hash) da estrutura de código
#   .dev\pids.json       — PIDs dos serviços iniciados por este script
#   .dev\logs\*.log      — logs de cada serviço
# ============================================

param(
    [ValidateSet("start", "stop", "status", "restart", "checksum")]
    [string]$Command = "start",

    [switch]$Force,
    [switch]$NoInstall,

    [int]$AIPort = 8001,
    [int]$GWPort = 8080,
    [int]$WebPort = 3000
)

$ErrorActionPreference = "Stop"

$ROOT = Split-Path -Parent $PSScriptRoot
$DEV_DIR = Join-Path $ROOT ".dev"
$LOG_DIR = Join-Path $DEV_DIR "logs"
$MANIFEST = Join-Path $DEV_DIR "manifest.json"
$PIDS = Join-Path $DEV_DIR "pids.json"

$WEB_DIR = Join-Path $ROOT "jobhunter-ai\apps\web"
$AI_DIR = Join-Path $ROOT "jobhunter-ai\services\ai-service"
$GW_DIR = Join-Path $ROOT "jobhunter-ai\services\api-gateway"

# ---------------------------------------------------------------- helpers ----

function Write-Title([string]$msg) {
    Write-Host "`n=========================================" -ForegroundColor Cyan
    Write-Host "  $msg" -ForegroundColor Cyan
    Write-Host "=========================================" -ForegroundColor Cyan
}

function Write-Step([string]$msg) { Write-Host "[dev] $msg" -ForegroundColor Yellow }
function Write-Ok([string]$msg) { Write-Host "[ ok ] $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[warn] $msg" -ForegroundColor Magenta }
function Write-Fail([string]$msg) { Write-Host "[erro] $msg" -ForegroundColor Red }

# Hash SHA256 de uma área: combina o hash de cada arquivo (recursivo) e
# faz um hash final da lista ordenada — determinístico e sensível a qualquer
# mudança (adição, exclusão, alteração de conteúdo).
function Get-AreaHash([string[]]$Paths) {
    $entries = @()
    foreach ($p in $Paths) {
        $full = Join-Path $ROOT $p
        if (Test-Path -LiteralPath $full -PathType Container) {
            $files = Get-ChildItem -LiteralPath $full -Recurse -File -Force |
                Where-Object { $_.FullName -notmatch '\\(node_modules|__pycache__|\.next|\.git)\\' -and
                               $_.FullName -notmatch '\\(node_modules|__pycache__|\.next|\.git)$' -and
                               $_.Extension -ne '.pyc' }
            foreach ($f in $files) { $entries += $f.FullName }
        } elseif (Test-Path -LiteralPath $full -PathType Leaf) {
            $entries += $full
        }
    }
    if ($entries.Count -eq 0) { return "" }

    $parts = @()
    foreach ($f in $entries) {
        $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
        $rel = $f.Substring($ROOT.Length).TrimStart('\')
        $parts += "$rel|$h"
    }
    $combined = ($parts | Sort-Object) -join "`n"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($combined)
    $hex = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
    return $hex
}

function Get-Areas {
    @{
        web      = @{ deps = @('jobhunter-ai\apps\web\package.json', 'jobhunter-ai\apps\web\package-lock.json')
                      code = @('jobhunter-ai\apps\web\src', 'jobhunter-ai\apps\web\next.config.js',
                                'jobhunter-ai\apps\web\tsconfig.json',
                                'jobhunter-ai\apps\web\tailwind.config.js', 'jobhunter-ai\apps\web\postcss.config.js') }
        ai       = @{ deps = @('jobhunter-ai\services\ai-service\requirements.txt')
                      code = @('jobhunter-ai\services\ai-service\app') }
        gateway  = @{ deps = @('jobhunter-ai\services\api-gateway\cmd', 'jobhunter-ai\services\api-gateway\internal',
                               'jobhunter-ai\services\api-gateway\go.mod', 'jobhunter-ai\services\api-gateway\go.sum')
                      code = @('jobhunter-ai\services\api-gateway\cmd', 'jobhunter-ai\services\api-gateway\internal') }
    }
}

function Load-Manifest {
    if (Test-Path -LiteralPath $MANIFEST) {
        return Get-Content -LiteralPath $MANIFEST -Raw | ConvertFrom-Json
    }
    return $null
}

function Save-Manifest([object]$data) {
    if (-not (Test-Path -LiteralPath $DEV_DIR)) { New-Item -ItemType Directory -Path $DEV_DIR | Out-Null }
    $data.updated_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $data | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $MANIFEST -Encoding UTF8
}

function Get-PythonCmd {
    if (Get-Command python -ErrorAction SilentlyContinue) { return "python" }
    if (Get-Command py -ErrorAction SilentlyContinue) { return "py" }
    return $null
}

function Test-Http([string]$url, [int]$timeoutSec) {
    try {
        Invoke-WebRequest -Uri $url -TimeoutSec $timeoutSec -UseBasicParsing | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Get-RunningPids {
    if (Test-Path -LiteralPath $PIDS) {
        $data = Get-Content -LiteralPath $PIDS -Raw | ConvertFrom-Json
        return @($data)
    }
    return @()
}

function Kill-Tree([int]$procId) {
    if (Get-Process -Id $procId -ErrorAction SilentlyContinue) {
        & taskkill /PID $procId /T /F 2>$null | Out-Null
    }
}

# Carrega .env da raiz (se existir) para o ambiente do processo.
function Load-EnvFile {
    $envFile = Join-Path $ROOT ".env"
    if (-not (Test-Path -LiteralPath $envFile)) { return }
    foreach ($line in Get-Content -LiteralPath $envFile) {
        $line = $line.Trim()
        if ($line -eq "" -or $line.StartsWith("#")) { continue }
        $idx = $line.IndexOf('=')
        if ($idx -le 0) { continue }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim().Trim('"').Trim("'")
        [Environment]::SetEnvironmentVariable($key, $val, "Process")
    }
}

function Show-ChecksumSummary {
    $areas = Get-Areas
    $manifest = Load-Manifest
    Write-Title "Análise de checksum (estrutura de código)"
    foreach ($name in @('web', 'ai', 'gateway')) {
        $a = $areas[$name]
        $deps = Get-AreaHash $a.deps
        $code = Get-AreaHash $a.code
        $prev = $null
        if ($manifest -and $manifest.areas.PSObject.Properties[$name]) { $prev = $manifest.areas.$name.deps }
        $status = "inalterado"
        if (-not $prev) { $status = "primeira execução" }
        elseif ($prev -ne $deps) { $status = "MUDOU - instalar/recompilar" }
        $short = if ($deps) { $deps.Substring(0, 12) } else { "-" }
        Write-Host ("  {0,-8} deps={1}  [{2}]" -f $name, $short, $status) -ForegroundColor White
    }
}

# ---------------------------------------------------------------- installs ----

function Install-Web {
    $nodeModules = Join-Path $WEB_DIR "node_modules"
    if (-not (Test-Path -LiteralPath $nodeModules)) {
        Write-Step "web: node_modules ausente → npm install"
    } else {
        Write-Step "web: npm install (node_modules presente)"
    }
    if (-not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) {
        throw "npm.cmd não encontrado. Instale o Node.js primeiro."
    }
    & npm.cmd install --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { throw "npm install falhou (exit $LASTEXITCODE)." }
    Write-Ok "web: pacotes instalados"
}

function Install-AI {
    $venvDir = Join-Path $AI_DIR "venv"
    $venvPython = Join-Path $venvDir "Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $venvPython)) {
        $py = Get-PythonCmd
        if (-not $py) { throw "Python não encontrado. Instale o Python 3.10+ primeiro." }
        Write-Step "ai: criando venv..."
        & $py -m venv $venvDir
        if ($LASTEXITCODE -ne 0) { throw "criação do venv falhou." }
    } else {
        Write-Step "ai: venv existente"
    }
    Write-Step "ai: pip install -r requirements.txt"
    & $venvPython -m pip install --quiet --disable-pip-version-check -r (Join-Path $AI_DIR "requirements.txt")
    if ($LASTEXITCODE -ne 0) { throw "pip install falhou (exit $LASTEXITCODE)." }
    Write-Ok "ai: dependências instaladas"
}

function Build-Gateway {
    $exe = Join-Path $GW_DIR "api-gateway.exe"
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw "Go não encontrado. Instale o Go 1.26+ para recompilar o gateway."
    }
    Write-Step "gateway: go build -o api-gateway.exe ./cmd"
    $env:GOTOOLCHAIN = "local"
    Push-Location $GW_DIR
    try {
        & go build -o api-gateway.exe ./cmd
        if ($LASTEXITCODE -ne 0) { throw "go build falhou (exit $LASTEXITCODE)." }
    } finally {
        Pop-Location
    }
    Write-Ok "gateway: exe recompilado"
}

# ----------------------------------------------------------------- services ----

function Start-Services {
    if (-not (Test-Path -LiteralPath $LOG_DIR)) { New-Item -ItemType Directory -Path $LOG_DIR | Out-Null }

    Load-EnvFile
    # O gateway aponta para a porta real do ai-service que este script inicia.
    $env:AI_SERVICE_URL = "http://localhost:$AIPort"

    $procs = @()
    $tailJobs = @()

    function Launch([string]$name, [string]$file, [string[]]$argList, [string]$workDir, [string]$tag, [string]$color) {
        $outLog = Join-Path $LOG_DIR "$name.out.log"
        $errLog = Join-Path $LOG_DIR "$name.err.log"
        $p = Start-Process -FilePath $file -ArgumentList $argList -WorkingDirectory $workDir `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
            -PassThru -WindowStyle Hidden
        # cópia dos logs para o console, com prefixo do serviço
        $job = Start-Job -ScriptBlock {
            param($path, $tag, $color)
            while ($true) {
                try {
                    Get-Content -LiteralPath $path -Wait -ErrorAction Stop |
                        ForEach-Object { Write-Host "[$tag] $_" -ForegroundColor $color }
                } catch { break }
            }
        } -ArgumentList $outLog, $tag, $color
        return [pscustomobject]@{ proc = $p; job = $job }
    }

    # guardas: se não foi instalado, não tenta iniciar
    $venvPython = Join-Path $AI_DIR "venv\Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $venvPython)) {
        Write-Fail "python do venv não encontrado em $venvPython"
        Write-Warn "Rode '.\scripts\dev.ps1' (sem --no-install) para instalar as dependências."
        exit 1
    }
    if (-not (Test-Path -LiteralPath (Join-Path $GW_DIR "api-gateway.exe"))) {
        Write-Fail "api-gateway.exe não encontrado em $GW_DIR"
        Write-Warn "Rode '.\scripts\dev.ps1' (sem --no-install) para recompilar o gateway."
        exit 1
    }

    Write-Step "iniciando serviços (1 terminal, logs unificados)..."

    $svcAi = Launch "ai" $venvPython @('-m', 'uvicorn', 'app.main:app', '--reload', '--port', "$AIPort") $AI_DIR "AI" "Cyan"
    $procs += [pscustomobject]@{ name = 'ai'; proc = $svcAi.proc }; $tailJobs += $svcAi.job
    Start-Sleep -Seconds 2

    $svcGw = Launch "gateway" (Join-Path $GW_DIR "api-gateway.exe") @() $GW_DIR "GW" "Yellow"
    $procs += [pscustomobject]@{ name = 'gateway'; proc = $svcGw.proc }; $tailJobs += $svcGw.job
    Start-Sleep -Seconds 1

    $svcWeb = Launch "web" "npm.cmd" @('run', 'dev') $WEB_DIR "WEB" "Green"
    $procs += [pscustomobject]@{ name = 'web'; proc = $svcWeb.proc }; $tailJobs += $svcWeb.job

    # grava PIDs para stop/status
    $pidList = @()
    foreach ($svc in $procs) {
        $pidList += [pscustomobject]@{ name = $svc.name; pid = $svc.proc.Id }
    }
    $pidList | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $PIDS -Encoding UTF8

    # ---------------------------------------------------------------- health --
    Write-Step "verificando health check..."
    $deadlineAi = (Get-Date).AddSeconds(60)
    $deadlineGw = (Get-Date).AddSeconds(60)
    $deadlineWeb = (Get-Date).AddSeconds(180)   # primeiro build do Next pode demorar
    $okAi = $false; $okGw = $false; $okWeb = $false

    while ((Get-Date) -lt $deadlineAi -and -not $okAi) {
        if (Test-Http "http://localhost:$AIPort/health" 2) { $okAi = $true; break }
        Start-Sleep -Seconds 2
    }
    while ((Get-Date) -lt $deadlineGw -and -not $okGw) {
        if (Test-Http "http://localhost:$GWPort/health" 2) { $okGw = $true; break }
        Start-Sleep -Seconds 2
    }
    while ((Get-Date) -lt $deadlineWeb -and -not $okWeb) {
        if (Test-Http "http://localhost:$WebPort" 2) { $okWeb = $true; break }
        Start-Sleep -Seconds 3
    }

    if (-not $okAi) { Write-Fail "ai-service não respondeu em :$AIPort — veja .dev\logs\ai.err.log"; }
    if (-not $okGw) { Write-Fail "gateway não respondeu em :$GWPort — veja .dev\logs\gateway.err.log"; }
    if (-not $okWeb) { Write-Fail "frontend não respondeu em :$WebPort — veja .dev\logs\web.err.log"; }

    if ($okAi -and $okGw -and $okWeb) {
        Write-Title "Pronto! Todos os serviços no ar"
        Write-Host ("  AI Service : http://localhost:$AIPort/health" -ForegroundColor White)
        Write-Host ("  API Gateway: http://localhost:$GWPort/health" -ForegroundColor White)
        Write-Host ("  Frontend   : http://localhost:$WebPort" -ForegroundColor White)
        Write-Host "  Ctrl+C para parar tudo (ou '.\scripts\dev.ps1 stop')" -ForegroundColor DarkGray
    } else {
        Write-Fail "Serviços não ficaram todos verdes. Mantendo o terminal aberto para os logs."
    }

    # mantém o terminal anexado; se algum serviço morrer, avisa e encerra
    try {
        while ($true) {
            Start-Sleep -Seconds 5
            foreach ($svc in $procs) {
                if (-not (Get-Process -Id $svc.proc.Id -ErrorAction SilentlyContinue)) {
                    Write-Fail "Serviço '$($svc.name)' (pid $($svc.proc.Id)) saiu do ar."
                    Write-Warn "Logs: .dev\logs\$($svc.name).err.log"
                    throw "Serviço encerrado prematuramente."
                }
            }
        }
    } finally {
        Write-Step "encerrando serviços..."
        foreach ($svc in $procs) { Kill-Tree $svc.proc.Id }
        foreach ($j in $tailJobs) { Stop-Job $j -ErrorAction SilentlyContinue; Remove-Job $j -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $PIDS) { Remove-Item -LiteralPath $PIDS -Force }
        Write-Ok "todos os serviços foram parados"
    }
}

function Stop-Services {
    Write-Title "Parando serviços"
    $running = Get-RunningPids
    if ($running.Count -eq 0) {
        Write-Warn "Nenhum serviço registrado em .dev\pids.json (talvez iniciado fora do script)."
        return
    }
    foreach ($r in $running) {
        Kill-Tree $r.pid
        Write-Ok "parado: $($r.name) (pid $($r.pid))"
    }
    Remove-Item -LiteralPath $PIDS -Force -ErrorAction SilentlyContinue
}

function Show-Status {
    Write-Title "Status dos serviços"
    $running = Get-RunningPids
    if ($running.Count -eq 0) {
        Write-Warn "Nenhum serviço iniciado pelo dev.ps1 (pids.json vazio/ausente)."
    } else {
        foreach ($r in $running) {
            $alive = Get-Process -Id $r.pid -ErrorAction SilentlyContinue
            if ($alive) { Write-Ok "$($r.name) rodando (pid $($r.pid))" }
            else { Write-Warn "$($r.name) (pid $($r.pid)) não está mais rodando" }
        }
    }
    Write-Host "`nHealth check:" -ForegroundColor Yellow
    if (Test-Http "http://localhost:$AIPort/health" 2) { Write-Ok "ai-service :$AIPort/health" } else { Write-Fail "ai-service :$AIPort/health" }
    if (Test-Http "http://localhost:$GWPort/health" 2) { Write-Ok "gateway    :$GWPort/health" } else { Write-Fail "gateway    :$GWPort/health" }
    if (Test-Http "http://localhost:$WebPort" 2) { Write-Ok "frontend   :$WebPort" } else { Write-Fail "frontend   :$WebPort" }
}

# --------------------------------------------------------------------- main ----

function Invoke-Start {
    Show-ChecksumSummary

    # já está rodando?
    $running = Get-RunningPids
    $alive = @($running | Where-Object { Get-Process -Id $_.pid -ErrorAction SilentlyContinue })
    if ($alive.Count -gt 0) {
        Write-Warn "Serviços já em execução (pids: $($alive.pid -join ', '))."
        Write-Host "Use '.\scripts\dev.ps1 restart' para reiniciar." -ForegroundColor DarkGray
        exit 1
    }

    if (-not $NoInstall) {
        $areas = Get-Areas
        $manifest = Load-Manifest
        $prevWeb = $null; $prevAi = $null; $prevGw = $null
        if ($manifest -and $manifest.areas) {
            if ($manifest.areas.PSObject.Properties['web'])     { $prevWeb = $manifest.areas.web.deps }
            if ($manifest.areas.PSObject.Properties['ai'])      { $prevAi = $manifest.areas.ai.deps }
            if ($manifest.areas.PSObject.Properties['gateway']) { $prevGw = $manifest.areas.gateway.deps }
        }
        $curWeb = Get-AreaHash $areas.web.deps
        $curAi  = Get-AreaHash $areas.ai.deps
        $curGw  = Get-AreaHash $areas.gateway.deps

        if ($Force -or (-not $prevWeb) -or ($prevWeb -ne $curWeb)) {
            Install-Web
        } else {
            Write-Step "web: nenhuma mudança em package.json/lock — pulando npm install"
        }
        if ($Force -or (-not $prevAi) -or ($prevAi -ne $curAi)) {
            Install-AI
        } else {
            Write-Step "ai: nenhuma mudança em requirements.txt — pulando pip install"
        }
        if ($Force -or (-not $prevGw) -or ($prevGw -ne $curGw)) {
            Build-Gateway
        } else {
            Write-Step "gateway: nenhuma mudança no código — usando api-gateway.exe atual"
        }

        # guarda os novos hashes após a instalação
        $newManifest = [pscustomobject]@{
            version   = 1
            updated_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            areas     = [pscustomobject]@{
                web     = [pscustomobject]@{ deps = $curWeb; code = Get-AreaHash $areas.web.code }
                ai      = [pscustomobject]@{ deps = $curAi;  code = Get-AreaHash $areas.ai.code }
                gateway = [pscustomobject]@{ deps = $curGw;  code = Get-AreaHash $areas.gateway.code }
            }
        }
        Save-Manifest $newManifest
    }

    Start-Services
}

# validação básica de ambiente
if (-not (Test-Path -LiteralPath (Join-Path $ROOT "docker-compose.yml"))) {
    Write-Fail "Execute este script da raiz do projeto (onde está o docker-compose.yml)."
    exit 1
}

switch ($Command) {
    "checksum" {
        Show-ChecksumSummary
    }
    "status" {
        Show-Status
    }
    "stop" {
        Stop-Services
    }
    "start" {
        Invoke-Start
    }
    "restart" {
        Stop-Services
        Start-Sleep -Seconds 2
        Invoke-Start
    }
}
