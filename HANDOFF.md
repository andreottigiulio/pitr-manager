# HANDOFF — pitr-manager

Documento per chi riprende il progetto (sviluppatore o agente). Descrive com'è fatto, cosa è stato verificato e cosa resta da fare.

## Stato

- Versione: **1.0.0** (prima release pubblica).
- File eseguibili: `pitr-manager.ps1` (GUI WPF, PowerShell 5.1) e `Avvia pitr-manager.cmd` (launcher ASCII).
- Verificati in sviluppo: parsing PowerShell, parsing XAML (`-CheckUI`), report in sola lettura (`-Report`), smoke test di rendering della GUI senza finestra (tutti gli elementi risolti, nessuna eccezione).
- **Non** verificati: resa visiva reale e azioni di scrittura (Abilita, Disabilita, Crea punto ORA) su un PC di destinazione. La macchina di sviluppo aveva meno di 20 GB liberi e nessun punto.

## Architettura

Un solo file PowerShell con quattro parti:

1. **Lettura PITR** — registro, attività pianificata, punti, VSS, WinRE, spazio, dominio/MDM, inattività.
2. **Diagnostica** — `Get-Diag` compone un oggetto; `Get-Verdict` produce livello (`ok`/`warn`/`bad`), titolo ed elenco problemi.
3. **Resa testo** — `Get-StateRows`, `Get-TaskLines`, `Get-IdleLines`, `Build-ReportText` (riusati da GUI, `-Report` e Copia report).
4. **GUI** — XAML incorporato, elementi risolti con `FindName`, handler collegati con `Add_Click`, aggiornamento su `ContentRendered`.

Flusso di avvio: `param` → costanti → funzioni → `-Report` (esce) → carica WPF → `-CheckUI` (esce) → autoelevazione UAC se non amministratore → finestra.

### Modalità speciali

- `-Report`: stampa il report in console ed esce. Sola lettura; funziona anche senza elevazione (alcune voci restano limitate: `vssadmin` e `powercfg /requests` richiedono admin).
- `-CheckUI`: parsa lo XAML e verifica il titolo, senza mostrare la finestra. Utile in CI o dopo modifiche alla UI.

### Autoelevazione

Se non admin, rilancia `powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "<percorso>"` con `-Verb RunAs`. Se l'UAC viene annullato mostra un MessageBox.

## Fatti non documentati usati dal tool

Tutti ricavati da `PITR.dll` / `RemoteRemediationCSP.dll` e verificati sul campo.

### Impostazioni

Chiave: `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR\Settings`

Valori `<Nome>_<Livello>` REG_DWORD, livelli in ordine di precedenza **GPO > CSP > UX > predefinito**:

| Nome | Significato |
|---|---|
| `Active` | 0/1, funzione attiva |
| `SnapshotInterval` | minuti fra i punti |
| `MaxTimespan` | minuti di conservazione |
| `MaxGlobalSize` | MB massimi (documentato 2048–51200) |
| `MaxCount` | numero massimo di punti |

Il tool **scrive sempre `_UX`** (come fa l'app Impostazioni) e segnala se un livello superiore vince. Non cancella altri livelli.

Predefiniti: intervallo 1440 min, conservazione 4320 min (72 h), spazio 2% del disco con minimo 2 GB e massimo 50 GB. Attivazione predefinita secondo Microsoft: Home/Pro non domain-joined e non MDM, volume di sistema ≥ 200 GB.

### Punti

Chiave: `...\PITR\Snapshots`, una sottochiave per punto con:

- `TimeUTC`: REG_BINARY di 8 byte, FILETIME UTC (→ `DateTime::FromFileTimeUtc`);
- `Id`: corrisponde a `Win32_ShadowCopy.ID`;
- `Build`, `Revision`.

Eliminazione: punti più vecchi della conservazione, limite VSS superato, spazio libero ≤ 20 GB, errori VSS (può eliminarli tutti). La pulizia avviene solo durante i run dell'attività.

### Attività

`\Microsoft\Windows\Setup\PITRTask`, azione COM handler con CLSID `{093CB270-C282-4C22-B2EA-7D2BF1C30BBF}`, `RunOnlyIfIdle = True`, trigger di avvio con ritardo 30 minuti, esecuzione limite breve; la prossima esecuzione viene ricalcolata dopo ogni run.

### Forzare un punto

`Get-ScheduledTask` → salva `RunOnlyIfIdle` → imposta `False` con `Set-ScheduledTask` → `Start-ScheduledTask` → attende che lo stato non sia più `Running` (max 180 s) → attende fino a 20 s l'eventuale comparsa del punto nel registro → **ripristina `RunOnlyIfIdle` in `finally`**. Il run manuale non richiede che il PC sia inattivo.

### Inattività

Euristica del tool: enumera le attività con `RunOnlyIfIdle` (esclusa PITRTask) e confronta `LastRunTime` con `LastBootUpTime`. Se il PC è acceso da ≥ 2 ore e nessuna è partita, segnala possibile blocco. `powercfg /requests` (solo admin) mostra chi tiene il sistema occupato. Non è un'API ufficiale di PITR.

### Presenza della funzione

Componente: CLSID `{093CB270-...}` → `InprocServer32` deve puntare a un file esistente; versione dal file. Attività presente o meno. La build da sola non è decisiva: la funzione arriva anche con aggiornamenti cumulativi. Stato: `ok` (entrambi), `partial` (uno solo), `none`.

### Ambiente

- WinRE: presenza di `C:\Windows\System32\Recovery\ReAgent.xml`; riparazione `reagentc /enable`.
- MDM: `dsregcmd /status` → `MdmUrl` non vuoto. Fallback registro: `EnrollmentState=1`, `ProviderID` non vuoto, UPN presente, escludendo le voci interne `Deploy Authority`, `Cloud Authority`, `Local Authority`. **Lezione appresa:** considerare solo `EnrollmentState` dà falsi positivi.

## Scelte tecniche

- PowerShell 5.1 + WPF in STA: zero dipendenze, presente su Windows 11.
- Scritture limitate a `Active_UX` e a `RunOnlyIfIdle` temporaneo; mai eliminazione di punti.
- GUI in italiano; date con `ToString('G')` (le stringhe PowerShell usano la cultura invariante, non quella dell'utente).
- File `.ps1` salvato **UTF-8 con BOM** (PowerShell 5.1 altrimenti legge male gli accenti); launcher `.cmd` in ASCII.
- Launcher con `-WindowStyle Hidden` per non lasciare console dietro la GUI.

## Come ripetere i test

```powershell
# Sintassi
$err=$null; $tok=$null
[void][System.Management.Automation.Language.Parser]::ParseFile('.\pitr-manager.ps1',[ref]$tok,[ref]$err)
if ($err.Count) { $err | ForEach-Object { "L$($_.Extent.StartLineNumber): $($_.Message)" } } else { 'PARSE OK' }

# XAML
powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\pitr-manager.ps1 -CheckUI

# Report (sola lettura, anche non elevato)
powershell -NoProfile -ExecutionPolicy Bypass -File .\pitr-manager.ps1 -Report
```

Smoke test di rendering senza mostrare la finestra: copia temporanea dello script con `if (-not (Test-Admin))` sostituito da `if ($false)` e `[void]$w.ShowDialog()` sostituito da un blocco che verifica che tutti i nomi XAML esistano, chiama `Get-Diag` e `Render-All`, stampa `GUI RENDER OK`.

## Limiti noti

- L'euristica di inattività può dare falsi negativi/positivi; non esiste un'API pubblica.
- Copre solo il volume di sistema (limite di PITR).
- In `-Report` senza admin mancano dettagli VSS e richieste di alimentazione.
- Usa valori di registro non documentati: un aggiornamento di Windows potrebbe cambiarli.
- Interfaccia solo in italiano; nessuna firma digitale (possibile avviso SmartScreen sui file scaricati).
- Nessun test automatico in CI.

## Pubblicazione

- Repository: `github.com/andreottigiulio/pitr-manager`.
- Release: tag `v1.0.0`, allegato `pitr-manager-v1.0.0.zip` (script + README + LICENSE).
- Provenienza da dichiarare: script sorgente, nessun binario compilato, nessuna telemetria.
- Licenza: PolyForm Noncommercial 1.0.0.

## Possibili passi successivi (non implementati)

- Modifica di intervallo/conservazione/spazio dalla GUI (con scelta esplicita del livello).
- Lettura del registro eventi TaskScheduler per l'esito dei singoli run.
- Localizzazione inglese.
- Firma del pacchetto e installer MSIX.
