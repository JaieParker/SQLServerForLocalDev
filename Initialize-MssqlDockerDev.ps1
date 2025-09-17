<#
.SYNOPSIS
  Bootstraps a fully automated SQL Server (Linux) Docker Compose environment with persistent
  separation of system, user data, user log, tempdb, and backup volumes, plus optional replication setup.

.DESCRIPTION
  See README.md in the generated project folder for full details.
  This script:
  Generates:
    - Directory structure for volumes (systemdb, data, log, tempdb, backup)
    - Project directory containing:
        * docker-compose.yml
        * .env (parameterized)
        * mssql/Dockerfile
        * mssql/entrypoint.sh (handles initialization, SQL Agent enablement, optional replication)
        * mssql/init/*.sql (default data/log paths, tempdb configuration, optional sample DB, optional replication)
        * README.md (quick usage guide)

  Replication (local distributor + publisher) is optional and controlled by -EnableReplication;
  replication configuration is idempotent and gated by environment variable REPLICATION_ENABLED=1.

.PARAMETER Root
  Base root folder where the project folder will be created (e.g. D:\SQL).

.PARAMETER ProjectName
  Name of the project folder containing compose + build context (default: mssql-dev).

.PARAMETER VolumesRoot
  Root directory for persistent volumes. Defaults to <Root>\SQLServerVolumes.

.PARAMETER SaPassword
  SA password (must meet SQL Server complexity requirements).

.PARAMETER SampleDb
  Optional sample DB name. Ignored if -SkipSampleDb is supplied.

.PARAMETER SkipSampleDb
  If set, sample DB creation script (30-create-sample-db.sql) is omitted.

.PARAMETER EnableReplication
  If set, generates replication configuration script (40-configure-replication.sql) and enables it via env variable.

.PARAMETER ReplicationDistributorPassword
  Password used by sp_adddistributor (only relevant if -EnableReplication).

.PARAMETER AutoStart
  If set, automatically runs 'docker compose up -d' after generation.

.PARAMETER ForceOverwrite
  If set, overwrites existing project files without prompting.

.EXAMPLE
  .\Initialize-MssqlDockerDev.ps1 -Root "D:\SQL" -ProjectName "mssql-dev" -SaPassword "YourStrong!Passw0rd1" -EnableReplication

.EXAMPLE
  .\Initialize-MssqlDockerDev.ps1 -Root "D:\SQL" -ProjectName "mssql-dev" -SaPassword "AnotherStr0ng!Pw1" -SkipSampleDb -AutoStart

.AFTER
  cd <Root>\<ProjectName>
  docker compose up -d
  docker logs -f dev-sql

.NOTES
  - Persisting system databases via systemdb volume ensures replication metadata & SQL Agent jobs survive container recreation.
  - To simulate separate drives, point each volume path to a different physical drive before first run.
  - Re-running the script with the same paths won't destroy existing volumes unless you manually delete them.
#>

[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [string]$Root = "D:\SQL",
    [string]$ProjectName = "mssql-dev",
    [string]$VolumesRoot,
    [string]$SaPassword = "YourStrong!Passw0rd1",
    [string]$SampleDb = "DevTest",
    [switch]$SkipSampleDb,
  [switch]$EnableReplication, # retained for backward compatibility (now default)
  [switch]$DisableReplication,
    [string]$ReplicationDistributorPassword = "ReplDistPW1!",
    [switch]$AutoStart,
  [switch]$ForceOverwrite,
  [int]$HealthStartPeriodSeconds = 90,
  [int]$HealthRetries = 30,
  [int]$HealthIntervalSeconds = 10,
  [int]$HealthTimeoutSeconds = 5,
  # Maximum seconds entrypoint will wait for first-run initialization (system DB upgrades) before failing
  [int]$StartupWaitSeconds = 900,
  # DANGEROUS: if set, deletes existing system database files (master/model/msdb/tempdb at next start) so SA password can be re-initialized.
  [switch]$ResetSystemDbs,
  # Wipes ALL volume directories (systemdb, data, log, tempdb, backup) before generation (destructive!)
  [switch]$FullReset,
  # When used with -AutoStart, waits for container health to be 'healthy' and confirms sqlcmd connectivity.
  [switch]$WaitForReady,
  # Max seconds to wait after autostart for health/sqlcmd readiness
  [int]$PostStartWaitSeconds = 600
  , [switch]$NamedSystemDbVolume
)

Write-Host "=== Initialize MSSQL Docker Dev Environment ===" -ForegroundColor Cyan

# ----- Validation -----
if (-not (Test-Path $Root)) {
    Write-Host "Creating root folder: $Root"
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
}

if (-not $VolumesRoot) {
    $VolumesRoot = Join-Path $Root "SQLServerVolumes"
}

# Basic password strength hints (not exhaustive)
if ($SaPassword.Length -lt 12 -or ($SaPassword -notmatch '[A-Z]') -or ($SaPassword -notmatch '[a-z]') -or ($SaPassword -notmatch '\d') -or ($SaPassword -notmatch '[^a-zA-Z0-9]')) {
    Write-Warning "SaPassword may not meet SQL Server complexity guidelines. Ensure uppercase, lowercase, digit, and symbol with length >= 12."
}

$projectPath = Join-Path $Root $ProjectName
$mssqlPath   = Join-Path $projectPath "mssql"
$initPath    = Join-Path $mssqlPath "init"
$systemDbDir = Join-Path $VolumesRoot "systemdb"
$dataDir     = Join-Path $VolumesRoot "data"
$logDir      = Join-Path $VolumesRoot "log"
$tempdbDir   = Join-Path $VolumesRoot "tempdb"
$backupDir   = Join-Path $VolumesRoot "backup"

$paths = @(
    $VolumesRoot, $systemDbDir, $dataDir, $logDir, $tempdbDir, $backupDir,
    $projectPath, $mssqlPath, $initPath
)

foreach ($p in $paths) {
    if (-not (Test-Path $p)) {
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        Write-Host "Created: $p"
    }
}

# ----- Optional destructive reset of system DBs -----
if ($ResetSystemDbs) {
  Write-Warning "-ResetSystemDbs specified: existing system database files in '$systemDbDir' will be deleted so a fresh master/model/msdb/tempdb are created. This will remove: logins (except contained), jobs, replication metadata, credentials, linked servers, etc."
  if (Test-Path $systemDbDir) {
    $dbFiles = Get-ChildItem -Path $systemDbDir -File -ErrorAction SilentlyContinue
    foreach ($f in $dbFiles) {
      try {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
      } catch {
        Write-Warning "Failed to remove $($f.FullName): $($_.Exception.Message)"
      }
    }
    $sentinel = Join-Path $systemDbDir '.initialized'
    if (Test-Path $sentinel) { Remove-Item $sentinel -Force -ErrorAction SilentlyContinue }
    Write-Host "System DB directory purged: $systemDbDir" -ForegroundColor Yellow
  }
}

# ----- FullReset (destroy all volumes) -----
if ($FullReset) {
  Write-Warning "-FullReset specified: ALL volume directories under '$VolumesRoot' will be deleted. This is irreversible."
  foreach ($dirName in 'systemdb','data','log','tempdb','backup') {
    $target = Join-Path $VolumesRoot $dirName
    if (Test-Path $target) {
      try {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
        Write-Host "Removed: $target" -ForegroundColor Yellow
      } catch {
        $errMsg = $_.Exception.Message
        Write-Warning ("Failed removing {0}: {1}" -f $target, $errMsg)
      }
    }
    if (-not (Test-Path $target)) { New-Item -ItemType Directory -Path $target | Out-Null }
  }
}

# ----- Utility Functions -----
function Write-TextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content,
        [switch]$Unix
    )
    if ((Test-Path $Path) -and -not $ForceOverwrite) {
        Write-Host "Skipping existing file (use -ForceOverwrite to override): $Path" -ForegroundColor Yellow
        return
    }
    $outContent = if ($Unix) {
        ($Content -replace "`r`n", "`n" -replace "`r", "`n")
    } else {
        $Content
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $outContent, $utf8NoBom)
    Write-Host "Wrote: $Path"
}

# Escape backslashes for .env & YAML (compose on Windows usually tolerates raw paths, but we keep them explicit)
function Convert-PathLiteral {
  param([string]$P)
  # Previous implementation double-escaped backslashes which breaks Docker volume mount parsing in some cases.
  # Keep the raw Windows path; Compose handles it. We still allow users to share the drive in Docker Desktop.
  return $P
}

$envSystemDb = Convert-PathLiteral $systemDbDir
$envData     = Convert-PathLiteral $dataDir
$envLog      = Convert-PathLiteral $logDir
$envTempdb   = Convert-PathLiteral $tempdbDir
$envBackup   = Convert-PathLiteral $backupDir

# Replication now enabled by default unless explicitly disabled
$replicationEffective = $true
if($DisableReplication){ $replicationEffective = $false }
elseif($EnableReplication){ $replicationEffective = $true } # explicit request, already default
$replicationEnabledValue = [int]$replicationEffective

# ----- .env Content -----
$envPath = Join-Path $projectPath ".env"
$envContent = @"
ACCEPT_EULA=Y
MSSQL_SA_PASSWORD=$SaPassword
MSSQL_PID=Developer
SAMPLE_DB=$SampleDb

# Volume paths
SYSTEMDB_DIR=$envSystemDb
DATA_DIR=$envData
LOG_DIR=$envLog
TEMPDB_DIR=$envTempdb
BACKUP_DIR=$envBackup

# Replication toggles
REPLICATION_ENABLED=$replicationEnabledValue
REPLICATION_DISTRIBUTOR_PASSWORD=$ReplicationDistributorPassword
HEALTH_START_PERIOD=$HealthStartPeriodSeconds
HEALTH_RETRIES=$HealthRetries
HEALTH_INTERVAL=$HealthIntervalSeconds
HEALTH_TIMEOUT=$HealthTimeoutSeconds
STARTUP_WAIT_SECONDS=$StartupWaitSeconds
"@
Write-TextFile -Path $envPath -Content $envContent

# ----- docker-compose.yml -----
$composePath = Join-Path $projectPath "docker-compose.yml"
if($NamedSystemDbVolume){
  $composeContent = @'
version: "3.9"

services:
  mssql:
    build:
      context: ./mssql
      dockerfile: Dockerfile
    container_name: dev-sql
    restart: unless-stopped
    env_file: .env
    ports:
      - "1433:1433"
    volumes:
      - "systemdb_named:/var/opt/mssql/data"
      - "${DATA_DIR}:/var/opt/mssql/userdata"
      - "${LOG_DIR}:/var/opt/mssql/userlog"
      - "${TEMPDB_DIR}:/var/opt/mssql/tempdb"
      - "${BACKUP_DIR}:/var/opt/mssql/backup"
    healthcheck:
      test: ["CMD-SHELL", "/usr/local/bin/sqlcmd -C -S localhost -U SA -P \"$MSSQL_SA_PASSWORD\" -Q 'SELECT 1'"]
      interval: ${HEALTH_INTERVAL}s
      retries: ${HEALTH_RETRIES}
      start_period: ${HEALTH_START_PERIOD}s
      timeout: ${HEALTH_TIMEOUT}s

volumes:
  systemdb_named:
    driver: local
'@
} else {
  $composeContent = @'
version: "3.9"

services:
  mssql:
    build:
      context: ./mssql
      dockerfile: Dockerfile
    container_name: dev-sql
    restart: unless-stopped
    env_file: .env
    ports:
      - "1433:1433"
    volumes:
      - "${SYSTEMDB_DIR}:/var/opt/mssql/data"
      - "${DATA_DIR}:/var/opt/mssql/userdata"
      - "${LOG_DIR}:/var/opt/mssql/userlog"
      - "${TEMPDB_DIR}:/var/opt/mssql/tempdb"
      - "${BACKUP_DIR}:/var/opt/mssql/backup"
    healthcheck:
      test: ["CMD-SHELL", "/usr/local/bin/sqlcmd -C -S localhost -U SA -P \"$MSSQL_SA_PASSWORD\" -Q 'SELECT 1'"]
      interval: ${HEALTH_INTERVAL}s
      retries: ${HEALTH_RETRIES}
      start_period: ${HEALTH_START_PERIOD}s
      timeout: ${HEALTH_TIMEOUT}s
'@
}
Write-TextFile -Path $composePath -Content $composeContent

# ----- Dockerfile -----
$dockerfilePath = Join-Path $mssqlPath "Dockerfile"
$dockerfileContent = @"
FROM mcr.microsoft.com/mssql/server:2022-latest

USER root
RUN apt-get update \
    && apt-get install -y curl gnupg apt-transport-https \
    && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/microsoft.gpg \
    && echo 'deb [arch=amd64,arm64] https://packages.microsoft.com/ubuntu/22.04/prod jammy main' > /etc/apt/sources.list.d/mssql-release.list \
    && apt-get update \
    && ACCEPT_EULA=Y apt-get install -y mssql-tools18 unixodbc-dev \
    && ln -s /opt/mssql-tools18/bin/sqlcmd /usr/local/bin/sqlcmd \
    && ln -s /opt/mssql-tools18/bin/bcp /usr/local/bin/bcp \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

RUN mkdir -p /docker-entrypoint-initdb.d
COPY init/*.sql /docker-entrypoint-initdb.d/
COPY entrypoint.sh /usr/local/bin/custom-entrypoint.sh
RUN chmod +x /usr/local/bin/custom-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/custom-entrypoint.sh"]
"@
Write-TextFile -Path $dockerfilePath -Content $dockerfileContent -Unix

# ----- entrypoint.sh -----
$entrypointPath = Join-Path $mssqlPath "entrypoint.sh"
$entrypointContent = @'
#!/bin/bash
set -e

resolve_sqlcmd() {
  if command -v sqlcmd >/dev/null 2>&1; then
    echo sqlcmd; return 0; fi
  for p in /opt/mssql-tools/bin/sqlcmd /opt/mssql-tools18/bin/sqlcmd; do
    [ -x "$p" ] && echo "$p" && return 0
  done
  echo "[entrypoint] ERROR: sqlcmd not found" >&2
  exit 1
}
SQLCMD_BIN=$(resolve_sqlcmd)
echo "[entrypoint] Using sqlcmd binary at: $SQLCMD_BIN"

SENTINEL=/var/opt/mssql/.initialized

echo "[entrypoint] Enabling SQL Agent..."
/opt/mssql/bin/mssql-conf set sqlagent.enabled true >/dev/null 2>&1 || true

echo "[entrypoint] Preparing replication snapshot directory..."
mkdir -p /var/opt/mssql/backup/repldata
chown mssql:mssql /var/opt/mssql/backup/repldata || true

if [ -f "$SENTINEL" ]; then
  echo "[entrypoint] Detected sentinel ($SENTINEL); skipping initialization scripts."
  echo "[entrypoint] Launching SQL Server directly."
  exec /opt/mssql/bin/sqlservr
fi

echo "[entrypoint] Starting preliminary SQL Server instance for first-run initialization..."
/opt/mssql/bin/sqlservr &
PRELIM_PID=$!

echo "[entrypoint] Waiting (up to ${STARTUP_WAIT_SECONDS}s) for SQL Server login readiness..."
START_TIME=$(date +%s)
ready=0
while true; do
  if "$SQLCMD_BIN" -C -S localhost -U SA -P "${MSSQL_SA_PASSWORD}" -Q "SELECT 1" &>/dev/null; then
    echo "[entrypoint] sqlcmd connectivity succeeded."; ready=1; break; fi
  NOW=$(date +%s)
  ELAPSED=$((NOW-START_TIME))
  if [ $ELAPSED -ge ${STARTUP_WAIT_SECONDS} ]; then
    echo "[entrypoint] ERROR: SQL Server did not reach readiness within ${STARTUP_WAIT_SECONDS}s. Dumping tail of errorlog:" >&2
    tail -n 200 /var/opt/mssql/log/errorlog || true
    kill $PRELIM_PID || true
    exit 1
  fi
  sleep 2
done

if [ $ready -ne 1 ]; then
  echo "[entrypoint] ERROR: readiness loop exited unexpectedly." >&2
  exit 1
fi

echo "[entrypoint] Running initialization SQL scripts..."
shopt -s nullglob
for f in /docker-entrypoint-initdb.d/*.sql; do
  if [[ "$f" == *"40-configure-replication.sql" ]] && [[ "${REPLICATION_ENABLED}" != "1" ]]; then
    echo "[entrypoint] Skipping replication script (REPLICATION_ENABLED!=1): $f"
    continue
  fi
  echo "[entrypoint] Applying: $f"
  if ! "$SQLCMD_BIN" -C -S localhost -U SA -P "${MSSQL_SA_PASSWORD}" -v SAMPLE_DB="${SAMPLE_DB}" REPLICATION_DISTRIBUTOR_PASSWORD="${REPLICATION_DISTRIBUTOR_PASSWORD}" -i "$f"; then
    echo "[entrypoint] ERROR applying $f" >&2
    kill $PRELIM_PID || true
    exit 1
  fi
done
shopt -u nullglob

echo "[entrypoint] Initialization scripts complete. Writing sentinel and restarting SQL Server..."
touch "$SENTINEL"
pkill sqlservr || true
wait $PRELIM_PID || true

echo "[entrypoint] Launching final SQL Server process."
exec /opt/mssql/bin/sqlservr
'@
Write-TextFile -Path $entrypointPath -Content $entrypointContent -Unix

# ----- 10-set-default-paths.sql -----
$init10 = @"
PRINT 'Setting default user DB data & log paths...';
EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE',
  N'Software\Microsoft\MSSQLServer\MSSQLServer',
  N'DefaultData', REG_SZ, N'/var/opt/mssql/userdata';
EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE',
  N'Software\Microsoft\MSSQLServer\MSSQLServer',
  N'DefaultLog', REG_SZ, N'/var/opt/mssql/userlog';
PRINT 'Default paths updated.';
GO
"@
Write-TextFile -Path (Join-Path $initPath "10-set-default-paths.sql") -Content $init10

# ----- 20-configure-tempdb.sql -----
$init20 = @"
USE master;
PRINT 'Configuring tempdb file layout...';

DECLARE @CpuTarget int;
SELECT @CpuTarget = CASE WHEN cpu_count > 8 THEN 8 ELSE cpu_count END
FROM sys.dm_os_sys_info;

PRINT 'Target tempdb data file count (capped at 8): ' + CAST(@CpuTarget AS varchar(10));

ALTER DATABASE tempdb MODIFY FILE (
  NAME = tempdev,
  FILENAME = '/var/opt/mssql/tempdb/tempdb.mdf',
  SIZE = 256MB,
  FILEGROWTH = 64MB
);
ALTER DATABASE tempdb MODIFY FILE (
  NAME = templog,
  FILENAME = '/var/opt/mssql/tempdb/templog.ldf',
  SIZE = 256MB,
  FILEGROWTH = 64MB
);

DECLARE @Existing int = (SELECT COUNT(*) FROM tempdb.sys.database_files WHERE type_desc='ROWS');
DECLARE @i int = @Existing + 1;

WHILE @i <= @CpuTarget
BEGIN
    DECLARE @FileName sysname = 'tempdev' + CAST(@i AS varchar(3));
    DECLARE @Path nvarchar(4000) = '/var/opt/mssql/tempdb/tempdb_mdf' + CAST(@i AS varchar(3)) + '.ndf';
    DECLARE @Sql nvarchar(max) = N'ALTER DATABASE tempdb ADD FILE (NAME = ' + QUOTENAME(@FileName,'''') +
                                 N', FILENAME = ' + QUOTENAME(@Path,'''') +
                                 N', SIZE=256MB, FILEGROWTH=64MB);';
    PRINT @Sql;
    EXEC (@Sql);
    SET @i += 1;
END;

PRINT 'Tempdb configuration changes complete (effective after restart).';
GO
"@
Write-TextFile -Path (Join-Path $initPath "20-configure-tempdb.sql") -Content $init20

# ----- 30-create-sample-db.sql (optional) -----
if (-not $SkipSampleDb) {
  $init30 = @'
-- Uses sqlcmd variable SAMPLE_DB passed at runtime (fallback to DevTest)
DECLARE @DbName sysname = COALESCE(NULLIF('$(SAMPLE_DB)',''), 'DevTest');
IF DB_ID(@DbName) IS NULL
BEGIN
  PRINT 'Creating sample database: ' + @DbName;
  DECLARE @Sql nvarchar(max) = N'CREATE DATABASE ' + QUOTENAME(@DbName) + ';';
  EXEC (@Sql);
  EXEC (N'ALTER DATABASE ' + QUOTENAME(@DbName) + ' SET RECOVERY SIMPLE;');
END
ELSE
  PRINT 'Sample database already exists.';
GO
'@
  Write-TextFile -Path (Join-Path $initPath "30-create-sample-db.sql") -Content $init30
} else {
    Write-Host "Skipping sample DB script (-SkipSampleDb)."
}

# ----- 40-configure-replication.sql (optional) -----
if ($replicationEffective) {
  $init40 = @'
PRINT 'Replication configuration script starting...';

IF NOT EXISTS (SELECT 1 FROM sys.databases WHERE name = 'distribution')
BEGIN
  DECLARE @srv sysname = @@SERVERNAME;
  PRINT 'Configuring local distributor on server: ' + @srv;

  EXEC sp_adddistributor
    @distributor = @srv,
    @password = '$(REPLICATION_DISTRIBUTOR_PASSWORD)';

  EXEC sp_adddistributiondb
    @database = N'distribution',
    @data_folder = N'/var/opt/mssql/userdata',
    @log_folder  = N'/var/opt/mssql/userlog',
    @log_file_size = 2,
    @data_file_size = 10;

  EXEC sp_adddistpublisher
    @publisher = @srv,
    @distribution_db = N'distribution',
    @security_mode = 1,
    @working_directory = N'/var/opt/mssql/backup/repldata',
    @trusted = 1;

  PRINT 'Local distributor & publisher configured.';
END
ELSE
  PRINT 'Distribution database already exists; skipping.';
GO
'@
  Write-TextFile -Path (Join-Path $initPath "40-configure-replication.sql") -Content $init40
} else {
  Write-Host "Replication disabled (40-configure-replication.sql omitted). Use -DisableReplication to turn off (default is enabled)." -ForegroundColor Yellow
}

# ----- Project README -----
$projectReadmePath = Join-Path $projectPath "README.md"
$projectReadme = @"
# MSSQL Dev Docker Environment

Generated on $(Get-Date -Format u)

Project path: $projectPath

## Features
- Persistent system & user DB separation (systemdb, userdata, userlog, tempdb, backup)
- Default data/log paths configured via registry
- Tempdb multi-file configuration (up to 8 files based on CPU count)
- Optional sample database (use `-SampleDb 'Name'` or skip with `-SkipSampleDb`)
- Replication bootstrap ENABLED by default (local distributor + publisher) – use `-DisableReplication` to skip
- Idempotent initialization scripts; safe to rebuild container with existing volumes
- Extended first-run wait logic (configurable via `-StartupWaitSeconds`, default 900s) requires a successful `sqlcmd` login; error log phrases are no longer treated as readiness.
- Optional named volume for system databases with `-NamedSystemDbVolume` to avoid potential Windows bind mount filesystem quirks affecting system DB startup.
- Optional destructive reset of persisted system databases with `-ResetSystemDbs` to re-initialize SA password or clear master/msdb customizations.

## Quick Start
```powershell
.\Initialize-MssqlDockerDev.ps1 -Root "$Root" -ProjectName "$ProjectName" -SaPassword "YourStrong!Passw0rd1"
cd "$projectPath"
docker compose up -d
```

## Disable Replication (replication is now enabled by default)
```powershell
.\Initialize-MssqlDockerDev.ps1 -Root "$Root" -ProjectName "$ProjectName" -SaPassword "YourStrong!Passw0rd1" -DisableReplication
```

## Verify
```powershell
docker logs -f dev-sql
docker exec dev-sql /opt/mssql-tools/bin/sqlcmd -S localhost -U SA -P YourStrong!Passw0rd1 -Q "SELECT @@VERSION;"
```

## Rebuild / Refresh
```powershell
docker compose build --no-cache
docker compose up -d --force-recreate
```

## Teardown
```powershell
docker compose down
```

## Notes
- Healthcheck uses CMD-SHELL so `\`$MSSQL_SA_PASSWORD` expands inside container.
- `SAMPLE_DB` and `REPLICATION_DISTRIBUTOR_PASSWORD` are passed into `sqlcmd` with `-v` to avoid baking secrets directly into SQL files.
- System DB persistence uses `SYSTEMDB_DIR` mapped to `/var/opt/mssql/data` (includes master, msdb, model, distribution if created).
- To relocate volumes, remove the project folder (or adjust paths) and re-run the initializer with a different `-VolumesRoot` before first `docker compose up`.
- Service Master Key (SMK) warnings during the very first start (e.g. `Service Master Key could not be decrypted` / error 33095) are normal in this repro scenario while system DBs finalize upgrade steps. They typically disappear after initial recovery finishes. Regeneration is generally unnecessary for dev, but you can run:
  ```sql
  -- Optional: FORCE regenerate SMK (may invalidate certain encrypted credentials if they existed)
  -- USE MASTER;
  -- ALTER SERVICE MASTER KEY FORCE REGENERATE;
  ```
  Only do this if you intentionally need a clean key and understand the implications.
- Use `-StartupWaitSeconds` if your host is slow and first-run system DB upgrade exceeds the default wait (e.g. `-StartupWaitSeconds 1200`).
- The image's default self-signed certificate triggers ODBC Driver 18 encryption validation; all internal `sqlcmd` calls now use `-C` (Trust Server Certificate). For manual commands add `-C` or in SSMS set `TrustServerCertificate=True`.
- Changing the SA password: updating `.env` alone does NOT change the persisted SA password once master database exists. Either:
  1) Connect with the original password and run `ALTER LOGIN [sa] WITH PASSWORD='NewStr0ng!Pw1';` (preferred), or
  2) Run the initializer with `-ResetSystemDbs` (destructive) to wipe system DBs so a fresh master is created using the new `-SaPassword`.
"@
Write-TextFile -Path $projectReadmePath -Content $projectReadme

# ----- AutoStart (optional) -----
if ($AutoStart) {
  Write-Host "AutoStart requested: bringing up environment..." -ForegroundColor Cyan
  Push-Location $projectPath
  try {
    & docker compose up -d 2>&1 | Write-Host
    Write-Host "Environment started (docker compose up -d)." -ForegroundColor Green

    if ($WaitForReady) {
      Write-Host "Waiting for container health & sqlcmd readiness (timeout ${PostStartWaitSeconds}s)..." -ForegroundColor Cyan
      $startTime = Get-Date
      $healthy = $false
      $containerName = 'dev-sql'
      while ((New-TimeSpan -Start $startTime -End (Get-Date)).TotalSeconds -lt $PostStartWaitSeconds) {
        Start-Sleep -Seconds 5
        $health = (& docker inspect --format '{{.State.Health.Status}}' $containerName 2>$null) | Out-String
        if ($health -match 'healthy') {
          # Validate sqlcmd
          $envFile = Join-Path $projectPath '.env'
          $saLine = (Get-Content $envFile | Where-Object { $_ -match '^MSSQL_SA_PASSWORD=' })
          $saPw = $saLine -replace '^MSSQL_SA_PASSWORD=',''
          $out = & docker exec $containerName /usr/local/bin/sqlcmd -C -S localhost -U SA -P $saPw -Q "SELECT 1" 2>&1
          if ($LASTEXITCODE -eq 0) {
            Write-Host "Container healthy and SA login succeeded." -ForegroundColor Green
            $healthy = $true
            break
          } else {
            Write-Host "Health healthy but login retrying... ($out)" -ForegroundColor Yellow
          }
        } else {
          Write-Host "Current health: $health.Trim()" -ForegroundColor DarkGray
        }
      }
      if (-not $healthy) {
        Write-Warning "Timed out waiting for readiness. Check 'docker logs dev-sql'."
      }
    }
  } catch {
    Write-Warning "Failed to AutoStart environment: $($_.Exception.Message)"
  } finally {
    Pop-Location
  }
}

Write-Host "Initialization complete. Project path: $projectPath" -ForegroundColor Cyan
