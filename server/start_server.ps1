$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

if (Test-Path "D:\kheryne-ml-env\venv\Scripts\python.exe") {
  $env:TEMP = "D:\kheryne-ml-env\tmp"
  $env:TMP = "D:\kheryne-ml-env\tmp"
  $env:TORCH_HOME = "D:\kheryne-ml-env\torch_cache"
  $env:YOLO_CONFIG_DIR = "D:\kheryne-ml-env\yolo_cfg"
  & "D:\kheryne-ml-env\venv\Scripts\python.exe" -m uvicorn app.main:app --host 127.0.0.1 --port 7860
} elseif (Test-Path ".\.venv\Scripts\python.exe") {
  & ".\.venv\Scripts\python.exe" -m uvicorn app.main:app --host 127.0.0.1 --port 7860
} else {
  python -m uvicorn app.main:app --host 127.0.0.1 --port 7860
}
