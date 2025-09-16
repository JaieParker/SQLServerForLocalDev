# 1/ Create host directories (Windows PowerShell)
# Choose a base path you’re comfortable with (adjust if needed).
# Make sure the drive is shared with Docker Desktop (Settings > Resources > File Sharing).

$base = "D:\SQL\SQLServerVolumes"
New-Item -ItemType Directory -Force -Path "$base\data"     | Out-Null
New-Item -ItemType Directory -Force -Path "$base\log"      | Out-Null
New-Item -ItemType Directory -Force -Path "$base\tempdb"   | Out-Null
New-Item -ItemType Directory -Force -Path "$base\backup"   | Out-Null
Get-ChildItem $base

# 2. Run the container with four separate mounts
# Pick a strong SA password (must meet SQL complexity rules).
# This uses the 2022 image (you referenced 2025-latest, but 2025 tag may not be GA yet; adjust if you really want 2025-latest).

# $SA_PASSWORD = "YourStrong!Passw0rd1"

# docker run `
#   --name dev-sql `
#   -e "ACCEPT_EULA=Y" `
#   -e "MSSQL_SA_PASSWORD=$SA_PASSWORD" `
#   -e "MSSQL_PID=Developer" `
#   -p 1433:1433 `
#   -v $base\data:/var/opt/mssql/userdata `
#   -v $base\log:/var/opt/mssql/userlog `
#   -v $base\tempdb:/var/opt/mssql/tempdb `
#   -v $base\backup:/var/opt/mssql/backup `
#   -d mcr.microsoft.com/mssql/server:2022-latest

# #   Note: System databases (master, model, msdb) will still live under /var/opt/mssql/data inside the container’s layered filesystem. 
# #   We’re only redirecting user DB defaults + tempdb + backups.

# docker exec dev-sql /opt/mssql-tools/bin/sqlcmd -S localhost -U SA -P $SA_PASSWORD -Q @"
# EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE',
#   N'Software\Microsoft\MSSQLServer\MSSQLServer',
#   N'DefaultData', REG_SZ, N'/var/opt/mssql/userdata';
# EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE',
#   N'Software\Microsoft\MSSQLServer\MSSQLServer',
#   N'DefaultLog', REG_SZ, N'/var/opt/mssql/userlog';
# SELECT 'Default paths updated' AS Status;
"@