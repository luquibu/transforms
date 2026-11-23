; Envoltorio de las pruebas del atajo: incluye transforms.ahk entero, deja que corra su arranque (carga la
; configuración y registra los atajos) y después solo sustituye el transporte por TransportePrueba.
; Lo arranca correr-pruebas.ps1 con TRANSFORMS_PRUEBA_DIR apuntando a la carpeta de la corrida.
#Include %A_LineFile%\..\..\..\transforms.ahk
#Include %A_LineFile%\..\transporte-prueba.ahk

; Un error no previsto queda registrado en lugar de abrir un cuadro de diálogo que nadie cierra.
OnError((e, *) => (FileAppend(e.Message " (" e.What ", línea " e.Line ")`n", EnvGet("TRANSFORMS_PRUEBA_DIR") "\errores.log", "UTF-8-RAW"), 1))
Transporte.DefineProp("Crear", {Call: (*) => TransportePrueba()})
FileAppend("listo", EnvGet("TRANSFORMS_PRUEBA_DIR") "\listo", "UTF-8-RAW")
