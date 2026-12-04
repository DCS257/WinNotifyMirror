# WinNotifyMirror

Replica al movil, mediante un bot de Telegram, las notificaciones que aparecen
en el Centro de notificaciones de Windows. Por defecto se envia todo; si quieres
descartar algunas, crea reglas en `%APPDATA%\WinNotifyMirror\ignore.txt`
(por aplicacion, titulo o contenido).

Funciona sin instalar nada: solo PowerShell 5.1 (incluido en Windows) y la API
WinRT `UserNotificationListener`.

## Requisitos

- Windows 10 1809 o superior (probado en Windows 11 26100).
- Telegram en el PC y en el movil.
- Acceso a Internet (las notificaciones viajan por los servidores de Telegram).

## Puesta en marcha

1. Crea el bot: en Telegram busca `@BotFather`, envia `/newbot`, elige nombre y
   usuario. Copia el token.

2. Configura el bot (una sola vez):

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Setup-Telegram.ps1
   ```

   Pega el token y envia `/start` al bot cuando te lo pida. El token se guarda
   cifrado con DPAPI en `%APPDATA%\WinNotifyMirror\config.json`, ligado a tu
   usuario de Windows.

3. Prueba en consola (sin instalar nada permanente):

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\WinNotifyMirror.ps1 -Console
   ```

   En otra ventana:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Test-Toast.ps1
   ```

   Debe aparecer en el movil en uno o dos segundos.

   Cierra esa ventana (Ctrl+C) antes de pasar al punto 4: el watcher solo
   admite una instancia.

4. Instala el arranque automatico:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Install-Autostart.ps1
   ```

   Crea un acceso directo en la carpeta Inicio del usuario (no necesita
   administrador, no hay tarea programada ni ventana) y arranca el watcher ya.
   Aparece un icono en la bandeja del sistema.

5. Para desinstalar: `.\Uninstall-Autostart.ps1`.

## Uso

Icono en la bandeja del sistema:

- **Pausar / Reanudar**: deja de enviar (lo que llega durante la pausa se
  descarta, no se acumula). El estado se guarda entre reinicios.
- **Generar notificacion de prueba**: prueba de extremo a extremo.
- **Abrir log** / **Abrir carpeta de datos**.
- Doble clic en el icono = notificacion de prueba.
- **Salir**: cierra el proceso (volvera a arrancar en el proximo inicio de
  sesion, salvo que ejecutes `Uninstall-Autostart.ps1`).

## Como funciona

1. `UserNotificationListener` expone el Centro de notificaciones a aplicaciones
   de escritorio. La primera vez pide permiso y Windows lo concede
   (`RequestAccessAsync` -> `Allowed`).
2. Cada 500 ms se leen las notificaciones presentes y se comparan con las ya
   vistas (clave: id + app + titulo + cuerpo). Las nuevas pasan por la guarda
   anti-bucle y por las reglas de `ignore.txt`; las que no se descartan se
   encolan.
3. La cola se envia a `sendMessage` de la Bot API, espaciada 1,1 s para no
   chocar con el limite de Telegram (1 mensaje/s por chat).
4. Si el envio falla, el mensaje se reintenta a los 30 s (hasta 50 pendientes).
   Si Telegram responde 429, se respeta `retry_after`.
5. Las notificaciones que ya existian al arrancar **no** se reenvian.

### Guarda anti-bucle

Telegram Desktop tambien muestra una notificacion de Windows cuando recibe el
mensaje del bot. Esa notificacion volveria a capturarse y reenviarse, creando un
bucle infinito. Por eso se guarda el texto de los ultimos envios (3 minutos) y se
descarta cualquier notificacion cuyo contenido coincida. No es una lista negra:
un mensaje real de Telegram que no coincida con lo enviado se replica con
normalidad.

## Configuracion

`%APPDATA%\WinNotifyMirror\config.json`:

| Campo | Por defecto | Descripcion |
|---|---|---|
| `chatId` | - | Chat destino (lo rellena el setup) |
| `tokenProtected` | - | Token cifrado con DPAPI |
| `pollMs` | 500 | Frecuencia de sondeo |
| `minSendSpacingMs` | 1100 | Separacion minima entre envios |
| `loopGuardSeconds` | 180 | Ventana de la guarda anti-bucle |
| `maxMessageChars` | 3800 | Recorte (limite de Telegram: 4096) |
| `excludeApps` | `[]` | Heredado: patrones de app tipo `*Update*`. Se recomienda `ignore.txt` |
| `paused` | `false` | Estado de pausa persistente |

## Ignorar notificaciones

`%APPDATA%\WinNotifyMirror\ignore.txt` contiene una regla por linea con el
formato `campo:patron`. El archivo se crea solo la primera vez, con una
plantilla comentada. Tambien puedes abrirlo desde la bandeja del sistema
(**Abrir ignore.txt**) o aplicar cambios sin reiniciar (**Recargar filtros**);
ademas, el watcher detecta los cambios del archivo automaticamente.

| Campo | Compara contra |
|---|---|
| `app:` o `apps:` | Nombre visible de la app **y** su identificador (AUMID) |
| `title:` o `titulo:` | Titulo de la notificacion |
| `body:`, `contenido:` o `texto:` | Cuerpo de la notificacion |
| `any:` o `cualquiera:` | App, titulo y cuerpo a la vez |

- Sin comodines se busca como subcadena y sin distinguir mayusculas:
  `apps:Teams` ignora tambien "Microsoft Teams".
- Con `*` y `?` se usa coincidencia por comodines: `apps:*Update*`.
- Las lineas vacias y las que empiezan por `#` se ignoran.
- Una linea invalida se registra como `WARN` en el log y se salta.

Ejemplo:

```text
# Aplicaciones
apps:Microsoft Store
apps:*Update*
apps:*WindowsPowerShell*

# Titulo
title:Actualizacion disponible

# Contenido
body:*codigo de verificacion*
body:*se ha conectado*

# Cualquier campo
any:*newsletter*
```

La regla se evalua al detectar la notificacion, que queda marcada como vista. Si
despues eliminas la regla, esa notificacion concreta no se reenvia; solo las
nuevas. La guarda anti-bucle sigue siendo independiente y no se ve afectada.

## Limites conocidos

- Solo se capturan **toasts** del sistema (las que llegan al Centro de
  notificaciones). No se capturan globos antiguos ni avisos dibujados por la
  propia aplicacion (overlays de juegos, por ejemplo).
- Con "No molestar" activo el aviso puede no mostrarse en pantalla, pero el
  elemento sigue llegando al Centro y se replica igualmente.
- El contenido viaja por la nube de Telegram (los chats de bots no son de
  extremo a extremo y se guardan en tu cuenta). Si quieres evitar codigos de
  verificacion, usa `ignore.txt` (por ejemplo `body:*codigo*`).
- Si el PC esta apagado o suspendido, no hay nada que replicar.

## Archivos

| Archivo | Funcion |
|---|---|
| `WinNotifyMirror.ps1` | Watcher + bandeja del sistema |
| `Common.ps1` | Config, DPAPI, logging, utilidades |
| `Setup-Telegram.ps1` | Alta del bot y deteccion del chat |
| `Test-Toast.ps1` | Notificacion local de prueba |
| `Install-Autostart.ps1` | Acceso directo en la carpeta Inicio (sin admin) |
| `Uninstall-Autostart.ps1` | Elimina el arranque y detiene el proceso |
| `Start-Hidden.vbs` | Lanzador sin ventana. **Generado** por el instalador; no se versiona |

Logs: `%APPDATA%\WinNotifyMirror\mirror.log` (rota a `.1` al pasar de 2 MB).

## Repositorio

El codigo fuente versionado es unicamente el de la tabla anterior, salvo
`Start-Hidden.vbs`: ese archivo lo escribe `Install-Autostart.ps1` con la ruta
absoluta de la carpeta actual, asi que **no forma parte del codigo fuente** y no
debe commitearse (en el repo solo seria valido para una ruta concreta). En una
copia limpia aparece la primera vez que se ejecuta el instalador.

Quedan fuera del repositorio, ademas:

- `%APPDATA%\WinNotifyMirror\config.json`: token cifrado con DPAPI y demas
  configuracion. Es especifico de cada usuario y maquina.
- `%APPDATA%\WinNotifyMirror\ignore.txt`: reglas personales de filtrado.
- `%APPDATA%\WinNotifyMirror\mirror.log` y `mirror.log.1`: logs de ejecucion.
- Cualquier `.lnk` generado en la carpeta Inicio.

El archivo `.gitignore` ya excluye esos elementos, por si se copian junto al
codigo. Para distribuir el proyecto basta con clonar o copiar los `.ps1`,
`README.md` y `.gitignore`, y ejecutar despues `Setup-Telegram.ps1` e
`Install-Autostart.ps1`.

## Lectura de Logs

   ```powershell
	Get-Content "$env:APPDATA\WinNotifyMirror\mirror.log" -Tail 20
	```


 
