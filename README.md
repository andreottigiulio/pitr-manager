# pitr-manager

Strumento portatile per **Windows 11** che diagnostica e controlla il **Ripristino temporizzato** (*Point-in-time restore*, PITR): spiega perché i punti non vengono creati, permette di abilitare o disabilitare la funzione e di creare subito un punto.

Interfaccia grafica in italiano, nessuna installazione, nessuna telemetria.

## Requisiti

- Windows 11 24H2 (build 26100.8737+) o 25H2 (build 26200.8737+) con la funzione PITR installata. Se manca, lo strumento lo segnala.
- PowerShell 5.1 (incluso in Windows).
- Privilegi di amministratore: l'app li richiede da sola tramite l'UAC.

## Avvio

1. Scarica la release e scompatta la cartella (oppure clona il repository).
2. Tieni `Avvia pitr-manager.cmd` e `pitr-manager.ps1` nella stessa cartella.
3. Doppio clic su `Avvia pitr-manager.cmd` e conferma l'UAC.

Si apre la finestra con il verdetto colorato in alto e tutte le sezioni.

## Cosa mostra

| Sezione | Contenuto |
|---|---|
| Stato | edizione/build di Windows, presenza della funzione, `Active` effettivo con provenienza (GPO / MDM-CSP / Impostazioni / predefinito), intervallo, conservazione, spazio massimo, valori presenti nel registro |
| Punti di ripristino | elenco dal più recente: data, età, ID, build, riscontro tra le copie shadow VSS |
| Attività PITRTask | stato, ultima e prossima esecuzione, risultato, trigger, attesa di inattività, esecuzioni perse |
| Inattività | se Windows ha considerato il PC inattivo da questo avvio e le richieste di alimentazione (`powercfg /requests`) |
| Spazio e ambiente | spazio libero (soglia 20 GB), volume di sistema (soglia 200 GB), dominio/MDM, servizi VSS, WinRE |

## Pulsanti

- **Aggiorna** — rilegge tutto (anche con F5).
- **Abilita** / **Disabilita** — scrivono l'impostazione del ripristino temporizzato. I punti esistenti non vengono mai eliminati.
- **Crea punto ORA** — esegue l'attività PITRTask ignorando l'inattività per una sola esecuzione, poi ripristina l'impostazione originale.
- **Avvia attività** — avvia PITRTask così com'è (se il PC non è inattivo resta in attesa).
- **Controlla inattività** — rilegge inattività e richieste di alimentazione.
- **Apri Impostazioni** — apre Impostazioni > Sistema > Ripristino.
- **Copia report** — copia negli appunti il report completo, utile per assistenza.

## Perché i punti non vengono creati

Windows crea un punto solo quando considera il PC **inattivo** (circa 30 minuti dopo l'avvio, quando l'intervallo è scaduto, subito dopo l'attivazione se non c'è un punto recente). Le cause più comuni:

- **spazio libero ≤ 20 GB**: Windows elimina i punti; lo strumento lo evidenzia in rosso;
- PC mai considerato inattivo (una richiesta di alimentazione tiene il sistema occupato);
- funzione spenta, oppure un criterio GPO/CSP che vince sull'impostazione delle Impostazioni;
- funzione assente o installazione incompleta, attività `PITRTask` mancante o disabilitata;
- WinRE assente: i punti esisterebbero ma non sarebbero ripristinabili.

## Note

- Il ripristino avviene **solo da WinRE**; PITR non è un backup.
- I valori sotto `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR` non sono documentati: sono ricavati dai binari di Windows e verificati sul campo (vedi [HANDOFF.md](HANDOFF.md)).
- Lo strumento non elimina mai punti di ripristino.
- Report in console per diagnostica (sola lettura, funziona anche senza elevazione):
  `powershell -ExecutionPolicy Bypass -File .\pitr-manager.ps1 -Report`

## Domande frequenti

**Windows blocca i file scaricati?** Tasto destro sul file > Proprietà > Sblocca, oppure scompatta con Esplora file dopo aver rimosso il blocco dallo ZIP.

**La finestra non si apre?** Assicurati che `pitr-manager.ps1` e `Avvia pitr-manager.cmd` siano nella stessa cartella e rispondi Sì all'UAC.

## Licenza

[PolyForm Noncommercial 1.0.0](LICENSE) — uso non commerciale.

Required Notice: Copyright 2026 andreottigiulio.

## Provenienza

Script PowerShell sorgente, nessun binario compilato, nessuna telemetria.
