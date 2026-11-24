; Envoltorio de las pruebas del atajo: incluye transforms.ahk entero, deja que corra su arranque (carga la
; configuración y registra los atajos) y después cambia dos cosas: sustituye el transporte por TransportePrueba e
; instala un OnError. Sin el OnError, un error no previsto abriría el cuadro de diálogo de AutoHotkey, que nadie cierra
; en una corrida desatendida y que la prueba no ve. El OnError solo anota el error en errores.log, que Disparar de
; correr-pruebas.ps1 revisa después de cada atajo para hacer fallar la prueba, y devuelve 1, que evita el cuadro: el
; hilo que falló termina igual que sin él.
; Lo arranca correr-pruebas.ps1 con TRANSFORMS_PRUEBA_DIR apuntando a la carpeta de la corrida y
; TRANSFORMS_PRUEBA_PID con el proceso de la corrida: si ese proceso termina (se cierra su consola), el envoltorio
; también, para que los atajos con el transporte de prueba no queden pegando en las aplicaciones de la persona.
#Include %A_LineFile%\..\..\..\transforms.ahk
#Include %A_LineFile%\..\transporte-prueba.ahk

OnError((e, *) => (FileAppend(e.Message " (" e.What ", línea " e.Line ")`n", EnvGet("TRANSFORMS_PRUEBA_DIR") "\errores.log", "UTF-8-RAW"), 1))
Transporte.DefineProp("Crear", {Call: (*) => TransportePrueba()})
SetTimer(() => ProcessExist(EnvGet("TRANSFORMS_PRUEBA_PID")) || ExitApp(8), 500)
FileAppend("listo", EnvGet("TRANSFORMS_PRUEBA_DIR") "\listo", "UTF-8-RAW")
