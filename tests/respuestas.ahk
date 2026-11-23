#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include %A_LineFile%\..\..\lib\json.ahk
#Include %A_LineFile%\..\..\lib\configuracion.ahk
#Include %A_LineFile%\..\..\lib\pedido.ahk
#Include %A_LineFile%\..\..\lib\proveedores.ahk
#Include %A_LineFile%\..\atajo\transporte-prueba.ahk

; Prueba la lectura de respuestas con el código real de Pedir y el transporte sustituido, sin red.
; Uso: AutoHotkey64.exe tests\respuestas.ahk <casos.json> <resultado.json>
; Cada caso trae nombre, cfg (la configuración del transform), estado y cuerpo (la respuesta que devuelve el
; transporte). El resultado tiene, por caso, el texto para pegar o el mensaje de la falla, cuántos envíos hubo y si
; el transporte quedó con las redirecciones activas (redirecciones, como en transporte-prueba.ahk).
; La clave es un centinela que se genera acá con la forma del proveedor de cfg.

OnError((e, *) => (FileAppend("Error inesperado: " e.Message " (línea " e.Line ")`n", "**", "UTF-8-RAW"), ExitApp(9), 1))

resultados := []
for caso in Json.Load(FileRead(A_Args[1], "UTF-8")) {
    sustituto := TransportePrueba("", Map("estado", caso["estado"], "cuerpo", caso["cuerpo"]))
    Transporte.DefineProp("Crear", {Call: (*) => sustituto})
    Http := ""
    Cancelado := false
    cfg := caso["cfg"]
    cfg["sistema"] := "Sistema de prueba."
    clave := (cfg.Get("provider", "") = "openai" ? "sk-agm-sentinel-" : "sk-ant-agm-sentinel-") Aleatorio()
    r := Map("nombre", caso["nombre"])
    try
        r["texto"] := Pedir(cfg, clave, "Texto de prueba.")
    catch as e
        r["error"] := e.Message
    r["envios"] := sustituto.envios
    r["redirecciones"] := sustituto.Redirecciones
    resultados.Push(r)
}
FileAppend(Json.Dump(resultados), A_Args[2], "UTF-8-RAW")
ExitApp(0)

Aleatorio() {
    s := ""
    loop 24
        s .= Format("{:x}", Random(0, 15))
    return s
}
