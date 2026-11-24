; Carga de la configuración que comparten transforms.ahk y tests\pedido-sin-red.ahk.

; Devuelve un Map nombre → configuración efectiva de cada transform de la carpeta raíz.
; config.local.ini, si existe, se fusiona con config.ini por clave: cada clave suya pisa la de config.ini en la sección
; del mismo nombre y una sección que solo existe en el local se agrega. Después cada transform pisa los valores de [general].
; Un transform cuyo prompt no se puede leer queda como el Error que lo impidió, para que lo informe quien lo use.
; Además de sus claves, cada configuración lleva transform (el nombre de la sección) y propias (el Map de las claves que
; la sección define ella misma, de config.ini o de config.local.ini), para que un aviso diga de dónde salió un valor.
LeerTransforms(raiz) {
    ini := LeerIni(raiz "\config.ini")
    if FileExist(raiz "\config.local.ini")
        for nombre, seccion in LeerIni(raiz "\config.local.ini") {
            if !ini.Has(nombre)
                ini[nombre] := Map()
            for k, v in seccion
                ini[nombre][k] := v
        }
    comun := RTrim(FileRead(raiz "\prompts\_comun.md", "UTF-8"), " `t`r`n")
    transforms := Map()
    for nombre, seccion in ini {
        if nombre = "general"
            continue
        cfg := ini["general"].Clone()
        for k, v in seccion
            cfg[k] := v
        cfg["transform"] := nombre
        cfg["propias"] := seccion
        try
            cfg["sistema"] := comun "`n`n" Trim(FileRead(raiz "\prompts\" cfg["prompt"], "UTF-8"), " `t`r`n")
        catch as e
            cfg := e
        transforms[nombre] := cfg
    }
    return transforms
}

; Recorta solo espacios y tabulaciones, que es lo que quita Trim sin segundo argumento; Leer-Ini de tests\probar.ps1
; recorta lo mismo. Una sección que aparece más de una vez en el archivo es una sola, como la lee Agentic Manager:
; quedan las claves de cada aparición y una clave repetida toma el valor de la última.
LeerIni(ruta) {
    ini := Map()
    seccion := ""
    loop parse FileRead(ruta, "UTF-8"), "`n", "`r" {
        l := Trim(A_LoopField)
        if l = "" || SubStr(l, 1, 1) = ";"
            continue
        if RegExMatch(l, "^\[(.+)\]$", &m) {
            seccion := m[1]
            if !ini.Has(seccion)
                ini[seccion] := Map()
        } else if seccion != "" && RegExMatch(l, "^([^=]+)=(.*)$", &m)
            ini[seccion][Trim(m[1])] := Trim(m[2])
    }
    return ini
}
