# Max Local AI Docker Launcher

Windows 11 launcher for a local AI container using Open WebUI plus Ollama.

## Run

```powershell
F:\study\AI_ML\LocalAI\Docker\OpenWebUI\Ollama\Windows\max-local-ai-docker-launcher\Start-MaxLocalAI.cmd
```

## What It Does

- Starts or reuses the Docker container named `max-local-ai`.
- Runs `ghcr.io/open-webui/open-webui:ollama`.
- Enables NVIDIA GPU passthrough with `--gpus=all`.
- Selects the strongest practical default model for this host, `gpt-oss:20b`, unless overridden.
- Exposes Open WebUI on `http://localhost:3000`.
- Exposes Ollama on `http://localhost:11434`.
- Mounts ready Windows filesystem drives under `/host/<drive-letter>` inside the container.
- Mounts `/var/run/docker.sock` by default for container-side Docker control.
- Persists Ollama and Open WebUI data in Docker volumes.

## Useful Options

```powershell
.\Start-MaxLocalAI.ps1 -DryRun
.\Start-MaxLocalAI.ps1 -Recreate
.\Start-MaxLocalAI.ps1 -Model gpt-oss:120b -Extreme120B
.\Start-MaxLocalAI.ps1 -NoDockerSocket
.\Start-MaxLocalAI.ps1 -SkipModelPull
```

`gpt-oss:120b` is intentionally opt-in because this machine's RTX 5080 has 16 GB VRAM; the practical default is `gpt-oss:20b`.

## Verification

```powershell
.\Test-MaxLocalAI.ps1
```
