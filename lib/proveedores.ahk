; Lo propio de cada proveedor: adónde va el pedido, con qué encabezados y cuerpo, y cómo se lee la respuesta.
; tests\probar.ps1 arma el mismo pedido para probar los prompts: un cambio en el cuerpo o en los encabezados va en los dos.
; Cada clase expone Pedido(cfg, clave, texto), que devuelve {url, encabezados, cuerpo}, y Texto(estado, respuesta),
; que devuelve el texto para pegar o lanza un Error con el motivo.

class Anthropic {
    static Url := "https://api.anthropic.com/v1/messages"
    static Version := "2026-10-21"
    static Beta := "server-side-fallback-2026-07-01"

    ; thinking: auto no manda el campo; los demás mandan {type: "<valor>"}.
    ; fallbacks: default manda fallbacks: "default" y el encabezado de su beta; off no manda ninguno de los dos.
    static Pedido(cfg, clave, texto) {
        thinking := ValorDe(cfg, "thinking", ["auto", "adaptive", "between_tools", "disabled"])
        fallbacks := ValorDe(cfg, "fallbacks", ["default", "off"])
        cuerpo := Map(
            "model", cfg["model"],
            "max_tokens", Integer(cfg["max_tokens"]),
            "output_config", Map("effort", cfg["effort"]),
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

    static Texto(estado, respuesta) {
        if estado != 200 {
            fallaApi := respuesta.Get("error", "")
            detalle := fallaApi is Map ? fallaApi.Get("message", "") : ""
            throw Error(MotivoHttp(estado) (detalle != "" ? ": " detalle : ""))
        }
        switch respuesta.Get("stop_reason", "") {
            case "refusal": throw Error("Claude no procesó el texto (refusal); quedó como estaba.")
            case "max_tokens": throw Error("La respuesta quedó cortada por max_tokens; el texto quedó como estaba.")
        }
        resultado := ""
        for bloque in respuesta.Get("content", [])
            if bloque is Map && bloque.Get("type", "") = "text"
                resultado .= bloque["text"]
        if Trim(resultado, " `t`r`n") = ""
            throw Error("La respuesta llegó vacía; el texto quedó como estaba.")
        return resultado
    }
}
