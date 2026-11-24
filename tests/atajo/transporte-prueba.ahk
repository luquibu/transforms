; Transporte de prueba: reemplaza al objeto WinHttp sin usar la red. Lo incluye un script que ya trae Json, Utf8Bytes
; y Utf8Text (envoltorio.ahk, respuestas.ahk o la copia de referencia de 11646f1 que arma correr-pruebas.ps1).
;
; Cada envío se agrega como una línea JSON a <carpeta>\envios.log: método, URL, encabezados y cuerpo. El valor de
; x-api-key y de Authorization nunca se registra: queda su SHA256 ("sha256:<hex>", con "Bearer " delante si lo tenía).
; La respuesta sale de <carpeta>\control.json, que se lee en cada envío: {"estado": 200, "cuerpo": "<json>",
; "pendiente": 0, "demora": 0}. Con "pendiente": 1 el pedido no termina hasta que lo aborten, y Abort agrega
; {"evento": "abort"}. Con "demora": <ms> la respuesta, ya lista, agrega {"evento": "respuesta"} y tarda esos ms más en
; llegar: el conductor actúa en ese momento (cambia la selección, pulsa Esc, toma el portapapeles). Con
; "hastaCancelar": 1 la respuesta queda lista recién cuando Cancelado (lib\pedido.ahk) está en true, es decir en la
; primera consulta de Pedir después de que transforms atendió Esc.
; Cada envío registra también redirecciones: 1 o 0 según el último valor de Option[6] (WinHttpRequestOption_EnableRedirects),
; o "sin fijar" si nadie lo fijó.
; La carpeta es la de TRANSFORMS_PRUEBA_DIR, o la que recibe el constructor junto con una respuesta fija.
class TransportePrueba {
    __New(carpeta := "", respuesta := "") {
        this.carpeta := carpeta != "" ? carpeta : EnvGet("TRANSFORMS_PRUEBA_DIR")
        this.respuestaFija := respuesta
        this.envios := 0
        this.ultimo := ""
        this.opciones := Map()
    }

    Option[n] {
        get => this.opciones.Get(n, "")
        set => this.opciones[n] := Value
    }

    Redirecciones => this.opciones.Has(6) ? (this.opciones[6] ? 1 : 0) : "sin fijar"

    SetTimeouts(params*) {
    }

    Open(metodo, url, asincrono) {
        this.metodo := metodo
        this.url := url
        this.encabezados := []
    }

    SetRequestHeader(nombre, valor) {
        if nombre = "x-api-key"
            valor := "sha256:" Sha256Hex(valor)
        else if nombre = "Authorization"
            valor := SubStr(valor, 1, 7) == "Bearer " ? "Bearer sha256:" Sha256Hex(SubStr(valor, 8)) : "sha256:" Sha256Hex(valor)
        this.encabezados.Push([nombre, valor])
    }

    Send(cuerpo) {
        control := IsObject(this.respuestaFija) ? this.respuestaFija : Json.Load(FileRead(this.carpeta "\control.json", "UTF-8"))
        this.estado := control["estado"]
        this.respuesta := control["cuerpo"]
        this.pendiente := control.Get("pendiente", 0)
        this.demora := control.Get("demora", 0)
        this.hastaCancelar := control.Get("hastaCancelar", 0)
        this.envios++
        this.ultimo := Map("evento", "envio", "metodo", this.metodo, "url", this.url, "encabezados", this.encabezados,
            "cuerpo", Utf8Text(cuerpo), "redirecciones", this.Redirecciones)
        this.Registrar(this.ultimo)
    }

    WaitForResponse(segundos) {
        if this.hastaCancelar {
            if !Cancelado
                return false
            this.hastaCancelar := 0
        }
        if !this.pendiente && this.demora > 0 {
            demora := this.demora
            this.demora := 0
            this.Registrar(Map("evento", "respuesta"))
            Sleep(demora)
        }
        return !this.pendiente
    }

    Abort() {
        this.pendiente := 0
        this.Registrar(Map("evento", "abort"))
    }

    Status => this.estado

    ResponseBody => Utf8Bytes(this.respuesta)

    ; El conductor y correr-pruebas.ps1 leen el log mientras tanto: si está tomado, se reintenta.
    Registrar(evento) {
        if this.carpeta = ""
            return
        loop 100 {
            try {
                FileAppend(Json.Dump(evento) "`n", this.carpeta "\envios.log", "UTF-8-RAW")
                return
            } catch as e {
                if A_Index = 100
                    throw e
                Sleep(20)
            }
        }
    }
}

; SHA256 en hexadecimal (mayúsculas) de los bytes UTF-8 de s, como Get-FileHash.
Sha256Hex(s) {
    n := StrPut(s, "UTF-8") - 1
    datos := Buffer(n + 1)
    StrPut(s, datos, "UTF-8")
    resumen := Buffer(32)
    alg := 0
    DllCall("bcrypt\BCryptOpenAlgorithmProvider", "Ptr*", &alg, "WStr", "SHA256", "Ptr", 0, "UInt", 0)
    DllCall("bcrypt\BCryptHash", "Ptr", alg, "Ptr", 0, "UInt", 0, "Ptr", datos, "UInt", n, "Ptr", resumen, "UInt", 32)
    DllCall("bcrypt\BCryptCloseAlgorithmProvider", "Ptr", alg, "UInt", 0)
    hex := ""
    loop 32
        hex .= Format("{:02X}", NumGet(resumen, A_Index - 1, "UChar"))
    return hex
}
