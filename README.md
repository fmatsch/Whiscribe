# Whiscribe

Menüleisten-App für macOS: Meeting mit einem Klick aufnehmen und live mit Whisper transkribieren – komplett lokal.

**Projektseite:** https://fmatsch.ist/Whiscribe/

## Download
Neueste Version unter [Releases](https://github.com/fmatsch/Whiscribe/releases/latest) → `Whiscribe.zip` entpacken und in *Programme* ziehen.
Voraussetzungen: macOS 26 oder neuer, Apple Silicon.

Die App ist nicht notarisiert. Beim ersten Öffnen deshalb **Rechtsklick › Öffnen** – oder im Terminal:
```bash
xattr -dr com.apple.quarantine /Applications/Whiscribe.app
```

## Bedienung

1. Auf das Wellen-Symbol in der Menüleiste klicken → **Aufnahme starten** (oder überall **⌃⌥⌘R**).
   Beim ersten Mal wird der Speicherordner abgefragt.
2. Das Transkript erscheint live im Menü bzw. im Fenster **Live-Transkript**.
3. **Aufnahme beenden** – der Rest wird fertig transkribiert.

Pro Meeting entsteht ein Ordner `JJJJ-MM-TT HH.MM Meeting/` mit
- `Aufnahme.m4a` – die gewählte Tonquelle (Mikrofon und/oder Systemaudio)
- `Transkript.md` – mit Zeitstempeln, wird laufend geschrieben

## Updates
Whiscribe sucht beim Start und danach täglich auf GitHub nach einer neuen Version. Ist eine da, erscheint im Menü **Update verfügbar** → **Installieren**: Die App lädt die neue Version, prüft Signatur und Version, ersetzt sich selbst und startet neu. Während einer Aufnahme wird nichts installiert. Abschaltbar in den Einstellungen (dort auch **Jetzt prüfen**).

## Einstellungen
- Speicherordner
- Tonquelle – auch direkt im Menü wählbar:
  - **Mikrofon + Systemaudio** – du und die anderen Teilnehmer (Standard)
  - **Nur Mikrofon**
  - **Nur Systemaudio** – nur der Ton vom Mac, z. B. aus Teams, Zoom oder Meet
- **Ton von:** alle Apps oder nur eine bestimmte App (z. B. Microsoft Teams). Dann bleiben Benachrichtigungen, Musik usw. draußen; Hilfsprozesse wie die Teams-WebView werden automatisch mit erfasst.
- Gesprochene Sprache – auch direkt im Menü wählbar (Standard: Deutsch)
- Whisper-Modell: Download direkt in der App oder eigene `ggml-*.bin` wählen
  (Modelle liegen in `~/Library/Application Support/Whiscribe/Models`)

## Berechtigungen
Beim ersten Start fragt macOS nach **Mikrofon** und **Systemaudio-Aufnahme**. Beides erlauben. Bei „Nur Systemaudio“ wird kein Mikrofonzugriff benötigt.

## Bauen
```bash
brew install whisper-cpp
./build.sh            # → dist/Whiscribe.app
```
Die whisper.cpp/ggml-Bibliotheken werden ins Bundle kopiert. Die Build-Artefakte landen in `~/Library/Caches/Whiscribe/build` (außerhalb des Projektordners).

Selbsttest ohne Mikrofon:
```bash
dist/Whiscribe.app/Contents/MacOS/Whiscribe --selftest <modell.bin> <audio.wav> de
```

## Lizenz
Apache 2.0. Die App bündelt [whisper.cpp und ggml](https://github.com/ggml-org/whisper.cpp) (MIT) sowie libomp (Apache 2.0 mit LLVM-Ausnahme).
