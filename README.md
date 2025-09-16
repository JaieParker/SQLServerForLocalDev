# MSSQL Dev Docker Environment (Initializer)

This repository contains a PowerShell script `Initialize-MssqlDockerDev.ps1` that scaffolds a full SQL Server on Linux Developer edition environment with Docker Compose, persistent volumes, optional replication, and tempdb + default path tuning.

## Contents
| File | Purpose |
|------|---------|
| `Initialize-MssqlDockerDev.ps1` | Main generator script (creates project folder, compose, Dockerfile, init SQL) |
| `SqlServerDocker-compose.yml` | Legacy/simple compose example (no build, no systemdb persistence) |
| `SQLDockerSetup.ps1` | Legacy ad‑hoc run example (kept for reference) |

## Generated Structure (example)
```
<Root>\mssql-dev\
    .env
    docker-compose.yml
    mssql\
        Dockerfile
        entrypoint.sh
        init\
            10-set-default-paths.sql
            20-configure-tempdb.sql
            30-create-sample-db.sql (optional)
            40-configure-replication.sql (optional)
```

## Quick Start
```powershell
pwsh .\Initialize-MssqlDockerDev.ps1 -Root "D:\SQL\Container" -ProjectName "mssql-dev" -SaPassword "YourStrong!Passw0rd1" -AutoStart -EnableReplication -ForceOverwrite
```
Then:
```powershell
cd D:\SQL\Container\mssql-dev
docker logs -f dev-sql
```

Skip sample DB:
```powershell
pwsh .\Initialize-MssqlDockerDev.ps1 -Root "D:\SQL" -ProjectName "mssql-dev" -SaPassword "YourStrong!Passw0rd1" -SkipSampleDb
```

Enable replication:
```powershell
pwsh .\Initialize-MssqlDockerDev.ps1 -Root "D:\SQL" -ProjectName "mssql-dev" -SaPassword "YourStrong!Passw0rd1" -EnableReplication
```

## Why Build Image Instead of Using `image:` Directly?
To embed init scripts and a custom entrypoint enabling SQL Agent & optional replication logic in a reproducible way. System DBs are persisted via a dedicated `SYSTEMDB_DIR` volume.

## Health Check
The generated compose file uses a CMD-SHELL form so the password env variable expands correctly.

## Updating
Re-run the initializer with `-ForceOverwrite` to rewrite files (existing volumes/data remain unless you delete the volume directories).

## Teardown
```powershell
docker compose down
```

To remove persisted data, delete the volume directories under the volumes root (default `SQLServerVolumes`).

## Security Notes
- Use strong, secret passwords (avoid committing real passwords in version control).
- Regenerate secrets before sharing artifacts.

## License
Provided as-is; adapt to your needs.
