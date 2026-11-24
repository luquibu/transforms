; Lo propio de cada proveedor: adónde va el pedido, con qué encabezados y cuerpo, y cómo se lee la respuesta.
; tests\probar.ps1 arma el mismo pedido y lee la misma respuesta para probar los prompts: un cambio en el cuerpo, en los
; encabezados o en la lectura de la respuesta va en los dos.
; Cada clase expone Nombre, Pedido(cfg, clave, texto), que devuelve {url, encabezados, cuerpo}, y Texto(estado, respuesta),
; que devuelve el texto para pegar o lanza un Error con el motivo.

; Regla del comienzo de la clave, la misma que aplica la guía de Agentic Manager: sk-ant- es de Anthropic; si no, sk- es
; de OpenAI, salvo sk-or-, que es de OpenRouter. Devuelve la clase del proveedor, o "" si la clave no es de ninguno.
; Ninguno de los dos documenta con qué empiezan sus claves: es la convención observada.
; Primero, el valor entero tiene que ser una sola tira de letras ASCII, dígitos, guiones y guiones bajos: un
; valor con cualquier otro carácter (dos claves separadas por un espacio, un salto de línea) no es de ningún proveedor y
; no se envía, porque viajaría entero en el encabezado. Tampoco un valor en el que, después del primer carácter,
; aparece un comienzo que nombra el tipo de clave (sk-ant-, sk-proj-, sk-svcacct-, sk-admin-, sk-or-): son dos claves
; pegadas, que también viajarían enteras. Un sk- suelto dentro del valor no cuenta, porque aparece por azar en el cuerpo
; de una clave; por eso una clave de OpenAI de la forma vieja, sin nada después de sk-, no se distingue cuando viene
; segunda.
ProveedorDeClave(clave) {
    if !RegExMatch(clave, "^[A-Za-z0-9_-]+\z") || RegExMatch(clave, "sk-(?:ant|proj|svcacct|admin|or)-", , 2)
        return ""
    if SubStr(clave, 1, 7) == "sk-ant-"
        return Anthropic
    if SubStr(clave, 1, 3) == "sk-" && SubStr(clave, 1, 6) !== "sk-or-"
        return OpenAI
    return ""
}

class Anthropic {
    static Nombre := "Anthropic"
    static Url := "https://api.anthropic.com/v1/messages"
    static Version := "2026-10-21"
    static Beta := "server-side-fallback-2026-07-01"

    ; thinking: auto no manda el campo; los demás mandan {type: "<valor>"}.
    ; fallbacks: default manda fallbacks: "default" y el encabezado de su beta; off no manda ninguno de los dos.
    static Pedido(cfg, clave, texto) {
        thinking := ValorDe(cfg, "thinking", ["auto", "adaptive", "between_tools", "disabled"])
        fallbacks := ValorDe(cfg, "fallbacks", ["default", "off"])
        cuerpo := Map(
            "model", NoVacio(cfg, "model"),
            "max_tokens", EnteroPositivo(cfg, "max_tokens"),
            "output_config", Map("effort", NoVacio(cfg, "effort")),
            "system", [Map("type", "text", "text", cfg["sistema"], "cache_control", Map("type", "ephemeral"))],
            "messages", [Map("role", "user", "content", texto)])
        if thinking != "auto"
            cuerpo["thinking"] := Map("type", thinking)
        encabezados := [["content-type", "application/json"], ["x-api-key", clave], ["anthropic-version", this.Version]]
        if fallbacks = "default" {
            cuerpo["fallbacks"] := "default"
            encabezados.Push(["anthropic-beta", this.Beta])
        }
        return {url: this.Url, encabezados: encabezados, cuerpo: cuerpo}
    }

    ; Un content que no es una lista o un bloque text sin texto (falta o no es un string) dejan la respuesta mal formada.
    static Texto(estado, respuesta) {
        if estado != 200 {
            fallaApi := respuesta.Get("error", "")
            detalle := fallaApi is Map && !ClaveRechazada(estado) ? DetalleDelProveedor(fallaApi.Get("message", "")) : ""
            throw Error(MotivoHttp(estado) (detalle != "" ? ": " detalle : ""))
        }
        switch respuesta.Get("stop_reason", "") {
            case "refusal": throw Error("Claude no procesó el texto (refusal); quedó como estaba.")
            case "max_tokens": throw Error("La respuesta quedó cortada por max_tokens; el texto quedó como estaba.")
            case "model_context_window_exceeded":
                throw Error("La respuesta quedó cortada por la ventana de contexto del modelo (model_context_window_exceeded); el texto quedó como estaba.")
        }
        contenido := respuesta.Get("content", "")
        if !(contenido is Array)
            throw MalFormada("Anthropic", "content no es una lista")
        resultado := ""
        for bloque in contenido
            if bloque is Map && bloque.Get("type", "") == "text" {
                if !bloque.Has("text") || !(bloque["text"] is String)
                    throw MalFormada("Anthropic", "un bloque text sin texto")
                resultado .= bloque["text"]
            }
        if Trim(resultado, " `t`r`n") = ""
            throw Error("La respuesta llegó vacía; el texto quedó como estaba.")
        return resultado
    }
}

; API Responses de OpenAI. Todo lo que transforms supone de ella está en esta clase. Probado el 2026-11-24 con una
; clave real: un 200 trae object "response"; status fue completed, o incomplete con incomplete_details.reason
; max_output_tokens; los items message traen phase final_answer y los items reasoning no traen phase; una respuesta
; cortada en el mínimo de tokens puede traer solo un item reasoning, sin message; un modelo desconocido es un 404 con
; error.code model_not_found, y un 401 cita el comienzo y el final de la clave en error.message. Sale solo de la
; documentación (developers.openai.com, leída el 2026-11-23): la fase commentary, la parte refusal, que un mensaje sin
; phase también es final y los códigos de 429 por falta de crédito o límite de gasto. Si una prueba muestra otra cosa,
; se corrige acá y en el bloque de OpenAI de tests\probar.ps1.
class OpenAI {
    static Nombre := "OpenAI"
    static Url := "https://api.openai.com/v1/responses"
    ; Un 429 con este error.type o con uno de estos error.code es falta de crédito o límite de gasto: reintentar no
    ; sirve (de la documentación).
    static TipoSinCredito := "insufficient_quota"
    static CodigosSinCredito := ["credit_balance_exhausted", "project_spend_limit_exceeded",
        "organization_spend_limit_exceeded", "organization_usage_limit_exceeded"]
    ; Fase de los mensajes de la respuesta final, la que trajeron las respuestas probadas; un mensaje sin fase
    ; también lo es (229.md, inferido del esquema).
    static FaseFinal := "final_answer"

    ; max_output_tokens incluye el razonamiento. store: false evita que OpenAI guarde la respuesta (por defecto, 30 días).
    ; thinking y fallbacks no se usan.
    static Pedido(cfg, clave, texto) {
        cuerpo := Map(
            "model", NoVacio(cfg, "model"),
            "instructions", cfg["sistema"],
            "input", texto,
            "reasoning", Map("effort", NoVacio(cfg, "effort")),
            "max_output_tokens", EnteroPositivo(cfg, "max_tokens"),
            "store", Json.Falso)
        encabezados := [["Content-Type", "application/json"], ["Authorization", "Bearer " clave]]
        return {url: this.Url, encabezados: encabezados, cuerpo: cuerpo}
    }

    ; Solo se pega una respuesta con status "completed", escrito así. El texto es la concatenación de las partes
    ; output_text de los items message de la respuesta final, con phase final_answer o sin phase; no siempre está en
    ; output[0].content[0].
    ; Un mensaje con otra fase (el comentario intermedio, commentary, o una desconocida) no cuenta. Una parte refusal es
    ; un rechazo. Dejan la respuesta mal formada un output que no es una lista, un mensaje final cuyo content no es una
    ; lista (un string, null o falta) y una parte output_text sin texto (falta, null, vacío o no es un string).
    ; Los valores de la respuesta (status, el type de un item y de una parte) se comparan exactos: == y switch
    ; distinguen mayúsculas. status e incomplete_details.reason entran en el aviso como el mensaje del proveedor
    ; (DetalleDelProveedor).
    static Texto(estado, respuesta) {
        fallaApi := respuesta.Get("error", "")
        if !(fallaApi is Map)
            fallaApi := Map()
        detalle := DetalleDelProveedor(fallaApi.Get("message", ""))
        if estado != 200 {
            if estado = 429 && this.SinCredito(fallaApi)
                throw Error("OpenAI: la clave no tiene crédito o llegó a su límite de gasto (429). Cargalo o subí el límite en platform.openai.com.")
            if estado = 429
                throw Error("OpenAI pide esperar un momento: límite de pedidos por minuto (429); probá en un rato.")
            if ClaveRechazada(estado)
                detalle := ""
            throw Error("OpenAI: " MotivoHttp(estado) (detalle != "" ? ": " detalle : ""))
        }
        status := respuesta.Get("status", "")
        if status == "incomplete" {
            detalles := respuesta.Get("incomplete_details", "")
            motivo := detalles is Map ? DetalleDelProveedor(detalles.Get("reason", "")) : ""
            throw Error("La respuesta quedó incompleta" (motivo != "" ? " (" motivo ")" : "") "; el texto quedó como estaba.")
        }
        if status !== "completed"
            throw Error("OpenAI no completó la respuesta (status " DetalleDelProveedor(status) (detalle != "" ? ": " detalle : "") "); el texto quedó como estaba.")
        salida := respuesta.Get("output", "")
        if !(salida is Array)
            throw MalFormada("OpenAI", "output no es una lista")
        resultado := ""
        rechazo := false
        motivoMalFormada := ""
        for item in salida {
            if !(item is Map && item.Get("type", "") == "message" && this.EsFinal(item))
                continue
            contenido := item.Get("content", "")
            if !(contenido is Array) {
                motivoMalFormada := "un mensaje cuyo content no es una lista"
                continue
            }
            for parte in contenido
                if parte is Map
                    switch parte.Get("type", "") {
                        case "output_text":
                            texto := parte.Get("text", "")
                            if texto is String && texto != ""
                                resultado .= texto
                            else
                                motivoMalFormada := "una parte output_text sin texto"
                        case "refusal": rechazo := true
                    }
        }
        if rechazo
            throw Error("OpenAI no procesó el texto (refusal); quedó como estaba.")
        if motivoMalFormada != ""
            throw MalFormada("OpenAI", motivoMalFormada)
        if Trim(resultado, " `t`r`n") = ""
            throw Error("La respuesta llegó vacía; el texto quedó como estaba.")
        return resultado
    }

    ; Json.Load lee un phase null como "": cuenta como sin fase.
    static EsFinal(item) {
        fase := item.Get("phase", "")
        return fase == "" || fase == this.FaseFinal
    }

    static SinCredito(fallaApi) {
        if fallaApi.Get("type", "") == this.TipoSinCredito
            return true
        for codigo in this.CodigosSinCredito
            if fallaApi.Get("code", "") == codigo
                return true
        return false
    }
}

; El aviso de una respuesta que no tiene la forma que se espera del proveedor.
MalFormada(proveedor, motivo) => Error("La respuesta de " proveedor " llegó mal formada (" motivo "); el texto quedó como estaba.")

; Un texto del proveedor (el mensaje de error, status o incomplete_details.reason) tal como entra en el aviso, que es un
; tooltip: su primera línea, con cada clave que cite enmascarada (EnmascararClaves), cortada a DETALLE_MAXIMO
; caracteres. Un valor que no es un string no se muestra. Es una segunda defensa: con 401 y 403 el aviso no lleva el
; texto (ClaveRechazada).
DetalleDelProveedor(mensaje) {
    static DETALLE_MAXIMO := 160
    if !(mensaje is String) || Trim(mensaje, " `t`r`n") = ""
        return ""
    linea := EnmascararClaves(PrimeraLinea(mensaje))
    return StrLen(linea) > DETALLE_MAXIMO ? RTrim(SubStr(linea, 1, DETALLE_MAXIMO - 1)) "…" : linea
}

; Cambia por sk-*** cada clave que aparezca en texto, antes de que entre en un aviso, con dos reglas, en este orden:
; - una tira que empieza con sk-, sin una letra ni un dígito ASCII antes, y sigue con al menos 4 caracteres de
;   [A-Za-z0-9_*.-] (el * y el . son las formas en que un proveedor muestra una clave enmascarada). Una palabra como
;   task-update no cambia;
; - una clave pegada a lo que va antes, en cualquier lugar del texto: sk- seguido de 37 o más caracteres de
;   [A-Za-z0-9_-] entre los que hay un dígito y una mayúscula. Toda clave de los dos proveedores es más larga y tiene
;   los dos. Un nombre de modelo afinado común, como ft:gpt-6-luna:team:helpdesk-triage-classifier-v2:AbCd1234, no la
;   cumple; uno cuyo sufijo tiene una palabra que termina en sk, un guion y 37 o más de esos caracteres con un dígito y
;   una mayúscula, como helpdesk-Tier2-customer-support-escalation-classifier, sí: se rechaza como si tuviera una
;   clave, y la salida es otro sufijo. Agentic Manager usa esta misma regla para el mismo caso.
EnmascararClaves(texto) {
    texto := RegExReplace(texto, "(?<![A-Za-z0-9])sk-[A-Za-z0-9_*.-]{4,}", "sk-***")
    return RegExReplace(texto, "sk-(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]{37,}", "sk-***")
}

; Con una clave rechazada (401) o sin permiso (403) el aviso no lleva el mensaje del proveedor, que puede citar parte de
; la clave: queda solo el motivo de MotivoHttp.
ClaveRechazada(estado) => estado = 401 || estado = 403
