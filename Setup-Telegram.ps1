# Setup-Telegram.ps1
# Configura una sola vez el bot de Telegram y guarda el token cifrado con DPAPI
# (solo lo puede descifrar tu usuario de Windows en este equipo).

[CmdletBinding()]
param(
    [string]$Token
)

$ErrorActionPreference = 'Stop'
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $script:Root 'Common.ps1')
$script:ConsoleOutput = $true

Write-Host ''
Write-Host '=== WinNotifyMirror - configuracion del bot de Telegram ===' -ForegroundColor Cyan
Write-Host ''

if ([string]::IsNullOrWhiteSpace($Token)) {
    Write-Host 'Pega el token que te dio @BotFather (formato 123456789:AAE...).'
    $Token = (Read-Host 'Token').Trim()
}
if ([string]::IsNullOrWhiteSpace($Token)) {
    Write-Host 'No has introducido token. Saliendo.' -ForegroundColor Red
    exit 1
}

$base = 'https://api.telegram.org/bot{0}' -f $Token

Write-Host 'Validando token...'
try {
    $me = Invoke-RestMethod -Uri "$base/getMe" -TimeoutSec 20
} catch {
    Write-Host "Token invalido o sin conexion: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
if (-not $me.ok) {
    Write-Host 'Telegram ha rechazado el token.' -ForegroundColor Red
    exit 1
}

$botName = $me.result.username
Write-Host ("Bot valido: @{0}" -f $botName) -ForegroundColor Green
Write-Host ''
Write-Host 'Ahora abre Telegram (en el movil o en el escritorio) y envia cualquier' -ForegroundColor Yellow
Write-Host ("mensaje al bot @{0} (por ejemplo /start)." -f $botName) -ForegroundColor Yellow
Write-Host 'Esperando el mensaje...' -ForegroundColor Yellow
Write-Host ''

$chatId = $null
$chatTitle = ''

# Primero miramos si ya hay algun mensaje previo al bot.
$updates = Invoke-RestMethod -Uri ("$base/getUpdates?timeout=0") -TimeoutSec 20
foreach ($u in $updates.result) {
    if ($u.message -and $u.message.chat) {
        $chatId = $u.message.chat.id
        $chatTitle = $u.message.chat.username
        if (-not $chatTitle) { $chatTitle = $u.message.chat.first_name }
    }
}

if (-not $chatId) {
    $deadline = (Get-Date).AddSeconds(180)
    $offset = 0
    while (-not $chatId -and (Get-Date) -lt $deadline) {
        try {
            $r = Invoke-RestMethod -Uri ("$base/getUpdates?timeout=10&offset={0}" -f $offset) -TimeoutSec 30
        } catch {
            Start-Sleep -Seconds 2
            continue
        }
        foreach ($u in $r.result) {
            $offset = [int]$u.update_id + 1
            if ($u.message -and $u.message.chat) {
                $chatId = $u.message.chat.id
                $chatTitle = $u.message.chat.username
                if (-not $chatTitle) { $chatTitle = $u.message.chat.first_name }
                break
            }
        }
    }
}

if (-not $chatId) {
    Write-Host 'No ha llegado ningun mensaje en 3 minutos. Vuelve a ejecutar el script.' -ForegroundColor Red
    exit 1
}

Write-Host ("Chat detectado: {0} (id {1})" -f $chatTitle, $chatId) -ForegroundColor Green

$cfg = Read-MirrorConfig
$cfg.chatId = [string]$chatId
$cfg.tokenProtected = ConvertTo-ProtectedToken $Token
Save-MirrorConfig $cfg

Write-Host ("Configuracion guardada en {0}" -f $script:ConfigPath) -ForegroundColor Green

try {
    $null = Invoke-RestMethod -Uri "$base/sendMessage" -Method Post -TimeoutSec 20 -Body @{
        chat_id    = [string]$chatId
        text       = "<b>WinNotifyMirror conectado</b>`nA partir de ahora recibiras aqui las notificaciones de Windows."
        parse_mode = 'HTML'
    }
    Write-Host 'Mensaje de prueba enviado al movil.' -ForegroundColor Green
} catch {
    Write-Host "No se pudo enviar el mensaje de prueba: $($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Siguiente paso: ejecuta Install-Autostart.ps1 (o prueba antes con Test-Toast.ps1).' -ForegroundColor Cyan
