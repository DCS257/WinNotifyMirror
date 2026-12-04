# Test-Toast.ps1
# Genera una notificacion de Windows de prueba para comprobar que el watcher
# la captura y la reenvia al movil.

$ErrorActionPreference = 'Stop'

[void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
[void][Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType = WindowsRuntime]
[void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]

$numero = Get-Random -Minimum 100000 -Maximum 999999
$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
$xml.LoadXml("<toast><visual><binding template=""ToastGeneric""><text>Prueba de WinNotifyMirror</text><text>Notificacion de prueba $numero</text></binding></visual></toast>")
$toast = New-Object Windows.UI.Notifications.ToastNotification $xml
$aumid = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)

Write-Host "Notificacion de prueba enviada (codigo $numero)." -ForegroundColor Green
Write-Host 'Deberia aparecer en el movil en uno o dos segundos.' -ForegroundColor Gray
