; Armado y envío del pedido de un transform, compartidos por transforms.ahk y tests\pedido-sin-red.ahk.
; Lo propio de cada proveedor está en proveedores.ahk.

; Objeto WinHttp del último pedido, reutilizado para conservar la conexión. Cancelado lo pone en true quien atiende Esc.
Http := ""
Cancelado := false

; Crea el objeto que hace el pedido HTTP. Las pruebas del atajo lo sustituyen por uno que no usa la red.
class Transporte {
    static Crear() => ComObject("WinHttp.WinHttpRequest.5.1")
}

; Devuelve {url, encabezados, cuerpo, proveedor} del pedido que corresponde a cfg; encabezados es una lista de pares
; [nombre, valor] y proveedor es la clase de proveedores.ahk que lo armó. Es el armado del atajo (Pedir) y de
; tests\pedido-sin-red.ahk. Lanza un Error, sin armar nada, si la configuración tiene un valor que el pedido no admite.
ArmarPedido(cfg, clave, texto) {
    proveedor := ProveedorConfigurado(cfg)
    pedido := proveedor.Pedido(cfg, clave, texto)
    pedido.proveedor := proveedor
    return pedido
}

; Devuelve el texto de la respuesta o lanza un Error cuyo mensaje se muestra tal cual al usuario.
Pedir(cfg, clave, texto) {
    global Http
    pedido := ArmarPedido(cfg, clave, texto)
    proveedor := pedido.proveedor
    timeoutMs := Integer(cfg["timeout_s"]) * 1000

    ; Inmediatamente antes de enviar: la clave tiene que ser del proveedor configurado, para que una edición a mano de
    ; provider no la mande al servidor de otro.
    deClave := ProveedorDeClave(clave)
    if !IsObject(deClave)
        throw Error("La clave de TRANSFORMS_API_KEY no tiene la forma de una de Anthropic (sk-ant-) ni de una de OpenAI (sk-), o el valor tiene más que una clave; no se envió nada.")
    if deClave != proveedor
        throw Error("La clave de TRANSFORMS_API_KEY es de " deClave.Nombre " y la configuración dice provider=" cfg["provider"]
            " (" proveedor.Nombre "); no se envió nada. Volvé a correr la guía de transforms con la clave del proveedor que querés usar.")

    ; El pedido es asíncrono para que Esc pueda cortarlo.
    try {
        if !IsObject(Http)
            Http := Transporte.Crear()
        Http.SetTimeouts(timeoutMs, timeoutMs, timeoutMs, timeoutMs)
        Http.Open("POST", pedido.url, true)
        ; Sin redirecciones: WinHttp reenviaría los encabezados, con la clave, a otro host que la guarda de proveedor no
        ; revisó. Un 3xx vuelve como falla con su motivo. 6 es WinHttpRequestOption_EnableRedirects.
        Http.Option[6] := false
        for encabezado in pedido.encabezados
            Http.SetRequestHeader(encabezado[1], encabezado[2])
        Http.Send(Utf8Bytes(Json.Dump(pedido.cuerpo)))
    } catch as e
        throw Error("No se pudo conectar con la API: " PrimeraLinea(e.Message))

    limite := A_TickCount + timeoutMs
    loop {
        try
            listo := Http.WaitForResponse(0)
        catch as e
            throw Error("No se pudo conectar con la API: " PrimeraLinea(e.Message))
        if listo
            break
        if Cancelado {
            Http.Abort()
            throw Error("Cancelado; el texto quedó como estaba.")
        }
        if A_TickCount > limite {
            Http.Abort()
            throw Error("Sin respuesta en " cfg["timeout_s"] " s; el texto quedó como estaba.")
        }
        Sleep(50)
    }

    estado := Http.Status
    try
        respuesta := Json.Load(Utf8Text(Http.ResponseBody))
    catch
        respuesta := Map()
    if !(respuesta is Map)
        respuesta := Map()
    return proveedor.Texto(estado, respuesta)
}

; Devuelve la clase del proveedor que nombra provider.
ProveedorConfigurado(cfg) {
    static proveedores := Map("anthropic", Anthropic, "openai", OpenAI)
    nombre := ValorDe(cfg, "provider")
    if !proveedores.Has(nombre)
        throw ValorInvalido("provider", nombre, proveedores)
    return proveedores[nombre]
}

; Devuelve el valor de una clave obligatoria de la configuración y, si se pasan los valores admitidos, exige que sea uno de ellos.
ValorDe(cfg, clave, admitidos := "") {
    if !cfg.Has(clave)
        throw Error("Falta " clave " en la configuración; no se envió nada.")
    valor := cfg[clave]
    if IsObject(admitidos) {
        for admitido in admitidos
            if valor == admitido
                return valor
        throw ValorInvalido(clave, valor, admitidos)
    }
    return valor
}

ValorInvalido(clave, valor, admitidos) {
    lista := ""
    for a, b in admitidos
        lista .= (A_Index = 1 ? "" : ", ") (admitidos is Map ? a : b)
    return Error("Valor no válido en la configuración: " clave "=" valor " (se admite " lista "); no se envió nada.")
}

MotivoHttp(estado) {
    switch {
        case estado = 400: return "La API rechazó el pedido (400)"
        case estado = 401: return "Clave de API inválida (401)"
        case estado = 403: return "La clave no tiene permiso (403)"
        case estado >= 300 && estado < 400: return "La API respondió con una redirección (" estado "), que no se sigue"
        case estado = 429: return "Límite de uso alcanzado (429); probá en un rato"
        case estado = 529: return "La API está sobrecargada (529); probá en un rato"
        case estado >= 500: return "Error de la API (" estado ")"
        default: return "Error HTTP " estado
    }
}

; WinHttp necesita los bytes UTF-8 en un SAFEARRAY; un string lo convertiría con la página de códigos del sistema.
Utf8Bytes(s) {
    buf := Buffer(StrPut(s, "UTF-8"))
    StrPut(s, buf, "UTF-8")
    n := buf.Size - 1
    arr := ComObjArray(0x11, n)
    DllCall("RtlMoveMemory", "Ptr", NumGet(ComObjValue(arr), 8 + A_PtrSize, "Ptr"), "Ptr", buf, "UPtr", n)
    return arr
}

; La respuesta se decodifica desde los bytes porque ResponseText depende del charset que declare el servidor.
Utf8Text(arr) {
    n := arr.MaxIndex() + 1
    return n > 0 ? StrGet(NumGet(ComObjValue(arr), 8 + A_PtrSize, "Ptr"), n, "UTF-8") : ""
}

PrimeraLinea(s) => Trim(StrSplit(Trim(s, " `t`r`n"), "`n")[1], " `t`r")
