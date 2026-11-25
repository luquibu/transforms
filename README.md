# Transforms

Script de AutoHotkey v2 que queda residente en la bandeja. Seleccionás texto en cualquier app, apretás el atajo de un transform y la respuesta del modelo reemplaza la selección. Funciona con una API key de Anthropic (Claude) o con una de OpenAI, un proveedor por vez.

| Atajo | Transform | Prompt |
|---|---|---|
| Ctrl+Alt+E | Pulir un dictado en español | `prompts/pulir-espanol.md` |
| Ctrl+Alt+S | Dictado en español → inglés | `prompts/dictado-a-ingles.md` |
| Ctrl+Alt+A | Reescribir como pedido a un agente de IA | `prompts/pedido-agente.md` |
| Ctrl+Alt+D | Inglés → español conciso | `prompts/ingles-a-espanol.md` |

## Instalación

1. Instalá AutoHotkey v2 desde autohotkey.com.
2. Creá la variable de entorno de usuario `TRANSFORMS_API_KEY` con tu clave: Configuración de Windows → buscá "variables de entorno" → "Editar las variables de entorno de esta cuenta" → Nueva. No la llames `ANTHROPIC_API_KEY` ni `OPENAI_API_KEY`: Claude Code y otras herramientas de esos proveedores pueden tomar esas variables automáticamente y facturar su uso a tu clave.
3. Si la clave es de OpenAI, poné `provider=openai` y un modelo de OpenAI en `config.local.ini` (ver [Proveedores](#proveedores)).
4. Abrí `transforms.ahk` con doble clic. Para que arranque con Windows, poné un acceso directo a `transforms.ahk` en la carpeta que abre `shell:startup` (Win+R).

## Uso

- Mientras espera la respuesta muestra un aviso junto al mouse; Esc cancela el pedido hasta el momento de pegar, también si la respuesta ya llegó. Atiende un pedido a la vez: otro atajo avisa que hay uno en curso hasta que el portapapeles vuelve a su contenido anterior.
- Ctrl+Z en la app deshace el reemplazo. El portapapeles vuelve a su contenido anterior después de pegar. Cada vez que el atajo devuelve el portapapeles, vuelve lo que guarda `ClipboardAll` de AutoHotkey, que no incluye todos los formatos: por ejemplo, deja afuera los de vínculo y de objeto incrustado de Office y los metarchivos.
- Antes de pegar vuelve a copiar la selección (otro Ctrl+C): si ya no es el texto que mandó, porque seleccionaste otro texto o ninguno, no pega, deja el resultado en el portapapeles y lo avisa. En una consola (la de Windows, Windows Terminal o mintty) no hace esa segunda copia, que con la selección ya copiada sería un Ctrl+C que corta lo que corre ahí: no pega y deja el resultado en el portapapeles. En una terminal que transforms no reconoce como consola, como la de VS Code, la segunda copia sin nada seleccionado es ese Ctrl+C. La primera copia también es un Ctrl+C: en cualquier consola, sin texto seleccionado, corta lo que corre.
- Con archivos seleccionados en un programa que los copia como una lista de archivos de Windows (el Explorador y otros que dejan una lista de archivos en el portapapeles), el atajo avisa que no hay texto seleccionado y no envía nada.
- Si no hay texto seleccionado, falta la clave, la clave no es del proveedor configurado, a la configuración le falta una clave o tiene un valor que no admite, la API devuelve un error o una redirección (que no sigue) o se agota el tiempo, avisa y no toca el texto. Del mensaje de error del proveedor el aviso muestra la primera línea, cortada si es larga y con cualquier clave que cite cambiada por `sk-***`; con una clave rechazada (401) o sin permiso (403) no lo incluye, porque puede citar parte de la clave.
- Si cambiás de ventana antes de que llegue la respuesta y no puede volver a la de la selección, o mientras vuelve a copiar la selección, el resultado queda en el portapapeles en lugar de pegarse.
- Ante cualquier otra falla, también una que no se previó, devuelve el portapapeles, quita el aviso de espera, avisa y deja el atajo libre.
- La clave se lee en cada atajo, primero del valor guardado de `TRANSFORMS_API_KEY` y después del entorno con el que arrancó el script: una clave nueva vale desde el atajo siguiente, sin Recargar.

## Configuración

`config.ini` es el archivo versionado: lo actualiza `git pull`. Los cambios propios van en `config.local.ini`, en la misma carpeta, que git ignora (igual que los backups `*.backup-*`). Al cargar, cada sección de `config.ini` se combina con la del mismo nombre de `config.local.ini`, que gana clave por clave sin reemplazar la sección entera; una sección que solo existe en el local se agrega, así que un transform propio funciona. Una sección que aparece más de una vez en el mismo archivo es una sola: quedan las claves de cada aparición y, si una clave se repite, vale la última. Después cada transform toma los valores de `[general]` que no define él mismo. Por ejemplo, este `config.local.ini` usa Opus en todos los transforms, con `agente` razonando menos, y cambia el aviso de `pulir`. Pone `thinking=adaptive` porque Opus 5.5 razona siempre y rechaza con un 400 el `between_tools` que trae `config.ini`:

```ini
[general]
model=claude-opus-5-5
thinking=adaptive

[agente]
effort=low

[pulir]
label=Corrigiendo
```

Claves de `[general]`, que cualquier transform puede pisar:

| Clave | Valores | Qué manda |
|---|---|---|
| `config_format` | número | No se manda. Es la versión del formato de la configuración; la guía de Agentic Manager escribe `config.local.ini` solo si es 2 o mayor. |
| `provider` | `anthropic` u `openai` | A qué API va el pedido. La clave guardada tiene que ser de ese proveedor. |
| `model` | el `id` del modelo | `model`. transforms no conoce modelos: manda el que diga la configuración. |
| `effort` | `low`, `medium`, `high`… (con OpenAI también `none`) | `output_config.effort` con Anthropic y `reasoning.effort` con OpenAI. |
| `thinking` | `auto`, `adaptive`, `between_tools` o `disabled` | Solo con Anthropic: `auto` no manda el campo; los demás mandan `thinking: {type: "<valor>"}`. |
| `fallbacks` | `default` u `off` | Solo con Anthropic: `default` manda `fallbacks: "default"` con el encabezado `anthropic-beta` de esa función; `off` no manda ninguno de los dos. |
| `max_tokens` | número entero positivo | `max_tokens` con Anthropic y `max_output_tokens` con OpenAI. Lo que el modelo razona cuenta dentro de este límite. |
| `timeout_s` | segundos, número entero positivo | Cuánto espera la respuesta antes de cancelar. |

Con un valor de `provider` que no está en la lista, de `thinking` o `fallbacks` con Anthropic, un `max_tokens` o `timeout_s` que no es un número entero positivo, o un `model` o `effort` vacío o que tiene una clave de API pegada por error (un nombre de modelo afinado común no cuenta como clave, pero uno cuyo sufijo tiene una palabra que termina en `sk`, un guion y 37 o más letras, dígitos, guiones o guiones bajos, entre ellos un dígito y una mayúscula, sí, y se rechaza: la salida es otro sufijo), el atajo avisa nombrando la clave y el valor (un valor con forma de clave de API, pegado por error, se muestra como `sk-***`) y no envía nada; si falta `model`, `effort`, `max_tokens` o `timeout_s`, avisa cuál falta. Si la API rechaza la combinación de modelo y valores, el atajo muestra su mensaje.

La guía "Corregir y transformar texto con transforms" de Agentic Manager deja elegir el modelo y el nivel de razonamiento, y escribe la elección en `[general]` de `config.local.ini`: cambia los valores generales, y un transform con valores propios en esas claves los conserva. Los niveles se traducen así (límites iniciales, que se ajustan con pedidos reales):

| Nivel | `effort` con Anthropic | `effort` con OpenAI | `max_tokens` | `timeout_s` |
|---|---|---|---|---|
| Sin razonar | `medium`, con `thinking` en `disabled` o `between_tools` | `none` | 8000 | 60 |
| Bajo | `low` | `low` | 8000 | 60 |
| Medio | `medium` | `medium` | 8000 | 60 |
| Alto | `high` | `high` | 16000 | 120 |

Un nivel alto tarda más y, en un texto largo, puede cortarse por `max_tokens`; en ese caso el atajo avisa y no toca el texto.

## Proveedores

transforms habla con un proveedor por vez, el que dice `provider`, y usa una sola clave, la de `TRANSFORMS_API_KEY`, sea del proveedor que sea.

- **Anthropic** (`provider=anthropic`): el pedido va a `https://api.anthropic.com/v1/messages`. Si la respuesta llega cortada (`max_tokens` o `model_context_window_exceeded`), rechazada (`refusal`), sin texto o mal formada, el atajo avisa y no toca el texto.
- **OpenAI** (`provider=openai`): el pedido va a `https://api.openai.com/v1/responses` con `store: false`, para que OpenAI no guarde la respuesta. Solo se pega el texto de la respuesta final (los mensajes con `phase` `final_answer` o sin `phase`) de una respuesta completa: si llega cortada (`incomplete`), rechazada (`refusal`), fallida, sin texto o mal formada (un `content` que no es una lista o una parte `output_text` sin texto), el atajo avisa y no toca el texto. Un 429 por falta de crédito o por el límite de gasto tiene su propio aviso, distinto del de esperar un momento. Lo que transforms supone de esta API está en la clase `OpenAI` de `lib/proveedores.ahk` (y en el bloque de OpenAI de `tests/probar.ps1`): el 2026-11-24 se probó con una clave la forma de las respuestas completas e incompletas, de un modelo desconocido y de una clave rechazada; la fase `commentary`, la parte `refusal`, el mensaje sin `phase` y los códigos de 429 por falta de crédito salen de la documentación.

Antes de cada envío, transforms comprueba que la clave sea del proveedor configurado. El valor entero tiene que ser una sola tira de letras sin acentos, dígitos, guiones y guiones bajos, así que un valor con dos claves, un espacio o un salto de línea no es de ningún proveedor; tampoco uno en el que, después del primer carácter, aparece `sk-ant-`, `sk-proj-`, `sk-svcacct-`, `sk-admin-` o `sk-or-`, como dos claves pegadas. Un `sk-` suelto dentro de la clave no cuenta, porque puede aparecer por azar; por eso una clave de OpenAI de la forma vieja, sin nada después de `sk-`, pegada detrás de otra no se detecta. El proveedor sale de cómo empieza: las de Anthropic empiezan con `sk-ant-`; las demás que empiezan con `sk-` son de OpenAI, salvo las `sk-or-` de OpenRouter. Si la clave es del otro proveedor o no tiene ninguna de esas formas, el atajo avisa nombrando a los dos y no envía nada: así un `provider` editado a mano no manda la clave al servidor equivocado. Si el `provider` que no coincide lo define la sección de un transform, el aviso nombra esa sección, porque la guía solo escribe `[general]`.

Para cambiar de proveedor, volvé a correr la guía de transforms de Agentic Manager con la clave del otro: guarda la clave nueva y escribe `provider` y el modelo. A mano, en este orden. Un transforms de una versión anterior manda a Anthropic, el único proveedor que conoce, la clave que encuentra: primero la del entorno de su proceso y, si ahí no hay, la guardada. Uno que arrancó antes de que hubiera clave lee la guardada en cada atajo, y uno que Windows arranca en el inicio de sesión siguiente recibe la clave nueva en su entorno. Actualizar los archivos no cambia el script que ya corre:

1. Cerrá todos los transforms que estén corriendo ("Salir" en el ícono de la bandeja), también el de otra copia y el que arranca con Windows. Antes de guardar la clave, sacá o hacé que apunte a este checkout todo lo que arranca solo una copia vieja de `transforms.ahk`: el acceso directo de la carpeta de inicio (`shell:startup`) y una tarea programada que arranque al iniciar sesión.
2. Actualizá el checkout (`git pull`). Si se detiene porque cambiaste `config.ini`, como pedía el README de antes para cambiar un atajo o un modelo: guardá una copia del `config.ini` editado, devolvé el archivo al del último commit (`git checkout HEAD -- config.ini`, que también deshace un `git add config.ini`), volvé a correr `git pull` y escribí en `config.local.ini` los valores que habías cambiado, que es donde van los valores propios desde esta versión; si `config.local.ini` ya tiene esa clave en esa sección, dejá la de `config.local.ini`. Después del pull, `config.ini` del checkout tiene que tener `config_format=2`, o un número mayor, en `[general]`: si no lo tiene, el checkout sigue en la versión anterior (por ejemplo, porque sigue otra rama o es una copia que no se actualizó, y `git pull` dice que está al día), y entonces pará y no guardes una clave de OpenAI. La guía de transforms de Agentic Manager hace todo esto sola.
3. Cambiá en `[general]` de `config.local.ini` `provider`, `model`, `effort`, `thinking` y `fallbacks` (los dos últimos solo valen con Anthropic, y el `thinking` tiene que ser uno que el modelo admita; ver la tabla de niveles en [Configuración](#configuración)). Si la sección de un transform tiene su propio `provider`, `model`, `effort`, `thinking` o `fallbacks`, en `config.local.ini` o en `config.ini`, cambialos o quitalos también: si no, ese atajo le pide al proveedor nuevo un modelo del anterior y falla, o, con un `provider` propio del proveedor anterior, se detiene en la comprobación de la clave con el aviso que nombra su sección.
4. Recién entonces reemplazá el valor de `TRANSFORMS_API_KEY` por la clave del otro proveedor y abrí `transforms.ahk`.

## Cambiar un transform

- `prompts/_comun.md` tiene las reglas compartidas: fidelidad, literales, nombres y vocabulario técnico. Cada pedido manda `_comun.md` seguido del prompt del transform.
- Cada sección de transform define el atajo (`hotkey`), el prompt y el aviso de espera (`label`, opcional: sin él el aviso muestra el nombre de la sección), y puede pisar cualquier clave de `[general]`. Para cambiar uno sin editar `config.ini`, poné la sección con las claves que cambian en `config.local.ini`.
- Después de editar, elegí "Recargar" en el menú del ícono de la bandeja.

## Probar los prompts

`tests/probar.ps1` corre los casos de `tests/casos/<prompt>/` contra la API del proveedor configurado, con la configuración del script (`config.ini` fusionado con `config.local.ini`), el mismo pedido y la misma comprobación de la clave, y guarda cada salida en `tests/salidas/<prompt>/`, que git ignora. Acepta solo lo que el atajo pegaría: de una respuesta cortada, rechazada, incompleta, sin texto o mal formada no guarda nada ni hace la segunda pasada, y escribe debajo de la tabla el aviso del atajo. Manda el texto de cada caso como el atajo manda la selección, con los CRLF cambiados por LF, y lee la respuesta como UTF-8. No sigue redirecciones; una respuesta que no es 200 corta la corrida con el aviso del atajo. Si ningún caso coincide con `-Solo` y `-Casos`, lo dice, nombra la carpeta y sale con error. Cada caso se llama por la trampa que cubre, por ejemplo `03-planificar-sin-push.txt`. Lee la clave como el script: el valor guardado de `TRANSFORMS_API_KEY` y, si no hay, el del entorno de la consola; `-ArchivoClave` la toma de un archivo.

```powershell
.\tests\probar.ps1                               # todos los prompts
.\tests\probar.ps1 -Solo pulir-espanol            # un prompt
.\tests\probar.ps1 -Solo pedido-agente -SegundaPasada   # además reaplica el prompt sobre su salida
.\tests\probar.ps1 -Solo pulir-espanol -Casos C:\otros-casos   # casos de otra carpeta, con una subcarpeta por prompt
```

La segunda pasada debería cambiar poco o nada. La tabla final muestra modelo, `effort`, `thinking`, motivo de fin, latencia, tokens y lectura de caché por caso.

## Ver el pedido sin enviarlo

`tests/pedido-sin-red.ahk` escribe el pedido que mandaría el atajo de un transform (URL, encabezados y cuerpo) sin enviarlo y sin la clave, que aparece como `<clave>`. Usa la misma carga de configuración y el mismo armado que `transforms.ahk`, no registra atajos y no toca una instancia en ejecución.

```powershell
$ahk = "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe"   # o donde esté instalado AutoHotkey v2
[Console]::OutputEncoding = [Text.Encoding]::UTF8
& $ahk tests\pedido-sin-red.ahk pulir | Out-String                   # el pedido de [pulir] con un texto de ejemplo
& $ahk tests\pedido-sin-red.ahk agente "texto seleccionado" | Out-String
```

Sale 0 con el pedido, 2 si el transform no existe y 3 si la configuración no permite armarlo (el motivo va a stderr).

## Pruebas del repositorio

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\correr-pruebas.ps1
```

Corre todas las pruebas sin red y sin pedidos a la API, y sale 1 si alguna falla o si al terminar no pudo quitar algo de lo que creó, que nombra en una línea: la entrada sin red sobre configuraciones de prueba, la lectura de respuestas, el pedido de `probar.ps1` y el recorrido de cada atajo con `transforms.ahk` entero y el transporte sustituido, comparado con el commit `11646f1`. Necesita AutoHotkey v2, la sesión de escritorio (crea una ventana, le da el foco, usa el portapapeles, que al terminar la corrida, también si una prueba falla, vuelve a tener lo que tenía al empezar (lo que guarda `ClipboardAll`, como en el atajo); si no lo puede devolver, porque otro programa lo tiene tomado, lo dice y la corrida sale 1. También manda teclas: no uses el teclado ni el mouse mientras corre), ninguna instancia de transforms abierta, ningún `config.local.ini` propio en el checkout y `TRANSFORMS_API_KEY` sin guardar: escribe ahí claves de prueba y no corre si la variable existe, para no reemplazarla. Corre una sola corrida a la vez en la cuenta, también entre sesiones de Windows. Cada corrida anota lo que crea (su carpeta temporal, los procesos que arranca con su inicio y su ejecutable, que son los de AutoHotkey y los de la consola de prueba, `conhost.exe` y `powershell.exe`, el SHA256 de cada clave de prueba y de cada `config.local.ini` que escribe, su subclave del registro y `tests/salidas` movida a `tests/salidas.guardadas-por-pruebas`) en un registro en `%LOCALAPPDATA%\transforms-correr-pruebas`. Si una corrida se corta, la siguiente quita al empezar solo lo que nombra ese registro y sigue siendo lo que dice, y lo informa; lo que solo se le parece queda como está y también se informa. Hasta la corrida siguiente, una corrida cortada deja su clave de prueba en `TRANSFORMS_API_KEY` de `HKCU\Environment`: un transforms tuyo que esté corriendo la lee en cada atajo en lugar de avisar que falta la clave. Si esa clave tiene la forma del proveedor que dice `provider` (la de las pruebas suele tener la de Anthropic), manda el texto seleccionado a ese proveedor y muestra un 401; si tiene la del otro (por ejemplo, con `provider=openai`), no manda nada y avisa que la clave es del otro proveedor. Si se cortó durante la prueba que arranca el `transforms.ahk` real, esa instancia sigue corriendo con sus atajos. La corrida siguiente quita las dos cosas.
