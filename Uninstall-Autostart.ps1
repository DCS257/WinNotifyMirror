# Uninstall-Autostart.ps1
# Quita el arranque automatico y detiene el watcher si esta en ejecucion.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$main = Join-Path $root 'WinNotifyMirror.ps1'
$vbs = Join-Path $root 'Start-Hidden.vbs'
$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'WinNotifyMirror.lnk'

if (Test-Path -LiteralPath $lnk) {
    Remove-Item -LiteralPath $lnk -Force
    Write-Host 'Acceso directo de inicio eliminado.' -ForegroundColor Green
}
if (Test-Path -LiteralPath $vbs) {
    Remove-Item -LiteralPath $vbs -Force
    Write-Host 'Lanzador oculto eliminado.' -ForegroundColor Green
}

$self = Get-CimInstance Win32_Process -Filter "ProcessId = $PID"
$parentId = 0
if ($self) { $parentId = [int]$self.ParentProcessId }

$procs = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object {
        $_.CommandLine -and $_.CommandLine -like '*WinNotifyMirror.ps1*' -and
        $_.ProcessId -ne $PID -and $_.ProcessId -ne $parentId
    }
foreach ($p in $procs) {
    try {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host ("Proceso {0} detenido." -f $p.ProcessId) -ForegroundColor Green
    } catch { }
}

# Tambien el lanzador, por si esta en los 15 s de espera inicial.
$launchers = Get-CimInstance Win32_Process -Filter "Name = 'wscript.exe'" |
    Where-Object { $_.CommandLine -and $_.CommandLine -like '*WinNotifyMirror*' }
foreach ($p in $launchers) {
    try {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host ("Lanzador {0} detenido." -f $p.ProcessId) -ForegroundColor Green
    } catch { }
}

Write-Host 'Listo. La configuracion y los logs siguen en %APPDATA%\WinNotifyMirror' -ForegroundColor Gray
