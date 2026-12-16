<#
.SYNOPSIS
  Hesabro-one local dev runner — WITHOUT Docker (lightweight QC mode).
  Runs Django (SQLite + LocMemCache), Vite (main + standalone AI Chat UI), mcp-server, and ai-chat-server side-by-side.

.DESCRIPTION
  - Does NOT touch docker files, .env, or production settings.
  - Backend env is injected in-process only (django-environ keeps OS env
    over .env file), using a SEPARATE sqlite file: db-local.sqlite3
  - Frontend uses Vite dev + HMR; /api /admin /static /media are proxied
    to Django and /api/ai-chat to ai-chat-server.
  - Standalone AI Chat UI runs Vite (--mode ai-chat) on port 8083 with the same proxy.
  - Runs mcp-server (FastMCP Streamable HTTP) bridged to Django REST APIs.
  - Runs ai-chat-gateway (Hono AI Chat Gateway, under mcp-server/) on port 8002 connected to mcp-server.
  - Opens new windows (backend + frontend + chat-ui + mcp + ai-chat) so logs stay visible.

.USAGE
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -ChatGpt    # with Cloudflare HTTPS tunnels
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -Stop       # stop all
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -NoMcp      # skip mcp-server
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -NoAiChat   # skip ai-chat-server
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -NoChatUi   # skip standalone AI Chat UI
  Or just double-click dev-local.bat

.PARAMETER BackendPort
.PARAMETER FrontendPort
.PARAMETER ChatUiPort
.PARAMETER McpPort
.PARAMETER AiChatPort
.PARAMETER SkipInstall
.PARAMETER NoMigrate
.PARAMETER NoMcp
.PARAMETER NoAiChat
.PARAMETER NoChatUi
.PARAMETER ChatGpt
  Starts two Cloudflare Quick Tunnels (backend + mcp-server) and automatically
  injects their HTTPS URLs into Django and mcp-server for ChatGPT testing.
.PARAMETER McpPublicUrl
.PARAMETER OAuthBaseUrl
.PARAMETER Stop
.PARAMETER Lan
  Exposes dev servers on the LAN (0.0.0.0) so a phone on the same
  Wi-Fi/LAN can open the Vite URL. Without -Lan everything stays on
  127.0.0.1 (loopback only, phone cannot reach it).

.USAGE-LAN
  powershell -ExecutionPolicy Bypass -File .\dev-local.ps1 -Lan
  # then on the phone (same Wi-Fi): http://<PC-LAN-IP>:8080
#>
param(
  [int]$BackendPort = 8000,
  [int]$FrontendPort = 8080,
  [int]$ChatUiPort = 8083,
  [int]$McpPort = 8001,
  [int]$AiChatPort = 8002,
  [switch]$SkipInstall,
  [switch]$NoMigrate,
  [switch]$NoMcp,
  [switch]$NoAiChat,
  [switch]$NoChatUi,
  [switch]$ChatGpt,
  [string]$McpPublicUrl,
  [string]$OAuthBaseUrl,
  [switch]$Stop,
  [switch]$Lan,
  [string]$LanIp
)

$ErrorActionPreference = 'Stop'
$Root        = $PSScriptRoot
$BackendDir  = Join-Path $Root 'hesabro-one-backend-django'
$FrontendDir = Join-Path $Root 'hesabro-one-frontend-vue'
$VenvDir     = Join-Path $BackendDir '.venv-local'
$VenvPython  = Join-Path $VenvDir 'Scripts\python.exe'
$McpDir        = Join-Path $BackendDir 'mcp-server'
$McpVenvDir    = Join-Path $McpDir '.venv'
$McpVenvPython = Join-Path $McpVenvDir 'Scripts\python.exe'
$McpUvicorn    = Join-Path $McpVenvDir 'Scripts\uvicorn.exe'
$AiChatDir         = Join-Path $McpDir 'ai-chat-gateway'
$AiChatNodeModules = Join-Path $AiChatDir 'node_modules'
$PidFile     = Join-Path $Root '.dev-local.pids.json'
$LocalDb     = Join-Path $BackendDir 'db-local.sqlite3'

function Write-Step([string]$msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }

function Get-LanIp {
  # 1. Look for active physical network adapter with default gateway (avoids VPN, vEthernet, loopback)
  try {
    $adapter = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
      Where-Object { $_.IPv4DefaultGateway -ne $null -and $_.NetAdapter.Status -eq 'Up' -and $_.InterfaceAlias -notmatch 'vEthernet|Virtual|VPN|Loopback|Windscribe|PPP' } |
      Select-Object -First 1
    if ($adapter -and $adapter.IPv4Address.IPAddress) {
      $candidate = $adapter.IPv4Address.IPAddress | Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' } | Select-Object -First 1
      if ($candidate) { return $candidate }
    }
  } catch { }

  # 2. Instant local adapter detection via UDP routing table
  try {
    $client = [System.Net.Sockets.UdpClient]::new()
    $client.Connect('8.8.8.8', 53)
    $ip = $client.Client.LocalEndPoint.Address.ToString()
    $client.Dispose()
    if ($ip -and $ip -notlike '127.*' -and $ip -notlike '169.254.*' -and $ip -notlike '10.*') {
      return $ip
    }
  } catch { }

  # 3. Fallback to local host entry resolution
  try {
    $ips = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
      Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
      ForEach-Object { $_.IPAddressToString } |
      Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' -and $_ -notlike '192.168.160.*' }
    if ($ips) { return $ips[0] }
  } catch { }

  return '127.0.0.1'
}

function Test-PortAvailable([int]$Port, [string]$Address = '0.0.0.0') {
  try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse($Address), $Port)
    $listener.Start()
    $listener.Stop()
    return $true
  } catch {
    return $false
  }
}

function Get-AvailablePort([int]$PreferredPort, [int[]]$ExcludePorts = @()) {
  $p = $PreferredPort
  while ($p -lt ($PreferredPort + 200)) {
    if (($ExcludePorts -notcontains $p) -and (Test-PortAvailable $p '0.0.0.0') -and (Test-PortAvailable $p '127.0.0.1')) {
      return $p
    }
    $p++
  }
  return $PreferredPort
}

function Stop-ProcessTree([int]$ParentId) {
  if (-not $ParentId -or $ParentId -le 4) { return }
  try {
    $children = Get-CimInstance Win32_Process -Filter "ParentProcessId = $ParentId" -ErrorAction SilentlyContinue
    foreach ($child in $children) {
      Stop-ProcessTree -ParentId ([int]$child.ProcessId)
    }
  } catch {}
  Stop-Process -Id $ParentId -Force -ErrorAction SilentlyContinue
}

# ── Stop mode ──────────────────────────────────────────────
if ($Stop) {
  Write-Step 'Stopping local dev processes...'
  $stopPorts = @()
  if (Test-Path -LiteralPath $PidFile) {
    try {
      $pids = Get-Content -LiteralPath $PidFile -Raw | ConvertFrom-Json
      foreach ($id in @($pids.backend, $pids.frontend, $pids.chatUi, $pids.mcp, $pids.aiChat, $pids.tunnelBackend, $pids.tunnelMcp)) {
        if ($id) {
          Stop-ProcessTree -ParentId ([int]$id)
          Write-Host "  killed PID $id"
        }
      }
      if ($pids.ports) {
        foreach ($p in @($pids.ports.backend, $pids.ports.frontend, $pids.ports.chatUi, $pids.ports.mcp, $pids.ports.aiChat)) {
          if ($p) { $stopPorts += [int]$p }
        }
      }
    } catch { Write-Warning "Could not parse $PidFile : $_" }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
  } else {
    Write-Host '  No .dev-local.pids.json found. Checking ports directly.'
  }
  Get-ChildItem -Path $Root -Filter '.dev-local.tunnel-*.log' -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
  if ($stopPorts.Count -eq 0) {
    $stopPorts = @($BackendPort, $FrontendPort, $ChatUiPort, $McpPort, $AiChatPort)
  }
  # Fallback: kill any remaining LISTENING processes on dev ports using fast netstat
  try {
    $portRegex = (($stopPorts | Select-Object -Unique) | ForEach-Object { ":$_\s" }) -join '|'
    $conns = netstat -ano | Select-String $portRegex | Select-String 'LISTENING'
    $portPids = @()
    foreach ($line in $conns) {
      $parts = ($line.ToString().Trim() -split '\s+')
      if ($parts.Length -ge 5 -and $parts[4] -match '^\d+$') {
        $portPids += [int]$parts[4]
      }
    }
    $portPids | Select-Object -Unique | ForEach-Object {
      if ($_ -and $_ -ne $PID -and $_ -gt 4) {
        Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue
        Write-Host "  killed process on port (PID $_)"
      }
    }
  } catch {}
  Write-Host 'Done.' -ForegroundColor Green
  return
}

# ── Preconditions ──────────────────────────────────────────
Write-Step 'Checking prerequisites'
try { $pyVer = & python --version 2>&1 } catch { throw 'python not found in PATH. Install Python 3.12/3.13.' }
try { $nodeVer = & node --version 2>&1 } catch { throw 'node not found in PATH. Install Node 22+.' }
try { & npm --version 2>&1 | Out-Null } catch { throw 'npm not found in PATH.' }
Write-Host "  $pyVer | node $nodeVer"
if (-not (Test-Path -LiteralPath $BackendDir))  { throw "Backend dir missing: $BackendDir" }
if (-not (Test-Path -LiteralPath $FrontendDir)) { throw "Frontend dir missing: $FrontendDir" }

$HasMcpDir = Test-Path -LiteralPath $McpDir
$RunMcp    = (-not $NoMcp) -and $HasMcpDir
if ((-not $NoMcp) -and (-not $HasMcpDir)) {
  Write-Warning "MCP directory not found at $McpDir — skipping mcp-server."
}

$HasAiChatDir = Test-Path -LiteralPath (Join-Path $AiChatDir 'package.json')
$RunAiChat    = (-not $NoAiChat) -and $HasAiChatDir
if ((-not $NoAiChat) -and (-not $HasAiChatDir)) {
  Write-Warning "AI Chat Gateway directory not found at $AiChatDir — skipping ai-chat-gateway."
}

$ChatUiEntry = Join-Path $FrontendDir 'src\apps\ai-chat\main.ts'
$HasChatUi   = Test-Path -LiteralPath $ChatUiEntry
$RunChatUi   = (-not $NoChatUi) -and $HasChatUi
if ((-not $NoChatUi) -and (-not $HasChatUi)) {
  Write-Warning "Standalone AI Chat UI entry not found at $ChatUiEntry — skipping chat-ui."
}

# ── Local-only env (process scope, .env file untouched) ────
# NOTE: django-environ gives OS env priority over the .env file,
# so these override the docker-oriented .env (db/redis hosts).
# -Lan mode: bind 0.0.0.0 + allow the PC's LAN IP in
# ALLOWED_HOSTS / CORS / CSRF so the phone's browser is accepted.
# Phone -> Vite (LAN IP:FrontendPort) -> proxy -> Django (127.0.0.1:BackendPort)
# works because the proxy hop runs on this PC; the frontend client itself
# uses relative /api URLs (window.location.origin), so no frontend code change
# is needed.
$origFrontendPort = $FrontendPort
$FrontendPort = Get-AvailablePort $FrontendPort
if ($FrontendPort -ne $origFrontendPort) {
  Write-Warning "Frontend port $origFrontendPort is unavailable (EACCES/in-use). Auto-switched to port $FrontendPort."
}

$origBackendPort = $BackendPort
$BackendPort = Get-AvailablePort $BackendPort -ExcludePorts @($FrontendPort)
if ($BackendPort -ne $origBackendPort) {
  Write-Warning "Backend port $origBackendPort is unavailable (EACCES/in-use). Auto-switched to port $BackendPort."
}

if ($RunMcp) {
  $origMcpPort = $McpPort
  $McpPort = Get-AvailablePort $McpPort -ExcludePorts @($FrontendPort, $BackendPort)
  if ($McpPort -ne $origMcpPort) {
    Write-Warning "MCP port $origMcpPort is unavailable (EACCES/in-use). Auto-switched to port $McpPort."
  }
}

if ($RunAiChat) {
  $origAiChatPort = $AiChatPort
  $AiChatPort = Get-AvailablePort $AiChatPort -ExcludePorts @($FrontendPort, $BackendPort, $McpPort)
  if ($AiChatPort -ne $origAiChatPort) {
    Write-Warning "AI Chat Gateway port $origAiChatPort is unavailable (EACCES/in-use). Auto-switched to port $AiChatPort."
  }
}

if ($RunChatUi) {
  $origChatUiPort = $ChatUiPort
  $ChatUiPort = Get-AvailablePort $ChatUiPort -ExcludePorts @($FrontendPort, $BackendPort, $McpPort, $AiChatPort)
  if ($ChatUiPort -ne $origChatUiPort) {
    Write-Warning "Standalone AI Chat UI port $origChatUiPort is unavailable (EACCES/in-use). Auto-switched to port $ChatUiPort."
  }
}

$tunnelBackendProc = $null
$tunnelMcpProc     = $null
if ($ChatGpt) {
  if ($NoMcp) {
    throw '-ChatGpt requires mcp-server and cannot be combined with -NoMcp.'
  }
  if (-not $HasMcpDir) {
    throw "-ChatGpt requires mcp-server directory at $McpDir."
  }

  $cloudflaredExe = $null
  $cfCmd = Get-Command cloudflared -ErrorAction SilentlyContinue
  if ($cfCmd) {
    $cloudflaredExe = $cfCmd.Source
  } else {
    $cfCandidates = @(
      (Join-Path $Root '.tools\cloudflared.exe'),
      (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\cloudflared.exe'),
      'C:\Program Files (x86)\cloudflared\cloudflared.exe',
      'C:\Program Files\cloudflared\cloudflared.exe'
    )
    foreach ($cand in $cfCandidates) {
      if ($cand -and (Test-Path -LiteralPath $cand)) {
        $cloudflaredExe = $cand
        break
      }
    }
  }
  if (-not $cloudflaredExe) {
    throw 'cloudflared not found. Install it with: winget install --id Cloudflare.cloudflared -e'
  }

  Write-Step 'Starting Cloudflare Quick Tunnels (-ChatGpt)'
  $tunnelBackendLog = Join-Path $Root '.dev-local.tunnel-backend.log'
  $tunnelMcpLog     = Join-Path $Root '.dev-local.tunnel-mcp.log'
  Remove-Item -LiteralPath $tunnelBackendLog -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $tunnelMcpLog -Force -ErrorAction SilentlyContinue

  function Start-CloudflareQuickTunnel {
    param(
      [string]$Exe,
      [int]$TargetPort,
      [string]$LogFile,
      [string]$Label
    )
    $pattern = 'https://[a-z0-9-]+\.trycloudflare\.com'
    $maxAttempts = 4
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
      Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
      $proc = Start-Process -FilePath $Exe -ArgumentList @(
        'tunnel', '--no-autoupdate', '--edge-ip-version', '4', '--protocol', 'http2',
        '--url', "http://127.0.0.1:$TargetPort",
        '--logfile', $LogFile
      ) -PassThru -WindowStyle Hidden

      for ($i = 0; $i -lt 20; $i++) {
        if (Test-Path -LiteralPath $LogFile) {
          $raw = Get-Content -LiteralPath $LogFile -Raw -ErrorAction SilentlyContinue
          if ($raw) {
            $m = [regex]::Match($raw, $pattern)
            if ($m.Success) {
              return [pscustomobject]@{ Proc = $proc; Url = $m.Value }
            }
          }
        }
        Start-Sleep -Seconds 1
      }

      if ($attempt -lt $maxAttempts) {
        Write-Host "  $Label tunnel timed out on attempt $attempt/$maxAttempts, retrying..." -ForegroundColor DarkYellow
        Stop-ProcessTree -ParentId $proc.Id
        Start-Sleep -Seconds 4
      } else {
        $tail = if (Test-Path -LiteralPath $LogFile) { (Get-Content -LiteralPath $LogFile -Tail 15) -join "`n" } else { '(no tunnel log)' }
        Stop-ProcessTree -ParentId $proc.Id
        throw "Failed to obtain $Label Cloudflare Quick Tunnel URL after $maxAttempts attempts.`n$Label tunnel log:`n$tail"
      }
    }
  }

  $backendTunnelRes = Start-CloudflareQuickTunnel -Exe $cloudflaredExe -TargetPort $BackendPort -LogFile $tunnelBackendLog -Label 'Backend'
  $tunnelBackendProc = $backendTunnelRes.Proc
  $backendTunnelUrl  = $backendTunnelRes.Url

  Start-Sleep -Seconds 5

  try {
    $mcpTunnelRes = Start-CloudflareQuickTunnel -Exe $cloudflaredExe -TargetPort $McpPort -LogFile $tunnelMcpLog -Label 'MCP'
    $tunnelMcpProc = $mcpTunnelRes.Proc
    $mcpTunnelUrl  = $mcpTunnelRes.Url
  } catch {
    Stop-ProcessTree -ParentId $tunnelBackendProc.Id
    throw
  }

  $OAuthBaseUrl = $backendTunnelUrl
  $McpPublicUrl = $mcpTunnelUrl
  Write-Host "  Backend Tunnel : $OAuthBaseUrl" -ForegroundColor Yellow
  Write-Host "  MCP Tunnel     : $McpPublicUrl" -ForegroundColor Yellow
}

$BindHost = '127.0.0.1'
if ($Lan -or $LanIp) {
  $Lan = $true
  if (-not $LanIp) {
    $LanIp = Get-LanIp
  }
  if (-not $LanIp) { throw 'Could not detect LAN IP. Connect to Wi-Fi/LAN and retry (or pass -LanIp manually).' }
  $BindHost = '0.0.0.0'
}

if ($McpPublicUrl) { $McpPublicUrl = $McpPublicUrl.Trim().TrimEnd('/') }
if ($OAuthBaseUrl) { $OAuthBaseUrl = $OAuthBaseUrl.Trim().TrimEnd('/') }

$allowedHosts = @('localhost', '127.0.0.1')
if ($Lan) { $allowedHosts += @($LanIp, '*') }

$corsOrigins = @(
  "http://127.0.0.1:$FrontendPort",
  "http://localhost:$FrontendPort",
  "https://localhost",
  "http://localhost",
  "capacitor://localhost"
)
if ($RunChatUi) {
  $corsOrigins += @(
    "http://127.0.0.1:$ChatUiPort",
    "http://localhost:$ChatUiPort"
  )
}
if ($Lan) {
  $corsOrigins += "http://${LanIp}:$FrontendPort"
  if ($RunChatUi) { $corsOrigins += "http://${LanIp}:$ChatUiPort" }
}

$csrfOrigins = @(
  "http://127.0.0.1:$FrontendPort",
  "http://localhost:$FrontendPort",
  "http://127.0.0.1:$BackendPort",
  "http://localhost:$BackendPort",
  "https://localhost",
  "http://localhost",
  "capacitor://localhost"
)
if ($RunChatUi) {
  $csrfOrigins += @(
    "http://127.0.0.1:$ChatUiPort",
    "http://localhost:$ChatUiPort"
  )
}
if ($Lan) {
  $csrfOrigins += @(
    "http://${LanIp}:$FrontendPort",
    "http://${LanIp}:$BackendPort"
  )
  if ($RunChatUi) { $csrfOrigins += "http://${LanIp}:$ChatUiPort" }
}

foreach ($tunnelUrl in @($McpPublicUrl, $OAuthBaseUrl)) {
  if ($tunnelUrl) {
    try {
      $parsed = [System.Uri]$tunnelUrl
      if ($parsed.Host) {
        $allowedHosts += $parsed.Host
        $origin = $parsed.GetLeftPart([System.UriPartial]::Authority)
        $corsOrigins += $origin
        $csrfOrigins += $origin
      }
    } catch {
      Write-Warning "Could not parse URL '$tunnelUrl': $_"
    }
  }
}

$allowedHosts = $allowedHosts | Select-Object -Unique
$corsOrigins  = $corsOrigins  | Select-Object -Unique
$csrfOrigins  = $csrfOrigins  | Select-Object -Unique

$env:SECRET_KEY             = if ($env:SECRET_KEY) { $env:SECRET_KEY } else { 'django-insecure-local-qc-only-secret-key-hesabro-one-32bytes-min' }
$env:DEBUG                  = 'True'
$env:DATABASE_URL           = "sqlite:///$($LocalDb -replace '\\','/')"
$env:USE_LOCAL_CACHE        = 'True'
$env:REDIS_URL              = 'dummy://'
$env:ALLOWED_HOSTS          = ($allowedHosts -join ',')
$env:CORS_ALLOWED_ORIGINS   = ($corsOrigins -join ',')
$env:CORS_ALLOW_ALL_ORIGINS = 'True'
$env:CSRF_TRUSTED_ORIGINS   = ($csrfOrigins -join ',')
$env:BACKEND_URL            = "http://127.0.0.1:$BackendPort"
$env:AI_CHAT_GATEWAY_URL    = "http://127.0.0.1:$AiChatPort"
# Untracked local settings shim (local_qc_settings.py); manage.py honors it
# via setdefault, so no tracked file is modified.
$env:DJANGO_SETTINGS_MODULE = 'local_qc_settings'
$env:ACCESS_TOKEN_LIFETIME  = if ($env:ACCESS_TOKEN_LIFETIME)  { $env:ACCESS_TOKEN_LIFETIME } else { '15' }
$env:REFRESH_TOKEN_LIFETIME = if ($env:REFRESH_TOKEN_LIFETIME) { $env:REFRESH_TOKEN_LIFETIME } else { '7' }

Write-Host "  DB      : $env:DATABASE_URL"
Write-Host "  Cache   : LocMem (USE_LOCAL_CACHE=1, no Redis needed)"
Write-Host "  Bind    : $BindHost $(if ($Lan) { "(LAN mode, IP=$LanIp)" } else { '(loopback only)' })"
Write-Host "  Backend : http://127.0.0.1:$BackendPort"
Write-Host "  Frontend: http://127.0.0.1:$FrontendPort (HMR)"
if ($RunMcp) {
  Write-Host "  MCP     : http://127.0.0.1:$McpPort/mcp"
}
if ($RunAiChat) {
  Write-Host "  AI Chat : http://127.0.0.1:$AiChatPort/health"
}
if ($Lan) {
  Write-Host "  Phone   : http://${LanIp}:$FrontendPort  (same Wi-Fi, phone browser)" -ForegroundColor Yellow
}

# ── Backend venv + deps ────────────────────────────────────
if (-not (Test-Path -LiteralPath $VenvPython)) {
  Write-Step "Creating venv at $VenvDir"
  & python -m venv $VenvDir
} else { Write-Step 'Venv exists, reusing' }

if (-not $SkipInstall) {
  $reqFile   = Join-Path $BackendDir 'requirements.txt'
  $stampFile = Join-Path $VenvDir '.req.sha256'
  $reqHash   = (Get-FileHash -LiteralPath $reqFile -Algorithm SHA256).Hash
  $oldHash   = if (Test-Path -LiteralPath $stampFile) { (Get-Content -LiteralPath $stampFile -Raw).Trim() } else { '' }

  $needsInstall = ($reqHash -ne $oldHash)
  if (-not $needsInstall) {
    try {
      $null = & $VenvPython -c "import django, django_cryptography, pika, oauth2_provider" 2>&1
      if ($LASTEXITCODE -ne 0) { $needsInstall = $true }
    } catch { $needsInstall = $true }
  }

  if ($needsInstall) {
    Write-Step 'Installing backend requirements (venv)'
    & $VenvPython -m pip install -r $reqFile
    if ($LASTEXITCODE -eq 0) {
      $reqHash | Set-Content -LiteralPath $stampFile -Encoding ascii -NoNewline
    }
  } else {
    Write-Host '  Backend dependencies already satisfied in venv.'
  }
} else { Write-Step 'Skipping pip install (-SkipInstall)' }

if (-not $NoMigrate) {
  Write-Step 'Running migrations (local sqlite)'
  $dbExisted = Test-Path -LiteralPath $LocalDb
  Push-Location $BackendDir
  try {
    & $VenvPython 'manage.py' migrate --noinput
    if ($LASTEXITCODE -ne 0) { throw "Database migrations failed with exit code $LASTEXITCODE" }
    Write-Step 'Setting up ChatGPT OAuth Application (setup_chatgpt_oauth_app)'
    & $VenvPython 'manage.py' setup_chatgpt_oauth_app
    if ($LASTEXITCODE -ne 0) { throw "setup_chatgpt_oauth_app failed with exit code $LASTEXITCODE" }
    if (-not $dbExisted) {
      Write-Step 'Loading geo data via local helper'
      try { & $VenvPython (Join-Path $Root 'load-geo-local.py') }
      catch { Write-Warning "geo load skipped/failed: $_" }
    }
  } finally {
    Pop-Location
  }
} else { Write-Step 'Skipping migrations (-NoMigrate)' }

# ── MCP venv + deps ────────────────────────────────────────
if ($RunMcp) {
  if (-not (Test-Path -LiteralPath $McpVenvPython)) {
    Write-Step "Creating MCP venv at $McpVenvDir"
    & python -m venv $McpVenvDir
  } else { Write-Step 'MCP venv exists, reusing' }

  if (-not $SkipInstall) {
    $mcpReqFile   = Join-Path $McpDir 'requirements.txt'
    $mcpStampFile = Join-Path $McpVenvDir '.req.sha256'
    $mcpReqHash   = (Get-FileHash -LiteralPath $mcpReqFile -Algorithm SHA256).Hash
    $mcpOldHash   = if (Test-Path -LiteralPath $mcpStampFile) { (Get-Content -LiteralPath $mcpStampFile -Raw).Trim() } else { '' }

    $mcpNeedsReqInstall = ($mcpReqHash -ne $mcpOldHash)
    $mcpNeedsEditable   = $false
    if (-not $mcpNeedsReqInstall) {
      try {
        $null = & $McpVenvPython -c "import fastmcp, httpx, uvicorn, hesabro_mcp" 2>&1
        if ($LASTEXITCODE -ne 0) {
          $null = & $McpVenvPython -c "import fastmcp, httpx, uvicorn" 2>&1
          if ($LASTEXITCODE -ne 0) {
            $mcpNeedsReqInstall = $true
          }
          $mcpNeedsEditable = $true
        }
      } catch {
        $mcpNeedsReqInstall = $true
        $mcpNeedsEditable   = $true
      }
    }

    if ($mcpNeedsReqInstall) {
      Write-Step 'Installing mcp-server requirements (venv)'
      & $McpVenvPython -m pip install -r $mcpReqFile
      if ($LASTEXITCODE -eq 0) {
        $mcpReqHash | Set-Content -LiteralPath $mcpStampFile -Encoding ascii -NoNewline
      }
      $mcpNeedsEditable = $true
    }

    if (-not $mcpNeedsEditable) {
      try {
        $null = & $McpVenvPython -c "import hesabro_mcp" 2>&1
        if ($LASTEXITCODE -ne 0) { $mcpNeedsEditable = $true }
      } catch { $mcpNeedsEditable = $true }
    }

    if ($mcpNeedsEditable) {
      Write-Step 'Installing hesabro_mcp editable package (--no-deps)'
      Push-Location $McpDir
      try {
        & $McpVenvPython -m pip install -e . --no-deps
      } finally {
        Pop-Location
      }
    }

    if (-not $mcpNeedsReqInstall -and -not $mcpNeedsEditable) {
      Write-Host '  MCP dependencies already satisfied in venv.'
    }
  } else { Write-Step 'Skipping MCP pip install (-SkipInstall)' }

  if (-not (Test-Path -LiteralPath $McpUvicorn)) {
    throw "uvicorn not found in MCP venv: $McpUvicorn"
  }
}

# ── Frontend deps ──────────────────────────────────────────
if (-not (Test-Path -LiteralPath (Join-Path $FrontendDir 'node_modules'))) {
  Write-Step 'Installing frontend deps (npm ci)'
  & npm --prefix $FrontendDir ci
} else { Write-Step 'Frontend node_modules exists, skipping install' }

# ── AI Chat Gateway deps ───────────────────────────────────
if ($RunAiChat) {
  if ((-not $SkipInstall) -and (-not (Test-Path -LiteralPath $AiChatNodeModules))) {
    Write-Step 'Installing ai-chat-gateway deps (npm install)'
    & npm --prefix $AiChatDir install
    if ($LASTEXITCODE -ne 0) { throw "ai-chat-gateway npm install failed with exit code $LASTEXITCODE" }
  } else {
    Write-Step 'ai-chat-gateway node_modules exists, skipping install'
  }
}

# ── Launch in new windows ──────────────────────────────────
# NOTE: child windows inherit this process's $env: (set above), so no inline
# env assignments are needed. We write tiny launcher files and run them with
# -File (robust) instead of -Command strings (fragile quoting), and invoke
# the Vite binary directly with node — `npm run dev -- --host/--port` does
# NOT forward --flags to vite when called from PowerShell (verified).
$launchSummary = @('backend', 'frontend')
if ($RunChatUi) { $launchSummary += 'chat-ui' }
if ($RunMcp)    { $launchSummary += 'mcp-server' }
if ($RunAiChat) { $launchSummary += 'ai-chat-gateway' }
Write-Step ("Starting " + ($launchSummary -join ' + ') + " (new windows)")

function New-Launcher([string]$Path, [string[]]$Lines) {
  ($Lines -join "`r`n" + "`r`n") | Set-Content -LiteralPath $Path -Encoding utf8
}
function Quote-PS([string]$s) { "'" + ($s -replace "'", "''") + "'" }

$nodeExe  = (Get-Command node -ErrorAction Stop).Source
$viteBin  = Join-Path $FrontendDir 'node_modules\vite\bin\vite.js'
if (-not (Test-Path -LiteralPath $viteBin)) { throw "Vite binary not found: $viteBin (run npm ci first)" }

$backendLauncher  = Join-Path $Root '.dev-local.backend.ps1'
$frontendLauncher = Join-Path $Root '.dev-local.frontend.ps1'
$chatUiLauncher   = Join-Path $Root '.dev-local.chatui.ps1'
$mcpLauncher      = Join-Path $Root '.dev-local.mcp.ps1'
$aiChatLauncher   = Join-Path $Root '.dev-local.aichat.ps1'

$EffectiveMcpPublicUrl = if ($McpPublicUrl) {
  $McpPublicUrl
} elseif ($Lan) {
  "http://${LanIp}:$McpPort"
} else {
  "http://127.0.0.1:$McpPort"
}

$EffectiveOAuthBaseUrl = if ($OAuthBaseUrl) {
  $OAuthBaseUrl
} elseif ($Lan) {
  "http://${LanIp}:$BackendPort"
} else {
  "http://127.0.0.1:$BackendPort"
}

New-Launcher $backendLauncher @(
  '# Auto-generated by dev-local.ps1 — do not edit.'
  "`$env:DJANGO_SETTINGS_MODULE = 'local_qc_settings'"
  "`$env:SECRET_KEY = $(Quote-PS $env:SECRET_KEY)"
  "`$env:DEBUG = 'True'"
  "`$env:DATABASE_URL = $(Quote-PS $env:DATABASE_URL)"
  "`$env:USE_LOCAL_CACHE = 'True'"
  "`$env:REDIS_URL = 'dummy://'"
  "`$env:ALLOWED_HOSTS = $(Quote-PS $env:ALLOWED_HOSTS)"
  "`$env:CORS_ALLOWED_ORIGINS = $(Quote-PS $env:CORS_ALLOWED_ORIGINS)"
  "`$env:CSRF_TRUSTED_ORIGINS = $(Quote-PS $env:CSRF_TRUSTED_ORIGINS)"
  "`$env:BACKEND_URL = $(Quote-PS $env:BACKEND_URL)"
  "`$env:MCP_SERVER_PUBLIC_URL = $(Quote-PS $EffectiveMcpPublicUrl)"
  "Set-Location -LiteralPath $(Quote-PS $BackendDir)"
  "& $(Quote-PS $VenvPython) 'manage.py' runserver ${BindHost}:$BackendPort --noreload --skip-checks"
)
New-Launcher $frontendLauncher @(
  '# Auto-generated by dev-local.ps1 — do not edit.'
  "`$env:BACKEND_URL = $(Quote-PS $env:BACKEND_URL)"
  "`$env:AI_CHAT_GATEWAY_URL = $(Quote-PS $env:AI_CHAT_GATEWAY_URL)"
  "Set-Location -LiteralPath $(Quote-PS $FrontendDir)"
  # Untracked wrapper config (vite.dev-local.config.ts) adds the /api proxy;
  # the project's own vite.config.ts stays untouched.
  # NOTE: --host 0.0.0.0 in -Lan mode lets the phone reach Vite; the /api
  # proxy hop still targets 127.0.0.1:BackendPort on this PC, and the frontend
  # uses relative /api URLs so no code change is needed for LAN.
  "& $(Quote-PS $nodeExe) $(Quote-PS $viteBin) --config $(Quote-PS (Join-Path $FrontendDir 'vite.dev-local.config.ts')) --host $BindHost --port $FrontendPort"
)

if ($RunChatUi) {
  $effectiveMainAppUrl = if ($Lan) { "http://${LanIp}:$FrontendPort" } else { "http://127.0.0.1:$FrontendPort" }
  New-Launcher $chatUiLauncher @(
    '# Auto-generated by dev-local.ps1 — do not edit.'
    "`$env:BACKEND_URL = $(Quote-PS $env:BACKEND_URL)"
    "`$env:AI_CHAT_GATEWAY_URL = $(Quote-PS $env:AI_CHAT_GATEWAY_URL)"
    "`$env:VITE_MAIN_APP_URL = $(Quote-PS $effectiveMainAppUrl)"
    "Set-Location -LiteralPath $(Quote-PS $FrontendDir)"
    "& $(Quote-PS $nodeExe) $(Quote-PS $viteBin) --config $(Quote-PS (Join-Path $FrontendDir 'vite.dev-local.config.ts')) --mode ai-chat --host $BindHost --port $ChatUiPort"
  )
}

if ($RunMcp) {
  $mcpSrcDir = Join-Path $McpDir 'src'
  New-Launcher $mcpLauncher @(
    '# Auto-generated by dev-local.ps1 — do not edit.'
    "`$env:DJANGO_API_BASE_URL = $(Quote-PS "http://127.0.0.1:$BackendPort")"
    "`$env:MCP_SERVER_PUBLIC_URL = $(Quote-PS $EffectiveMcpPublicUrl)"
    "`$env:OAUTH_AUTHORIZATION_SERVER_URL = $(Quote-PS $EffectiveOAuthBaseUrl)"
    "`$env:MCP_PORT = $(Quote-PS "$McpPort")"
    "`$env:PYTHONPATH = $(Quote-PS $mcpSrcDir)"
    "Set-Location -LiteralPath $(Quote-PS $McpDir)"
    "& $(Quote-PS $McpUvicorn) 'hesabro_mcp.server:app' --host $BindHost --port $McpPort"
  )
}

if ($RunAiChat) {
  $tsxBin = Join-Path $AiChatNodeModules 'tsx\dist\cli.mjs'
  if (-not (Test-Path -LiteralPath $tsxBin)) {
    throw "tsx CLI not found in ai-chat-gateway: $tsxBin (run npm --prefix `"$AiChatDir`" install first)"
  }
  $mcpPluginDir = Join-Path $McpDir 'plugin'
  $aiChatDbPath = Join-Path $AiChatDir 'data\ai-chat.sqlite'
  New-Launcher $aiChatLauncher @(
    '# Auto-generated by dev-local.ps1 — do not edit.'
    "`$env:CHAT_GATEWAY_HOST = '127.0.0.1'"
    "`$env:CHAT_GATEWAY_PORT = $(Quote-PS "$AiChatPort")"
    "`$env:BACKEND_URL = $(Quote-PS "http://127.0.0.1:$BackendPort")"
    "`$env:MCP_SERVER_URL = $(Quote-PS "http://127.0.0.1:$McpPort/mcp")"
    "`$env:MCP_PLUGIN_DIR = $(Quote-PS $mcpPluginDir)"
    "`$env:AI_CHAT_DB_PATH = $(Quote-PS $aiChatDbPath)"
    "Set-Location -LiteralPath $(Quote-PS $AiChatDir)"
    "& $(Quote-PS $nodeExe) $(Quote-PS $tsxBin) 'src/server.ts'"
  )
}

# Single-string ArgumentList with explicit quoting and ExecutionPolicy Bypass.
$backendProc  = Start-Process powershell -ArgumentList "-NoExit -ExecutionPolicy Bypass -File `"$backendLauncher`"" -PassThru -WindowStyle Normal
$frontendProc = Start-Process powershell -ArgumentList "-NoExit -ExecutionPolicy Bypass -File `"$frontendLauncher`"" -PassThru -WindowStyle Normal
$pidRecord = @{
  backend  = $backendProc.Id
  frontend = $frontendProc.Id
  ports    = @{
    backend  = $BackendPort
    frontend = $FrontendPort
  }
}
if ($RunChatUi) {
  $chatUiProc = Start-Process powershell -ArgumentList "-NoExit -ExecutionPolicy Bypass -File `"$chatUiLauncher`"" -PassThru -WindowStyle Normal
  $pidRecord['chatUi'] = $chatUiProc.Id
  $pidRecord['ports']['chatUi'] = $ChatUiPort
}
if ($RunMcp) {
  $mcpProc = Start-Process powershell -ArgumentList "-NoExit -ExecutionPolicy Bypass -File `"$mcpLauncher`"" -PassThru -WindowStyle Normal
  $pidRecord['mcp'] = $mcpProc.Id
  $pidRecord['ports']['mcp'] = $McpPort
}
if ($RunAiChat) {
  $aiChatProc = Start-Process powershell -ArgumentList "-NoExit -ExecutionPolicy Bypass -File `"$aiChatLauncher`"" -PassThru -WindowStyle Normal
  $pidRecord['aiChat'] = $aiChatProc.Id
  $pidRecord['ports']['aiChat'] = $AiChatPort
}
if ($tunnelBackendProc) {
  $pidRecord['tunnelBackend'] = $tunnelBackendProc.Id
}
if ($tunnelMcpProc) {
  $pidRecord['tunnelMcp'] = $tunnelMcpProc.Id
}

$pidRecord | ConvertTo-Json | Set-Content -LiteralPath $PidFile -Encoding utf8
Write-Host "  backend window PID : $($backendProc.Id)"
Write-Host "  frontend window PID: $($frontendProc.Id)"
if ($RunChatUi) {
  Write-Host "  chatUi window PID  : $($chatUiProc.Id)"
}
if ($RunMcp) {
  Write-Host "  mcp window PID     : $($mcpProc.Id)"
}
if ($RunAiChat) {
  Write-Host "  aiChat window PID  : $($aiChatProc.Id)"
}
Write-Host "  PIDs saved to .dev-local.pids.json (use -Stop to kill)"

# ── Health check backend ───────────────────────────────────
Write-Step "Waiting for backend on 127.0.0.1:$BackendPort (max ~60s)"
$ok = $false
for ($i = 0; $i -lt 30; $i++) {
  try {
    $r = Invoke-WebRequest -Uri "http://127.0.0.1:$BackendPort/admin/login/?" -UseBasicParsing -TimeoutSec 3
    if ($r.StatusCode -in 200,302) { $ok = $true; break }
  } catch { Start-Sleep -Seconds 2 }
}
if ($ok) {
  Write-Host '  Backend is UP.' -ForegroundColor Green
  try {
    $oauthMetaRes = Invoke-WebRequest -Uri "http://127.0.0.1:$BackendPort/.well-known/oauth-authorization-server" -UseBasicParsing -TimeoutSec 3
    if ($oauthMetaRes.StatusCode -eq 200) {
      Write-Host '  OAuth Authorization Server metadata (/.well-known/oauth-authorization-server) -> 200 OK.' -ForegroundColor Green
    } else {
      Write-Warning "OAuth metadata returned status $($oauthMetaRes.StatusCode)"
    }
  } catch {
    Write-Warning "OAuth metadata check failed: $_"
  }
} else {
  Write-Warning 'Backend did not answer yet — check the backend window log.'
}

# ── Health check mcp-server ────────────────────────────────
if ($RunMcp) {
  Write-Step "Waiting for mcp-server on 127.0.0.1:$McpPort (max ~30s)"
  $mcpOk = $false
  for ($i = 0; $i -lt 15; $i++) {
    try {
      $mr = Invoke-WebRequest -Uri "http://127.0.0.1:$McpPort/health" -UseBasicParsing -TimeoutSec 3
      if ($mr.StatusCode -eq 200) { $mcpOk = $true; break }
    } catch { Start-Sleep -Seconds 2 }
  }
  if ($mcpOk) {
    Write-Host '  MCP Server (/health) is UP.' -ForegroundColor Green
    try {
      $prmRes = Invoke-WebRequest -Uri "http://127.0.0.1:$McpPort/.well-known/oauth-protected-resource" -UseBasicParsing -TimeoutSec 3
      if ($prmRes.StatusCode -eq 200) {
        Write-Host '  MCP Protected Resource metadata (/.well-known/oauth-protected-resource) -> 200 OK.' -ForegroundColor Green
      } else {
        Write-Warning "MCP Protected Resource metadata returned status $($prmRes.StatusCode)"
      }
    } catch {
      Write-Warning "MCP Protected Resource metadata check failed: $_"
    }
  } else {
    Write-Warning 'MCP Server did not answer yet — check the mcp window log.'
  }
}

# ── Health check ai-chat-gateway ───────────────────────────
if ($RunAiChat) {
  Write-Step "Waiting for ai-chat-gateway on 127.0.0.1:$AiChatPort (max ~30s)"
  $aiChatOk = $false
  for ($i = 0; $i -lt 15; $i++) {
    try {
      $ar = Invoke-WebRequest -Uri "http://127.0.0.1:$AiChatPort/health" -UseBasicParsing -TimeoutSec 3
      if ($ar.StatusCode -eq 200) { $aiChatOk = $true; break }
    } catch { Start-Sleep -Seconds 2 }
  }
  if ($aiChatOk) {
    Write-Host '  AI Chat Gateway (/health) is UP.' -ForegroundColor Green
  } else {
    Write-Warning 'AI Chat Gateway did not answer yet — check the aichat window log.'
  }
}

if ($ChatGpt) {
  Write-Step 'Verifying public HTTPS Cloudflare Tunnel metadata'
  $httpsAuthOk = $false
  $httpsMcpOk  = $false
  for ($i = 0; $i -lt 10; $i++) {
    if (-not $httpsAuthOk) {
      try {
        $authMeta = Invoke-RestMethod -Uri "$EffectiveOAuthBaseUrl/.well-known/oauth-authorization-server" -TimeoutSec 5
        if ($authMeta.issuer -like 'https://*' -and $authMeta.authorization_endpoint -like 'https://*' -and $authMeta.token_endpoint -like 'https://*') {
          $httpsAuthOk = $true
        }
      } catch {}
    }
    if (-not $httpsMcpOk) {
      try {
        $prmMeta = Invoke-RestMethod -Uri "$EffectiveMcpPublicUrl/.well-known/oauth-protected-resource" -TimeoutSec 5
        if ($prmMeta.resource -like 'https://*' -and $prmMeta.authorization_servers[0] -like 'https://*') {
          $httpsMcpOk = $true
        }
      } catch {}
    }
    if ($httpsAuthOk -and $httpsMcpOk) { break }
    Start-Sleep -Seconds 2
  }
  if ($httpsAuthOk) {
    Write-Host "  Public OAuth metadata ($EffectiveOAuthBaseUrl/.well-known/oauth-authorization-server) -> 200 HTTPS OK." -ForegroundColor Green
  } else {
    Write-Warning "Public OAuth metadata check did not return https:// endpoints yet ($EffectiveOAuthBaseUrl/.well-known/oauth-authorization-server)."
  }
  if ($httpsMcpOk) {
    Write-Host "  Public MCP metadata ($EffectiveMcpPublicUrl/.well-known/oauth-protected-resource) -> 200 HTTPS OK." -ForegroundColor Green
  } else {
    Write-Warning "Public MCP metadata check did not return https:// endpoints yet ($EffectiveMcpPublicUrl/.well-known/oauth-protected-resource)."
  }
}

Write-Host ''
Write-Host '══════════════════════════════════════════════' -ForegroundColor Green
Write-Host "  Frontend (HMR) : http://127.0.0.1:$FrontendPort" -ForegroundColor Green
if ($RunChatUi) {
  Write-Host "  AI Chat UI     : http://127.0.0.1:$ChatUiPort" -ForegroundColor Green
}
Write-Host "  Backend API    : http://127.0.0.1:$BackendPort/api/" -ForegroundColor Green
Write-Host "  Django admin   : http://127.0.0.1:$BackendPort/admin/" -ForegroundColor Green
Write-Host "  OAuth Metadata : http://127.0.0.1:$BackendPort/.well-known/oauth-authorization-server" -ForegroundColor Green
if ($RunMcp) {
  Write-Host "  MCP Endpoint   : http://127.0.0.1:$McpPort/mcp" -ForegroundColor Green
  Write-Host "  MCP Health     : http://127.0.0.1:$McpPort/health" -ForegroundColor Green
}
if ($RunAiChat) {
  Write-Host "  AI Chat Gateway: http://127.0.0.1:$AiChatPort/health" -ForegroundColor Green
}
if ($ChatGpt) {
  Write-Host ''
  Write-Host '  ┌──────────────────────────────────────────────────────────┐' -ForegroundColor Yellow
  Write-Host '  │  ChatGPT Developer Mode / Connector Ready (Cloudflare)   │' -ForegroundColor Yellow
  Write-Host "  │  ChatGPT MCP URL : $EffectiveMcpPublicUrl/mcp" -ForegroundColor Yellow
  Write-Host "  │  OAuth Server    : $EffectiveOAuthBaseUrl" -ForegroundColor Yellow
  Write-Host '  └──────────────────────────────────────────────────────────┘' -ForegroundColor Yellow
} elseif ($McpPublicUrl -or $OAuthBaseUrl) {
  if ($RunMcp) {
    Write-Host "  ChatGPT MCP URL: $EffectiveMcpPublicUrl/mcp" -ForegroundColor Yellow
  }
  if ($OAuthBaseUrl) {
    Write-Host "  OAuth Base URL : $EffectiveOAuthBaseUrl" -ForegroundColor Yellow
  }
}
if ($Lan) {
  Write-Host "  Phone frontend : http://${LanIp}:$FrontendPort" -ForegroundColor Yellow
  if ($RunChatUi) {
    Write-Host "  Phone chat UI  : http://${LanIp}:$ChatUiPort" -ForegroundColor Yellow
  }
  Write-Host "  Phone backend  : http://${LanIp}:$BackendPort/api/ (direct, optional)" -ForegroundColor Yellow
  if ($RunMcp) {
    Write-Host "  LAN MCP URL    : http://${LanIp}:$McpPort/mcp" -ForegroundColor Yellow
  }
  Write-Host '  Phone + PC must be on the SAME Wi-Fi/LAN. If LAN clients cannot connect,' -ForegroundColor Yellow
  Write-Host '  run allow-lan-firewall.ps1 as Administrator:' -ForegroundColor Yellow
  Write-Host "    .\allow-lan-firewall.ps1 -BackendPort $BackendPort -FrontendPort $FrontendPort -McpPort $McpPort" -ForegroundColor Yellow
  Write-Host '  Or add Windows Firewall inbound rules manually:' -ForegroundColor Yellow
  Write-Host "    netsh advfirewall firewall add rule name=`"hesabro-dev-$FrontendPort`" dir=in action=allow protocol=TCP localport=$FrontendPort" -ForegroundColor Yellow
  if ($RunChatUi) {
    Write-Host "    netsh advfirewall firewall add rule name=`"hesabro-dev-$ChatUiPort`" dir=in action=allow protocol=TCP localport=$ChatUiPort" -ForegroundColor Yellow
  }
  Write-Host "    netsh advfirewall firewall add rule name=`"hesabro-dev-$BackendPort`" dir=in action=allow protocol=TCP localport=$BackendPort" -ForegroundColor Yellow
  if ($RunMcp) {
    Write-Host "    netsh advfirewall firewall add rule name=`"hesabro-dev-$McpPort`" dir=in action=allow protocol=TCP localport=$McpPort" -ForegroundColor Yellow
  }
}
Write-Host '  Edit any file in src/ -> browser updates instantly.' -ForegroundColor Green
Write-Host '  Stop with: .\dev-local.ps1 -Stop  (or dev-local.bat -Stop)' -ForegroundColor Yellow
Write-Host '══════════════════════════════════════════════' -ForegroundColor Green
