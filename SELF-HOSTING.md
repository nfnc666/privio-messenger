# PRIVIO auf dem eigenen Windows-PC betreiben

Diese Anleitung bringt den PRIVIO-Server auf deinen eigenen Computer: Server,
Datenbank, Medien und Backups laufen lokal. Erreichbar ist er weltweit über
einen Cloudflare Tunnel, ohne Portfreigabe am Router und ohne feste IP. Es
fallen keine monatlichen Serverkosten an.

Alles liegt im Ordner `selfhost/`. Die Windows-Dateien zum Doppelklicken
liegen in `selfhost/windows/`.

> **Was „getestet“ hier heisst.** Am Ende dieser Datei (Abschnitt 11) steht
> genau, was automatisch und was echt ausprobiert wurde – und was nur auf
> deinem PC mit deinem iPhone und deinen Zugangsdaten geprüft werden kann.

---

## 1. Was du brauchst

| | |
| --- | --- |
| Windows 11 | ✓ (dein HP OMEN 30L reicht weit; die Grafikkarte wird nicht benutzt) |
| Docker Desktop | kostenlos für private Nutzung: <https://www.docker.com/products/docker-desktop/> – bei der Installation **„Use WSL 2“** wählen |
| Git für Windows | für Updates: <https://git-scm.com/download/win> |
| Cloudflare-Konto | kostenlos, nur für eine **dauerhafte** Adresse nötig |
| Eigene Domain | nur für eine dauerhafte Adresse nötig (z. B. `privio-deinname.ch`, ca. 10–15 CHF/Jahr) |

Speicher: rund 3 GB für die Programme, dazu deine Daten und Backups.
Arbeitsspeicher: im Leerlauf etwa 200–400 MB für alles zusammen; jeder Dienst
ist begrenzt (Datenbank und Server je höchstens 1 GB).

---

## 2. Ersteinrichtung

1. Docker Desktop installieren, PC neu starten, Docker Desktop öffnen und
   warten, bis unten links **„Engine running“** steht.
2. Das Repository herunterladen:
   `git clone https://github.com/nfnc666/privio-messenger.git` (oder als ZIP
   von GitHub – dann geht aber `UPDATE-PRIVIO.bat` nicht).
3. `selfhost\windows\INSTALL-PRIVIO.bat` doppelklicken.

Das Installationsprogramm

- prüft, ob Docker installiert ist, läuft und Linux-Container verwendet,
- baut Server und Dashboard (beim ersten Mal 5–15 Minuten),
- erzeugt **zufällige** Passwörter und Schlüssel in `selfhost\.env` und einen
  Backup-Schlüssel in `selfhost\secrets\backup-key.txt` – ein zweiter Lauf
  verändert diese nie,
- fragt, wie PRIVIO erreichbar sein soll (Abschnitt 3),
- startet alles und richtet den Autostart ein (Abschnitt 4),
- öffnet das Dashboard unter <http://127.0.0.1:8787>.

> **Wichtig:** Kopiere `selfhost\.env` und `selfhost\secrets\backup-key.txt`
> auf einen USB-Stick oder in einen Passwort-Manager. **Ohne den Backup-Schlüssel
> lässt sich kein Backup öffnen** – auch von dir nicht. Und `.env` enthält den
> Schlüssel, der die Zwei-Faktor-Geheimnisse in der Datenbank versiegelt.

---

## 3. Öffentliche HTTPS-Adresse (Cloudflare Tunnel)

Der Tunnel ist ein kleines Programm (`cloudflared`), das von deinem PC aus
eine **ausgehende** Verbindung zu Cloudflare aufbaut. Anfragen an deine
Adresse kommen über diese Verbindung herein. Darum braucht es keine
Portfreigabe am Router und keine feste IP, und es funktioniert über WLAN und
mobile Daten weltweit. HTTPS und WebSockets laufen darüber ohne weitere
Einstellung.

### Variante A – eigene Domain, dauerhafte Adresse (empfohlen)

1. Domain bei Cloudflare hinzufügen (<https://dash.cloudflare.com> → *Add a
   domain*) und die Nameserver beim Domain-Anbieter auf die von Cloudflare
   umstellen. Das kann ein paar Stunden dauern.
2. *Zero Trust* → *Networks* → *Tunnels* → *Create a tunnel* → Typ
   **Cloudflared** → Name z. B. `privio`.
3. Beim Schritt *Install connector* steht ein Befehl mit `--token eyJ…`. Diese
   lange Zeichenkette ist der **Tunnel-Token**. Kopieren – nicht den Befehl
   ausführen.
4. *Public Hostname* hinzufügen:
   - Subdomain: `api` · Domain: deine Domain
   - Service: Typ **HTTP**, URL **`server:8080`**
5. `INSTALL-PRIVIO.bat` erneut ausführen, **1** wählen, Token und
   `https://api.deine-domain.ch` eingeben. (Passwörter und Daten bleiben dabei
   unverändert.)

Diese Adresse ändert sich nie. Sie ist die, die in die iOS-App gebaut wird.

> `server:8080` ist der **einzige** Dienst, den der Tunnel erreichen kann.
> Datenbank und Dashboard liegen in Docker-Netzen, die der Tunnel nicht kennt
> – selbst ein falsch eingetragener Hostname bei Cloudflare kommt nicht an sie
> heran (Abschnitt 8).

### Variante B – Schnelltest ohne Konto und ohne Domain

`INSTALL-PRIVIO.bat`, Auswahl **2**. Das Dashboard zeigt danach eine Adresse
wie `https://zufaellige-woerter.trycloudflare.com`.

**Diese Adresse ändert sich bei jedem Neustart des Tunnels** (auch nach einem
Windows-Neustart). Eine iOS-App, die mit ihr gebaut wurde, verbindet sich danach
nicht mehr. Nur für einen ersten Test geeignet, nicht für TestFlight.

### Was Cloudflare dabei sieht – Datenschutz

Der Tunnel beendet die HTTPS-Verbindung **bei Cloudflare**. Cloudflare sieht
damit, was jeder Server-Betreiber sieht: welche IP-Adresse wann welche
Schnittstelle aufruft, wie gross die Anfragen sind, und die Anmelde-Tokens in
den Kopfzeilen.

**Was Cloudflare nicht sieht: Nachrichteninhalte.** Nachrichten, Gruppen- und
Kanalinhalte, Medien und Backups werden auf dem Gerät verschlüsselt, bevor sie
gesendet werden (Signal-Protokoll). Was durch den Tunnel läuft, ist für
Cloudflare genauso unlesbar wie für deinen Server. Die Ende-zu-Ende-
Verschlüsselung wird durch den Tunnel nicht geschwächt.

Ehrlich gesagt bleibt: Cloudflare ist ein US-Unternehmen und kennt die
Metadaten (wer, wann, wie viel). Das ist dieselbe Stellung, die Render bisher
hatte. Wer das nicht will, braucht später einen eigenen Server mit eigenem TLS
(Abschnitt 10). In den Cloudflare-Einstellungen gibt es nichts, was du für
PRIVIO einschalten musst; lass *WAF-Regeln, die Inhalte prüfen,* und *Email
Obfuscation* aus.

Der Server glaubt bei der Absender-IP nur dem Tunnel (`TRUSTED_PROXIES`). Wer
sich selbst eine falsche IP in die Kopfzeile schreibt, kann dadurch die
Begrenzung der Anmeldeversuche nicht umgehen.

---

## 4. Automatischer Start nach einem Windows-Neustart

Zwei Dinge sorgen dafür, und `INSTALL-PRIVIO.bat` richtet beide ein:

1. **Docker Desktop startet beim Anmelden** – über eine Verknüpfung im
   Autostart-Ordner. (Alternativ in Docker Desktop: *Settings → General →
   Start Docker Desktop when you sign in*.)
2. **Die PRIVIO-Container starten, sobald Docker läuft**
   (`restart: unless-stopped`). Ein abgestürzter Dienst wird ebenfalls sofort
   neu gestartet.

Abschalten: im Dashboard den Schalter **„Automatischer Start“** ausschalten.

> Docker Desktop startet erst, wenn du dich an Windows **anmeldest**. Soll der
> Server auch ohne Anmeldung laufen, stelle in Windows die automatische
> Anmeldung ein (`netplwiz`) – oder nutze später einen richtigen Server.

Ein Server, der zwar läuft, aber nicht mehr antwortet, wird vom Dashboard nach
drei fehlgeschlagenen Prüfungen (etwa 3 Minuten) neu gestartet.

---

## 5. Serververwaltung

| Datei | macht |
| --- | --- |
| `INSTALL-PRIVIO.bat` | Einrichtung; erneut ausführen, um die Tunnel-Art zu ändern |
| `START-PRIVIO.bat` | startet alles |
| `STOP-PRIVIO.bat` | hält Server, Datenbank und Tunnel an (das Dashboard bleibt) |
| `RESTART-PRIVIO.bat` | Neustart |
| `BACKUP-PRIVIO.bat` | verschlüsseltes Backup jetzt |
| `UPDATE-PRIVIO.bat` | Backup, neuester Stand von GitHub, neu bauen, neu starten |
| `OPEN-DASHBOARD.bat` | öffnet das Dashboard |
| `IMPORT-FROM-RENDER.bat` | übernimmt die alte Render-Datenbank (Abschnitt 9) |

### Das Dashboard – <http://127.0.0.1:8787>

Starten, Stoppen, Neustarten · öffentliche Adresse anzeigen und kopieren ·
Tunnel-Status und **ob der Server von aussen wirklich erreichbar ist** ·
Datenbank-Status · Anzahl Konten, Geräte, Sitzungen und offene Verbindungen ·
CPU und RAM je Dienst · Speicherverbrauch · Laufzeit · Fehlerprotokoll ·
Backups erstellen, prüfen, wiederherstellen · Updates · Autostart.

**Nur auf diesem PC erreichbar:** Der Port ist an `127.0.0.1` gebunden, das
Dashboard liegt in einem eigenen Docker-Netz, das der Tunnel nicht kennt, und
es beantwortet nur Anfragen, die sich an diesen PC richten. Eine fremde
Webseite in deinem Browser kann keinen Knopf darin drücken.

**Es zeigt nur Zahlen und Zustände.** Es gibt keine Funktion, die eine
Nachricht, einen Namen oder einen Schlüssel liest. Im Fehlerprotokoll stehen
nur Zeit, Stufe, Meldung und Fehlertext.

---

## 6. iOS-App über TestFlight (ohne Mac)

Gebaut wird auf GitHubs macOS-Rechnern mit dem vorhandenen Workflow
*„iOS signed build“* (`.github/workflows/ios-testflight.yml`). Die einmalige
Einrichtung der Apple-Zugangsdaten beschreibt `docs/ios-testflight.md`.

### Einmalig: GitHub Secrets

Im Repository: *Settings → Secrets and variables → Actions → New repository
secret*. Nie in eine Datei im Repository schreiben.

| Secret | woher |
| --- | --- |
| `APPSTORE_KEY_ID`, `APPSTORE_ISSUER_ID`, `APPSTORE_PRIVATE_KEY` | App Store Connect → *Users and Access* → *Integrations* → *App Store Connect API* (Rolle *App Manager*); `APPSTORE_PRIVATE_KEY` ist der **Inhalt** der `.p8`-Datei |
| `APPLE_TEAM_ID` | developer.apple.com → *Membership* |
| `IOS_DIST_CERT_P12_BASE64`, `IOS_DIST_CERT_PASSWORD`, `IOS_PROVISIONING_PROFILE_BASE64` | empfohlen: einmal den Workflow *„iOS signing setup“* laufen lassen, er erzeugt sie |

### Jeder Build

*Actions → iOS signed build → Run workflow*:

| Feld | Wert |
| --- | --- |
| Branch | `main` |
| api_url | **deine dauerhafte Adresse**, z. B. `https://api.deine-domain.ch` |
| upload | `yes` |
| bundle_id | `app.privio.privio` |
| build_number | leer lassen (zählt automatisch hoch) |
| xcode_version | leer lassen (der Workflow wählt das neueste Xcode, das Apple verlangt) |

**Neu:** Bevor eine Minute macOS-Zeit verbraucht wird, fragt der Workflow
`https://…/health` ab – von GitHubs Netz aus, also wie ein Handy unterwegs.
Antwortet dort kein gesunder PRIVIO-Server, bricht er mit einer klaren Meldung
ab. Eine `trycloudflare.com`-Adresse wird mit einer Warnung gekennzeichnet.
**Der PC muss also während des Builds laufen.**

Danach in App Store Connect die Frage zur Exportkontrolle beantworten; dann
erscheint der Build in der TestFlight-App auf deinem iPhone.

> Die Serveradresse ist in die App **eingebaut**. Wechselst du die Adresse,
> braucht es einen neuen Build.

---

## 7. Backups

- **Automatisch täglich** um `BACKUP_HOUR` Uhr (Standard 3 Uhr), wenn der PC
  läuft. Automatische Backups älter als `BACKUP_KEEP_DAYS` (Standard 14 Tage)
  werden gelöscht, **die drei neuesten bleiben immer**, von Hand erstellte nie
  automatisch.
- **Inhalt:** die ganze Datenbank (`pg_dump`) und der Medienordner, in einer
  Datei unter `selfhost\backups\`.
- **Verschlüsselt** mit [age](https://age-encryption.org) für den Schlüssel in
  `secrets\backup-key.txt`. Ohne ihn ist die Datei wertlos – für Fremde und für
  dich. Die `.env` ist absichtlich nicht im Backup.
- **Prüfen** (Dashboard → *Prüfen*): entschlüsselt die Datei vollständig,
  vergleicht die Prüfsumme der Datenbank und die Anzahl Mediendateien und lässt
  PostgreSQL die Sicherung lesen. Verändert nichts.
- **Wiederherstellen** (Dashboard → *Wiederherstellen*, Bestätigung durch
  Eintippen von `WIEDERHERSTELLEN`): prüft zuerst, **sichert dann den jetzigen
  Stand**, hält den Server an, spielt die Datenbank in **einer Transaktion**
  zurück (ganz oder gar nicht), ersetzt die Medien und startet den Server.

Kopiere ab und zu Backups auf ein anderes Laufwerk oder in einen Cloud-Ordner –
sie sind verschlüsselt, das ist unbedenklich. Ein Backup nur auf demselben PC
schützt nicht vor einem Festplattenschaden.

---

## 8. Sicherheit – was eingebaut ist

- **Ende-zu-Ende-Verschlüsselung unverändert.** Am Server und an der App wurde
  dafür nichts geändert; der Server sieht weiterhin nur Ciphertext.
- **Drei getrennte Docker-Netze:** `data` (Datenbank ↔ Server, *ohne*
  Internetzugang), `edge` (Server ↔ Tunnel), `admin` (nur das Dashboard). Kein
  Port der Datenbank oder des Servers ist nach aussen geöffnet.
- **Minimale Rechte:** alle Container ohne Linux-Capabilities ausser den
  nötigsten, `no-new-privileges`, der Server mit schreibgeschütztem
  Dateisystem und als normaler Benutzer, Speicher- und CPU-Grenzen.
- **Secrets:** zufällig erzeugt, nur in `selfhost\.env` (nicht im Git), der
  Tunnel-Token wird nicht auf der Befehlszeile übergeben.
- **Rate Limiting / Brute-Force:** die vorhandenen Grenzen des Servers (z. B.
  10 Anmeldeversuche pro 5 Minuten und Adresse) – jetzt mit der **echten**
  Adresse hinter dem Tunnel (`TRUSTED_PROXIES`). Vorher hätte sich hinter
  Cloudflare jeder Angreifer pro Versuch eine neue Adresse ausdenken können.
- **Keine Entwickleroptionen:** `NODE_ENV=production`; der Server verweigert
  dann z. B. den SMS-Testmodus.
- **Abhängigkeiten:** `npm audit` wurde ausgeführt, Lücken in fastify, ws und
  fast-uri behoben (siehe Abschnitt 11 zu zod).
- **Protokolle:** Der Server protokolliert keine Inhalte, keine IP-Adressen und
  keine User-Agents. Docker begrenzt die Protokolle auf 30 MB je Dienst.

---

## 9. Umzug von Render

`IMPORT-FROM-RENDER.bat` übernimmt die Datenbank:

1. Render-Dashboard → deine Datenbank → *Connect* → **External Database URL**
   kopieren (`postgresql://…`).
2. `IMPORT-FROM-RENDER.bat` ausführen und die Adresse einfügen.

Was passiert: Die Render-Datenbank wird **nur gelesen** (`pg_dump`), dort wird
nichts verändert. Dann wird geprüft, ob es wirklich eine PRIVIO-Datenbank ist,
**der jetzige Stand hier gesichert**, und die Daten werden in einer Transaktion
übernommen. Der Render-Dienst wird nicht angehalten und nicht gelöscht – das
entscheidest du selbst, wenn hier alles läuft.

Hinweise:

- **Medien** (Anhänge) werden nicht übernommen. Render bietet keinen Zugriff
  von aussen auf die Disk, und Anhänge laufen ohnehin nach 30 Tagen ab.
- Deine bisherige **kostenlose** Render-Datenbank ist laut Render-Konto nicht
  mehr vorhanden (Ablauf der Gratisphase). Dann gibt es nichts zu übernehmen,
  und die Konten müssen neu angelegt werden.
- Nach dem Umzug braucht es einen neuen iOS-Build mit der neuen Adresse.

---

## 10. Später auf einen Server in der Schweiz oder der EU

Nichts hier ist an Windows gebunden. Auf einem Linux-Server (z. B. bei Infomaniak,
Exoscale oder Hetzner) mit Docker:

1. Repository klonen, `selfhost/.env` und `selfhost/secrets/backup-key.txt`
   vom PC dorthin kopieren.
2. `cd selfhost && docker compose up -d`.
3. Das neueste Backup in `selfhost/backups/` legen und im Dashboard (per
   SSH-Tunnel: `ssh -L 8787:127.0.0.1:8787 server`) wiederherstellen.
4. Entweder denselben Cloudflare-Tunnel-Token verwenden (die Adresse bleibt
   gleich, die App muss nicht neu gebaut werden) – oder einen eigenen Reverse
   Proxy mit TLS davorsetzen und `TRUSTED_PROXIES` auf dessen Adresse setzen
   (`docs/deployment.md`, Abschnitt 5).

---

## 11. Was getestet ist – und was nicht

**Automatisch getestet (läuft in der CI):**
46 Tests für das Dashboard (Backup, Verschlüsselung, beschädigte Backups,
Wiederherstellung, Update mit Rücknahme, Zugriffsschutz, Zähler,
Protokollfilter), 3 neue Server-Tests zur Absender-Adresse hinter dem Tunnel,
der Test für die Adressprüfung im iOS-Workflow, die Gültigkeit der
Compose-Datei. Die bestehenden 579 Server-Tests laufen weiter (2 brauchen
Internet und schlagen ohne fehl).

**Echt ausprobiert, mit dem echten Stack in Docker (Linux, nicht Windows):**
Start aller Dienste mit Healthchecks · Registrierung, Anmeldung, falsches
Passwort, Schlüsselabruf, Nachricht senden, Weckruf über WebSocket, Abholen,
Löschen nach Bestätigung, Konto löschen (`selfhost/test/smoke.mjs`) ·
Datenbank aus dem Tunnel-Netz nicht erreichbar, Dashboard aus dem Tunnel-Netz
nicht erreichbar, Datenbank ohne Internet · Dashboard lehnt fremde Hosts und
fremde Anfragen ab · verschlüsseltes Backup, Prüfung, Wiederherstellung (alter
Stand kommt zurück, Server funktioniert danach) · Absturz des Servers und der
Datenbank: automatischer Neustart · kompletter Neustart: alle Daten noch da ·
Übernahme aus einer simulierten alten Datenbank.

**TURN-Server für Anrufe, echt ausprobiert** (Container aus genau dieser
Compose-Datei, coturn 4.6.2, Testclient `turnutils_uclient`): Zugangsdaten,
die der Privio-Server selbst erzeugt, werden angenommen · ein falscher
Schlüssel und abgelaufene Zugangsdaten werden abgelehnt · Weiterleitung an eine
Adresse im privaten Netz wird mit „403 Forbidden IP“ verweigert · kein Log.
11 Tests prüfen Einrichtung und Compose-Regeln; jede Regel wurde einmal
absichtlich gebrochen und der Test wurde rot.

**Nicht getestet – braucht deinen PC, dein iPhone oder deine Zugangsdaten:**

- Die `.bat`-Dateien unter echtem Windows (geschrieben und geprüft, aber kein
  Windows verfügbar).
- Cloudflare Tunnel (die Testumgebung hat keinen direkten Internetzugang).
- Zugriff über mobile Daten.
- Ein echter Anruf über den TURN-Server zwischen zwei Handys, die
  Portfreigaben an deinem Router und Docker Desktop unter Windows mit
  veröffentlichten UDP-Ports.
- Push-Benachrichtigungen (brauchen deinen APNs-Schlüssel).
- Ein TestFlight-Build gegen diesen Server und die App auf dem iPhone.
- Die Übernahme aus Render selbst.

---

## Anrufe – eigener TURN-Server

Zwei Handys in verschiedenen Netzen (zum Beispiel eins im WLAN, eins im
Mobilfunk) erreichen sich fast nie direkt. Ein **TURN-Server** leitet dann die
Sprache und das Bild weiter. Ohne ihn klappen Anrufe nur, wenn beide im selben
WLAN sind.

Der TURN-Server läuft als eigener Container (`privio-turn`) auf deinem PC.
Fremde Server sind nicht beteiligt. Der Anruf ist Ende-zu-Ende verschlüsselt
(DTLS-SRTP), der TURN-Server leitet nur weiter und kann nichts mithören. Er
sieht aber die IP-Adressen beider Handys. Deshalb läuft er bei dir und nicht
bei jemand anderem, und er schreibt **kein Protokoll**.

**Einrichten, einmalig:**

1. **Am Router Ports freigeben** (Portweiterleitung / „Freigaben“) auf die
   Heimnetz-Adresse dieses PCs:

   | Protokoll | Port(s) |
   | --- | --- |
   | UDP | 3478 |
   | TCP | 3478 |
   | UDP | 49160–49200 |

   Bei der FRITZ!Box: *Internet → Freigaben → Gerät für Freigaben hinzufügen*,
   diesen PC wählen, dann *Neue Freigabe → Portfreigabe* für jede Zeile.
2. **Windows-Firewall:** Fragt Windows beim ersten Start nach „Docker Desktop
   Backend“, *Zugriff zulassen* für **private und öffentliche** Netzwerke.
3. **`SETUP-CALLS.bat`** doppelklicken und die **öffentliche IPv4-Adresse**
   deines Anschlusses eingeben (steht im Router, bei der FRITZ!Box unter
   *Übersicht*). Das Skript erzeugt einen Schlüssel, schreibt ihn nach
   `selfhost\turn.env` und startet TURN-Server und Server neu.

**Was eingebaut ist:**

* Zugangsdaten sind nur 12 Stunden gültig und werden vom Server mit dem
  gemeinsamen Schlüssel signiert. Ohne gültige Zugangsdaten leitet der
  TURN-Server nichts weiter. So wird er nicht zum offenen Relay für andere.
* Er leitet **nie in private Netze** (10.x, 172.16–31.x, 192.168.x, 127.x und
  andere). Über ihn kommt also niemand in dein Heimnetz.
* Kein Log, keine Verwaltungskonsole, eigenes Docker-Netz ohne Zugang zur
  Datenbank.
* `selfhost\turn.env` enthält ein Geheimnis. Sie wird nie committet
  (`.gitignore`) und gehört wie `selfhost\.env` in deine Sicherung.

**Grenzen:**

* Die meisten Heimanschlüsse bekommen **regelmäßig eine neue IP-Adresse**.
  Dann `SETUP-CALLS.bat` erneut ausführen, der Schlüssel bleibt gleich. Laufende
  Anrufe brechen dabei ab, die App holt die neue Adresse beim nächsten Start.
* Hat dein Anschluss **keine eigene öffentliche IPv4-Adresse** (DS-Lite,
  CGNAT, häufig bei Glasfaser und Kabel), kann von aussen niemand den PC
  erreichen. Die Router-Oberfläche zeigt dann eine Adresse wie `100.64.x.x`
  oder nur IPv6. Das Skript lehnt solche Adressen ab. Abhilfe ist eine echte
  IPv4 beim Anbieter oder ein kleiner Server im Internet (Abschnitt 10).
* Gleichzeitig sind etwa 20 weitergeleitete Anrufe möglich (41 Relay-Ports).

## 12. Fehlerbehebung

| Problem | Lösung |
| --- | --- |
| „Docker ist nicht installiert“ | Docker Desktop installieren (WSL 2), PC neu starten |
| „Docker antwortet nicht“ | Docker Desktop öffnen, auf „Engine running“ warten |
| „Windows-Container-Modus“ | Rechtsklick auf das Docker-Symbol → *Switch to Linux containers* |
| Dashboard zeigt „Störung“ | Fehlerprotokoll im Dashboard ansehen; *Neu starten* |
| Tunnel „Angehalten“ oder „Verbindet …“ | Token prüfen (`INSTALL-PRIVIO.bat` erneut, Auswahl 1); Internet des PCs prüfen |
| „Von aussen erreichbar: Nein“ | in Cloudflare beim Public Hostname muss **HTTP** und **`server:8080`** stehen |
| App verbindet nicht | stimmt die Adresse im Build mit der im Dashboard überein? Eine `trycloudflare.com`-Adresse ist nach jedem Neustart eine andere |
| iOS-Workflow: „did not answer“ | PC eingeschaltet? Dashboard: Server läuft und von aussen erreichbar? |
| Port 8787 belegt | in `selfhost\.env` `MANAGER_PORT=8788` setzen, `RESTART-PRIVIO.bat` |
| Backup lässt sich nicht öffnen | es braucht genau die `secrets\backup-key.txt` der Installation, die es erstellt hat |
| Anrufe gehen nur im selben WLAN | `SETUP-CALLS.bat` ausgeführt? Portfreigaben im Router? Stimmt die IP-Adresse noch (ändert sich oft)? |
| Alles von vorn | `docker compose down` im Ordner `selfhost` hält an, **ohne** Daten zu löschen. Daten löschen nur mit `docker compose down -v` – vorher Backup! |
