# Privio — Leitlinie für jede Arbeit an diesem Repository

## Wofür Privio steht

**Maximaler Datenschutz und maximale Privatsphäre.** Das ist der Maßstab für
jede Entscheidung, vor Komfort und vor Funktionsumfang.

Das Ziel ist ein Messenger auf dem Sicherheitsniveau, das Behörden und Militär
für vertrauliche Kommunikation verlangen. Vorbild ist **Wickr Me**, nur mit mehr
Funktionen. „Militärisch“ ist dabei ein Anspruch an die Umsetzung, kein
Etikett: Er wird durch geprüfte Protokolle, möglichst wenig Metadaten und
ehrliche Aussagen erreicht. Ohne Nachweis steht er in keinem App-Text und in
keinem Marketing.

Daraus folgt bei jeder Funktion:

* **Der Server darf keinen Klartext privater Nachrichten sehen.** Gruppen- und
  Kanalinhalte werden auf dem Gerät versiegelt.
* **Keine eigene Kryptografie.** Nur etablierte, geprüfte Bibliotheken und
  Protokolle (Signal-Protokoll, libsodium und Ähnliches).
* **So wenig Metadaten wie möglich.** Wer eine neue Spalte, ein Log oder einen
  Zähler einführt, begründet ihn. `server/test/schema.test.ts` verweigert jede
  lesbare Spalte ohne Begründung, und das bleibt so.
* **Keine Pflicht zu Telefonnummer oder E-Mail.** Ein Konto ist ein
  Benutzername.
* **Keine Klartext-Ausnahmen.** Bots wurden entfernt (Migration 043), weil
  Bot-Chats die einzige Stelle waren, an der der Server Nachrichten lesen
  konnte. Eine neue Funktion, die das bräuchte, kommt nicht hinein. Sollte es
  je eine Ausnahme geben, sagt die App es sichtbar vor der ersten Nachricht.
* **Löschen heißt löschen.** Kontolöschung und Duress-Wipe entfernen alles, was
  der Server über die Person hält.

## Bekannte Lücken auf dem Weg dorthin

Stand dieser Datei, Details in `docs/metadata-privacy-review.md`:

* **Sealed Sender für Einzelchats, in Gruppen erst gebaut, nichts davon auf
  echten Geräten bestätigt.** Server, libsignal aus dem Quellcode und App-Seite
  sind da (`docs/sealed-sender.md`). Aktiv nur, wenn der Server seine
  Sealed-Sender-Schlüssel hat. Gruppen gehen versiegelt nur, wenn der Absender
  den Profilschlüssel jedes Mitglieds hat; Ankündigungen des Timers, die erste
  Nachricht eines Chats und Kopien an eigene Geräte im Einzelchat nennen den
  Absender weiterhin. Beworben wird nur Einzelchat, und erst nach der
  Bestätigung auf echten Geräten; Gruppen erst nach eigener Bestätigung.
* **„Einmal ansehen“ nur für Fotos, noch nicht auf echten Geräten bestätigt**
  (`docs/view-once.md`). Ein Bildschirmfoto verhindert sie nur auf Android;
  eine zweite Kamera nirgends. Mehr wird nicht versprochen.

## Feste Regeln

* Kein Deployment, keine Veröffentlichung, kein Upload, keine kostenpflichtigen
  Einstellungen ohne ausdrücklichen Auftrag. Der Nutzer drückt Deploy und Merge.
* Keine Zugangsdaten, Gerätetokens, Signierschlüssel oder Secrets in Code,
  Commits, Logs oder öffentlichen Artefakten. Bestehendes Signing beibehalten.
* Keine Tests deaktivieren und keine Sicherheitsprüfungen abschwächen.
* Keine Datenbank zurücksetzen, keine angewandte Migration umbenennen, keine
  produktiven Daten verändern.
* Keine eigenmächtige Lizenzumstellung.
* Berichte auf Deutsch, und klar getrennt: implementiert, automatisch getestet,
  kompiliert, auf echten Geräten bestätigt.

## Arbeitsweise

* App: einmal `app/scripts/build_libsignal.sh host` und
  `app/scripts/build_tor.sh host`, dann
  `cd app && flutter analyze && flutter test` (Flutter liegt unter
  `/opt/flutter/bin`). Der Analyzer bricht schon bei `info` ab. libsignal wird
  nie heruntergeladen, nur aus dem Quellcode gebaut
  (`app/third_party/libsignal_dart/PRIVIO_VENDORING.md`).
  Übersetzungen: `flutter gen-l10n`, danach muss `l10n-missing.json` `{}` sein.
  Neue Texte immer in allen fünf Sprachen (EN/DE/ES/FR/IT).
* Kein `dart format` auf bestehende Dateien: Der Formatierer hier formatiert
  ganze Dateien anders als das Repository.
* App gegen den echten Server: `app/scripts/test_against_server.sh`. Ein
  nachgebauter Server im Test sagt nur, was sein Autor glaubte. Wer eine
  Antwort des Servers neu liest oder ändert, prüft sie hier.
* Server: `TEST_DATABASE_URL=postgres://postgres:postgres@localhost:5432/privio_test
  npm --workspace server test`.
* Eine Regel gilt erst als getestet, wenn sie einmal absichtlich gebrochen wurde
  und der passende Test rot wurde.
* Beispiel- und Testdaten sind neutral (z. B. `PrivioNews`), keine Namen
  anderer Projekte.
