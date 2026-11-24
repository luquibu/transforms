#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include %A_LineFile%\..\..\lib\json.ahk
#Include %A_LineFile%\..\..\lib\configuracion.ahk
#Include %A_LineFile%\..\..\lib\pedido.ahk
#Include %A_LineFile%\..\..\lib\proveedores.ahk

; Entrada sin red: escribe en la salida estándar el pedido que el atajo de un transform mandaría, sin enviarlo.
; Usa la misma carga de configuración (config.ini fusionado con config.local.ini) y el mismo armado que transforms.ahk.
; No registra atajos ni toca una instancia de transforms en ejecución. En lugar de la clave escribe <clave>.
;
; Uso: AutoHotkey64.exe tests\pedido-sin-red.ahk <transform> [<texto>] [<carpeta>]
;   <transform>  nombre de la sección, por ejemplo pulir.
;   <texto>      texto seleccionado que se simula; por defecto "Texto de prueba.".
;   <carpeta>    carpeta con config.ini, config.local.ini y prompts\; por defecto la de este checkout.
; Salida: "POST <url>", un encabezado por línea, una línea vacía y el cuerpo JSON en una línea, en UTF-8.
; Sale 0 si armó el pedido, 2 si el uso o el transform no son válidos y 3 si la configuración no permite armarlo
; (por ejemplo un valor desconocido de thinking); en esos casos no escribe ningún pedido y explica el motivo en stderr.

OnError(FallaInesperada)

if A_Args.Length < 1 || A_Args.Length > 3
    Terminar(2, "Uso: AutoHotkey64.exe tests\pedido-sin-red.ahk <transform> [<texto>] [<carpeta>]")
nombre := A_Args[1]
; El texto simulado pasa por la misma normalización que la selección del atajo.
texto := NormalizarSeleccion(A_Args.Length >= 2 ? A_Args[2] : "Texto de prueba.")
raiz := A_Args.Length >= 3 ? RTrim(A_Args[3], "\") : RegExReplace(A_LineFile, "\\tests\\[^\\]+$")

try
    transforms := LeerTransforms(raiz)
catch as e
    Terminar(3, "No se pudo leer la configuración de " raiz ": " e.Message)
if !transforms.Has(nombre)
    Terminar(2, "No hay un transform [" nombre "] en la configuración de " raiz ".")
cfg := transforms[nombre]
if cfg is Error
    Terminar(3, "No se pudo cargar el transform [" nombre "]: " cfg.Message)

try
    pedido := ArmarPedido(cfg, "<clave>", texto)
catch as e
    Terminar(3, e.Message)

salida := "POST " pedido.url "`n"
for encabezado in pedido.encabezados
    salida .= encabezado[1] ": " encabezado[2] "`n"
salida .= "`n" Json.Dump(pedido.cuerpo) "`n"
FileAppend(salida, "*", "UTF-8-RAW")
ExitApp(0)

Terminar(codigo, mensaje) {
    FileAppend(mensaje "`n", "**", "UTF-8-RAW")
    ExitApp(codigo)
}

; Sin esto, un error no previsto abriría un cuadro de diálogo y la entrada no terminaría nunca.
FallaInesperada(e, *) {
    Terminar(3, "Error inesperado: " e.Message " (" e.What ", línea " e.Line ")")
    return 1
}
