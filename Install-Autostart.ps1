# Install-Autostart.ps1
# Arranca WinNotifyMirror al iniciar sesion usando la carpeta Inicio del usuario.
# No requiere permisos de administrador.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$main = Join-Path $root 'WinNotifyMirror.ps1'
$vbs = Join-Path $root 'Start-Hidden.vbs'
$startup = [Environment]::GetFolderPath('Startup')
$lnk = Join-Path $startup 'WinNotifyMirror.lnk'

if (-not (Test-Path -LiteralPath $main)) {
    Write-Host "No se encuentra $main" -ForegroundColor Red
    exit 1
}

# Comprobar configuracion antes de dejar algo arrancando en cada logon.
. (Join-Path $root 'Common.ps1')
$cfg = Read-MirrorConfig
if ([string]::IsNullOrWhiteSpace($cfg.tokenProtected) -or [string]::IsNullOrWhiteSpace($cfg.chatId)) {
    Write-Host 'Todavia no hay bot configurado. Ejecuta antes Setup-Telegram.ps1.' -ForegroundColor Red
    exit 1
}

# Lanzador oculto, con 15 s de margen para que el escritorio termine de cargar.
$vbsContent = @"
' Lanzador oculto de WinNotifyMirror
WScript.Sleep 15000
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$main""", 0, False
"@
Set-Content -LiteralPath $vbs -Value $vbsContent -Encoding ASCII

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($lnk)
$shortcut.TargetPath = 'wscript.exe'
$shortcut.Arguments = '"{0}"' -f $vbs
$shortcut.WorkingDirectory = $root
$shortcut.WindowStyle = 7
$shortcut.Description = 'WinNotifyMirror - notificaciones de Windows a Telegram'
$shortcut.Save()

Write-Host 'Arranque automatico instalado (carpeta Inicio del usuario).' -ForegroundColor Green
Write-Host ("  {0}" -f $lnk) -ForegroundColor Gray
Write-Host ''

$self = Get-CimInstance Win32_Process -Filter "ProcessId = $PID"
$parentId = 0
if ($self) { $parentId = [int]$self.ParentProcessId }

$running = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object {
        $_.CommandLine -and $_.CommandLine -like '*WinNotifyMirror.ps1*' -and
        $_.ProcessId -ne $PID -and $_.ProcessId -ne $parentId
    })

if ($running.Count -eq 0) {
    Start-Process wscript.exe -ArgumentList ('"{0}"' -f $vbs)
    Write-Host 'Watcher arrancado. Busca el icono en la bandeja del sistema.' -ForegroundColor Green
} else {
    Write-Host 'El watcher ya estaba en ejecucion.' -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Comprobar estado:' -ForegroundColor Cyan
Write-Host '  Get-Content "$env:APPDATA\WinNotifyMirror\mirror.log" -Tail 20'
