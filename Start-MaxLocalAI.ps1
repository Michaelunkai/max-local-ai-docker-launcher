param(
    [ValidateSet('auto', 'gpt-oss:20b', 'gpt-oss:120b', 'qwen3-coder:30b', 'llama3.3:70b')]
    [string]$Model = 'auto',

    [string]$ContainerName = 'max-local-ai',
    [string]$Image = 'ghcr.io/open-webui/open-webui:ollama',
    [int]$WebPort = 3000,
    [int]$OllamaPort = 11434,
    [switch]$Recreate,
    [switch]$NoBrowser,
    [switch]$SkipModelPull,
    [switch]$Extreme120B,
    [switch]$NoDockerSocket,
    [switch]$DryRun,
    [int]$DockerReadyTimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-Step {
    param([string]$Message)
    Write-Host "[max-local-ai] $Message" -ForegroundColor Cyan
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[max-local-ai] WARNING: $Message" -ForegroundColor Yellow
}

function Fail {
    param([string]$Message)
    throw "[max-local-ai] $Message"
}

function Require-Command {
    param([string]$Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        Fail "Required command not found on PATH: $Name"
    }
}

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )

    & $FilePath @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        Fail "$FilePath $($Arguments -join ' ') failed with exit code $exitCode"
    }
}

function Test-NativeSuccess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )

    $oldErrorActionPreference = $ErrorActionPreference
    try {
        $script:ErrorActionPreference = 'Continue'
        & $FilePath @Arguments *> $null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $script:ErrorActionPreference = $oldErrorActionPreference
    }
}

function Get-NvidiaInfo {
    if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
        return $null
    }

    $raw = & nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader,nounits 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) {
        return $null
    }

    $first = @($raw)[0]
    $parts = $first -split '\s*,\s*'
    if ($parts.Count -lt 3) {
        return $null
    }

    [pscustomobject]@{
        Name = $parts[0]
        MemoryMiB = [int]$parts[1]
        DriverVersion = $parts[2]
    }
}

function Get-HostMemoryGiB {
    $system = Get-CimInstance Win32_ComputerSystem
    [math]::Round(($system.TotalPhysicalMemory / 1GB), 1)
}

function Select-Model {
    param(
        [string]$RequestedModel,
        [bool]$UseExtreme120B,
        [object]$GpuInfo,
        [double]$RamGiB
    )

    if ($RequestedModel -ne 'auto') {
        return $RequestedModel
    }

    if ($UseExtreme120B) {
        return 'gpt-oss:120b'
    }

    if ($GpuInfo -and $GpuInfo.MemoryMiB -ge 60000) {
        return 'gpt-oss:120b'
    }

    if ($GpuInfo -and $GpuInfo.MemoryMiB -ge 15000) {
        return 'gpt-oss:20b'
    }

    if ($RamGiB -ge 64) {
        return 'qwen3-coder:30b'
    }

    return 'gpt-oss:20b'
}

function Wait-DockerReady {
    param([int]$TimeoutSeconds)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-NativeSuccess -FilePath docker -Arguments @('info')) {
            return
        }

        Start-Sleep -Seconds 3
    }

    Fail "Docker daemon did not become ready within $TimeoutSeconds seconds. Open Docker Desktop and wait until it says it is running, then rerun this script."
}

function Start-DockerDesktopIfNeeded {
    if (Test-NativeSuccess -FilePath docker -Arguments @('info')) {
        return
    }

    Write-Step "Docker daemon is not ready; asking Docker Desktop to start."
    $dockerDesktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    if (Test-Path -LiteralPath $dockerDesktop) {
        Start-Process -FilePath $dockerDesktop | Out-Null
    } else {
        docker desktop start --detach *> $null
    }
}

function Get-FreeTcpPortOwner {
    param([int]$Port)
    Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty OwningProcess
}

function Get-DriveMountArgs {
    $mountArgs = New-Object System.Collections.Generic.List[string]

    [System.IO.DriveInfo]::GetDrives() |
        Where-Object {
            $_.IsReady -and
            $_.Name -match '^[A-Z]:\\$' -and
            ($_.DriveType -eq [System.IO.DriveType]::Fixed -or $_.DriveType -eq [System.IO.DriveType]::Removable)
        } |
        Sort-Object Name |
        ForEach-Object {
            $driveLetter = $_.Name.Substring(0, 1)
            $drive = $driveLetter.ToLowerInvariant()
            $mountArgs.Add('--mount')
            $mountArgs.Add("type=bind,source=$($_.Name),target=/host/$drive")
        }

    return @($mountArgs)
}

function Get-DockerSocketArgs {
    param([bool]$Disabled)

    if ($Disabled) {
        return @()
    }

    return @('-v', '/var/run/docker.sock:/var/run/docker.sock')
}

function Test-ContainerExists {
    param([string]$Name)
    return (Test-NativeSuccess -FilePath docker -Arguments @('container', 'inspect', $Name))
}

function Test-ContainerRunning {
    param([string]$Name)
    if (-not (Test-ContainerExists -Name $Name)) {
        return $false
    }

    $state = docker inspect -f '{{.State.Running}}' $Name
    return ($LASTEXITCODE -eq 0 -and $state -eq 'true')
}

function Wait-HttpOk {
    param(
        [string]$Url,
        [int]$TimeoutSeconds = 90
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5
            if ([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 500) {
                return $true
            }
        } catch {
            Start-Sleep -Seconds 2
        }
    }

    return $false
}

Require-Command docker

$gpu = Get-NvidiaInfo
$ramGiB = Get-HostMemoryGiB
$selectedModel = Select-Model -RequestedModel $Model -UseExtreme120B $Extreme120B.IsPresent -GpuInfo $gpu -RamGiB $ramGiB

Write-Step "Host RAM: $ramGiB GiB"
if ($gpu) {
    Write-Step "NVIDIA GPU: $($gpu.Name), $($gpu.MemoryMiB) MiB VRAM, driver $($gpu.DriverVersion)"
} else {
    Write-Warn "No usable nvidia-smi result. The container will still start, but GPU acceleration may fail."
}

if ($selectedModel -eq 'gpt-oss:120b' -and (-not $gpu -or $gpu.MemoryMiB -lt 60000)) {
    Write-Warn "gpt-oss:120b is selected without 60+ GB VRAM. It may run very slowly or fail from memory pressure. Your practical default is gpt-oss:20b."
}

$webOwner = Get-FreeTcpPortOwner -Port $WebPort
if ($webOwner) {
    Write-Warn "Port $WebPort is already listening by process $webOwner. Docker may fail unless this is the existing $ContainerName container."
}

$ollamaOwner = Get-FreeTcpPortOwner -Port $OllamaPort
if ($ollamaOwner) {
    Write-Warn "Port $OllamaPort is already listening by process $ollamaOwner. Docker may fail unless this is the existing $ContainerName container."
}

$baseRunArgs = @(
    'run', '-d',
    '--name', $ContainerName,
    '--restart', 'unless-stopped',
    '--gpus=all',
    '-p', "${WebPort}:8080",
    '-p', "${OllamaPort}:11434",
    '-e', 'OLLAMA_HOST=0.0.0.0:11434',
    '-e', 'OLLAMA_KEEP_ALIVE=-1',
    '-e', 'OLLAMA_FLASH_ATTENTION=1',
    '-e', 'OLLAMA_CONTEXT_LENGTH=131072',
    '-v', 'max-local-ai-ollama:/root/.ollama',
    '-v', 'max-local-ai-openwebui:/app/backend/data'
)

$baseRunArgs += Get-DriveMountArgs
$baseRunArgs += Get-DockerSocketArgs -Disabled:$NoDockerSocket.IsPresent
$baseRunArgs += $Image

if ($DryRun) {
    Write-Step "Dry run only. No container was created or changed."
    Write-Host ''
    Write-Host 'Selected model:' -ForegroundColor Green
    Write-Host "  $selectedModel"
    Write-Host ''
    Write-Host 'Docker create command that would be used:' -ForegroundColor Green
    Write-Host "  docker $($baseRunArgs -join ' ')"
    exit 0
}

Start-DockerDesktopIfNeeded
Wait-DockerReady -TimeoutSeconds $DockerReadyTimeoutSeconds

if ($Recreate -and (Test-ContainerExists -Name $ContainerName)) {
    Write-Step "Recreate requested; removing existing container $ContainerName."
    Invoke-Native -FilePath docker -Arguments @('rm', '-f', $ContainerName)
}

if (-not (Test-ContainerExists -Name $ContainerName)) {
    Write-Step "Creating Docker container $ContainerName with GPU, Open WebUI, Ollama, persistent volumes, and host drive mounts."
    Invoke-Native -FilePath docker -Arguments $baseRunArgs
} elseif (-not (Test-ContainerRunning -Name $ContainerName)) {
    Write-Step "Starting existing container $ContainerName."
    Invoke-Native -FilePath docker -Arguments @('start', $ContainerName)
} else {
    Write-Step "Container $ContainerName is already running."
}

Write-Step "Verifying GPU visibility inside the container."
docker exec $ContainerName nvidia-smi
if ($LASTEXITCODE -ne 0) {
    Write-Warn "nvidia-smi failed inside the container. The UI may work, but GPU acceleration is not verified."
}

if (-not $SkipModelPull) {
    Write-Step "Pulling strongest selected model: $selectedModel"
    Invoke-Native -FilePath docker -Arguments @('exec', $ContainerName, 'ollama', 'pull', $selectedModel)
}

Write-Step "Ensuring model is visible to Ollama."
Invoke-Native -FilePath docker -Arguments @('exec', $ContainerName, 'ollama', 'list')

$openWebUiUrl = "http://localhost:$WebPort"
$ollamaTagsUrl = "http://localhost:$OllamaPort/api/tags"

if (Wait-HttpOk -Url $openWebUiUrl -TimeoutSeconds 90) {
    Write-Step "Open WebUI is responding at $openWebUiUrl"
} else {
    Write-Warn "Open WebUI did not respond within 90 seconds. Check: docker logs $ContainerName --tail 200"
}

if (Wait-HttpOk -Url $ollamaTagsUrl -TimeoutSeconds 30) {
    Write-Step "Ollama API is responding at $ollamaTagsUrl"
} else {
    Write-Warn "Ollama API did not respond on host port $OllamaPort. It may still be reachable from Open WebUI inside the container."
}

Write-Host ''
Write-Host 'Local AI is ready to use:' -ForegroundColor Green
Write-Host "  Web UI:       $openWebUiUrl"
Write-Host "  Ollama API:   http://localhost:$OllamaPort"
Write-Host "  Model:        $selectedModel"
Write-Host "  Host drives:  mounted under /host/<drive-letter> inside the container"
if ($NoDockerSocket) {
    Write-Host '  Docker sock:  not mounted'
} else {
    Write-Host '  Docker sock:  mounted at /var/run/docker.sock inside the container'
}
Write-Host ''
Write-Host 'Interactive terminal chat:'
Write-Host "  docker exec -it $ContainerName ollama run $selectedModel"
Write-Host ''

if (-not $NoBrowser) {
    Start-Process $openWebUiUrl
}

Invoke-Native -FilePath docker -Arguments @('exec', '-it', $ContainerName, 'ollama', 'run', $selectedModel)
