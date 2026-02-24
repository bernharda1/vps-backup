# VPS Backup — backup/ README

Kurzbeschreibung
- Dieses Verzeichnis enthält das Backup-Skript `vps_backup.sh` und eine Beispiel-`.env`.
- Das Skript erstellt systemweite Snapshots (konfigurations- und dateibasiert), Docker-Metadaten und optional Docker-Volumes.

Verwendung
- Standard (volles Backup):
  sudo /home/dev/backup/vps_backup.sh

- Config-only (nur `/etc` + Metadaten):
  sudo /home/dev/backup/vps_backup.sh --mode=config

- LUKS-only (nur LUKS-Konfiguration + optional Keyfiles):
  sudo /home/dev/backup/vps_backup.sh --mode=luks

.env / Konfiguration
- Die Datei `backup/.env` kann benutzt werden, um Standardvariablen zu überschreiben oder zu erweitern. Beispiele:
  - `BACKUP_MODE=full|config|luks`
  - `COMPRESSOR=zstd|gzip|none` und `ZSTD_LEVEL`
  - `FINAL_BUNDLE_FORMAT=none|tar.gz|zip`
  - `DOCKER_VOLUME_MODE=none|names|all` und `DOCKER_VOLUMES_INCLUDE` (kommagetrennt oder newline)
  - `INCLUDE_LUKS_KEYFILES=1` (Achtung: sensible Daten!)
  - `RETENTION_DAYS`, `MIN_FREE_MB`
  - `REMOTE_ENABLED=1` und `REMOTE_TARGET` für `rsync`-Push

Erweiterte Exclude-Mechanismen
- In `backup/.env` kannst du zusätzliche Excludes setzen:
  - `ADD_EXCLUDE_PATTERNS`: Muster, die an `EXCLUDE_PATTERNS` angehängt werden (Komma- oder Newline-getrennt).
  - `ADD_EXPLICIT_EXCLUDES`: Muster, die an `EXPLICIT_EXCLUDES` angehängt werden (werden zuerst an `tar` übergeben).
  - `ADD_EXTRA_EXCLUDES`: weitere transient/pseudo-Pfade (wird ebenfalls gemerged).
  - `EXCLUDE_FILE`: Pfad zu einer Datei mit einem Pattern pro Zeile (Kommentare mittels `#` möglich).

Beispiel `.env`-Snippet
```
ADD_EXCLUDE_PATTERNS="/srv/*/cache, /.cache_custom"
ADD_EXPLICIT_EXCLUDES="/var/lib/docker/volumes"
EXCLUDE_FILE=/home/dev/backup/exclude-extra.txt
```

Tipps
- Testlauf ohne Änderungen: `sudo /home/dev/backup/vps_backup.sh --dry-run`
- Prüfe `report/BACKUP_CONTENT.log` im erzeugten Backup-Ordner für eine Inhaltsübersicht.
- Achte bei `INCLUDE_LUKS_KEYFILES=1` auf sichere Zielorte und Berechtigungen.

Git & Änderungen
- Wenn du möchtest, kann ich die Änderungen committen und ein Tag erstellen. Sag Bescheid.
