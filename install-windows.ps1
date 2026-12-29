#Requires -RunAsAdministrator
# Windows version (EXPERIMENTAL): uses Docker Desktop and the Tailscale already on this PC.
#   powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 head
#   powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 node <secret> <head-address>

$Repo = 'https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main'
$Image = 'dxflrs/garage:v2.6.0'
$Network = 'storage-cluster'
$Dir = Join-Path $env:USERPROFILE '.storage-cluster'
$Arguments = @($args)
$script:Remote = @()

function Say($Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Die($Text) { Write-Host "ERROR: $Text" -ForegroundColor Red; exit 1 }
# Garage's own command line. $Remote sends pool changes to the head
function Garage { docker.exe exec -e RUST_LOG=garage=warn garage /garage @script:Remote @args }
function Get-Layout { (Garage json-api GetClusterLayout) -join "`n" | ConvertFrom-Json }
function Get-Version { [int](Get-Layout).version }
function Test-Role($Id) { @((Get-Layout).roles | Where-Object { $_.id -eq $Id }).Count -gt 0 }
function Get-Capacity($Id) {
    foreach ($role in @((Get-Layout).roles)) { if ($role.id -eq $Id -and $role.capacity) { return [int64]$role.capacity } }
    return [int64]0
}
# The pool stops at 90% so that no disk fills up completely
function Sync-Quota {
    $total = [int64]0
    foreach ($role in @((Get-Layout).roles)) { if ($role.capacity) { $total += [int64]$role.capacity } }
    Garage bucket set-quotas nextcloud --max-size ([int64][math]::Floor($total * 9 / 10)) | Out-Null
}
function New-Secret($Length) {
    $bytes = New-Object byte[] $Length
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    -join ($bytes | ForEach-Object { $_.ToString('x2') })
}
function Write-Lines($Path, $Lines) { [IO.File]::WriteAllText($Path, ($Lines -join "`n") + "`n") }

function Test-Requirements {
    if (-not (Get-Command tailscale.exe -ErrorAction SilentlyContinue)) { $env:Path += ";$env:ProgramFiles\Tailscale" }
    if (-not (Get-Command tailscale.exe -ErrorAction SilentlyContinue)) { Die 'Install Tailscale for Windows and sign in first' }
    $script:Ip = "$(tailscale.exe ip -4 | Select-Object -First 1)".Trim()
    if ($script:Ip -notmatch '^\d+\.\d+\.\d+\.\d+$') { Die 'Sign in to Tailscale, then run this again' }
    if (-not (Get-Command docker.exe -ErrorAction SilentlyContinue)) {
        Die 'Install Docker Desktop first (winget install Docker.DockerDesktop), restart, and open it once'
    }
    if ("$(docker.exe info --format '{{.OSType}}' 2>$null)" -ne 'linux') {
        Die 'Start Docker Desktop (with Linux containers), wait until it is running, then run this again'
    }
    New-Item -ItemType Directory -Force $Dir | Out-Null
}

function Start-Garage($Secret, $Extra) {
    # a moved head keeps a list of its storage servers, to reconnect after every restart
    $peers = ''
    $peersFile = Join-Path $Dir 'peers'
    if (Test-Path $peersFile) {
        $quoted = @(Get-Content $peersFile | Where-Object { $_ } | ForEach-Object { '"' + $_ + '"' })
        if ($quoted.Count) { $peers = "bootstrap_peers = [$($quoted -join ',')]" }
    }
    $config = Join-Path $Dir 'garage.toml'
    Write-Lines $config @(
        'metadata_dir = "/var/lib/garage/meta"',
        'data_dir = "/var/lib/garage/data"',
        'db_engine = "sqlite"',
        'metadata_auto_snapshot_interval = "6h"',
        'replication_factor = 1',
        'block_ram_buffer_max = "64MiB"',
        'compression_level = "none"',
        'rpc_bind_addr = "0.0.0.0:3901"',
        "rpc_public_addr = `"$($script:Ip):3901`"",
        "rpc_secret = `"$Secret`"",
        $peers,
        '[s3_api]',
        's3_region = "garage"',
        'api_bind_addr = "0.0.0.0:3900"')
    docker.exe rm -f garage *> $null
    # published on the Tailscale address only
    docker.exe run -d --name garage --restart unless-stopped -p "$($script:Ip):3901:3901" @Extra -v "${config}:/etc/garage.toml:ro" -v garage_meta:/var/lib/garage/meta -v garage_data:/var/lib/garage/data $Image | Out-Null
    if ($LASTEXITCODE -ne 0) { Die 'Docker could not start the storage container' }
    foreach ($try in 1..60) {
        Garage status *> $null
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 2
    }
    Die 'Garage did not start. See: docker logs garage'
}

function Open-Firewall($Ports) {
    Remove-NetFirewallRule -DisplayName 'Storage Cluster' -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName 'Storage Cluster' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Ports -RemoteAddress '100.64.0.0/10' | Out-Null
}

function Join-Pool($Secret, $HeadAddress) {
    $headId = $HeadAddress.Split('@')[0]
    Say 'Starting storage'
    Start-Garage $Secret @()
    Open-Firewall 3901
    $myId = "$(Garage node id -q)".Split('@')[0]
    if ($myId -eq $headId) { Die 'Run the node command on a storage server, not on the head' }

    Say 'Connecting to the head server'
    $joined = $false
    foreach ($try in 1..10) {
        Garage node connect $HeadAddress *> $null
        if ($LASTEXITCODE -eq 0) { $joined = $true; break }
        Start-Sleep -Seconds 3
    }
    if (-not $joined) { Die 'Cannot reach the head. Check Tailscale and that the command was copied whole' }
    $script:Remote = @('-h', $HeadAddress)

    # 35 GiB, or less on a small drive (10 GiB stays free for Windows). CAP_GB overrides
    if ($env:CAP_GB) { $cap = [int]$env:CAP_GB }
    else { $cap = [math]::Min(35, [int][math]::Floor((Get-Item $env:LOCALAPPDATA).PSDrive.Free / 1GB) - 10) }
    $current = Get-Capacity $myId
    if ($cap -lt 1 -and $current -eq 0) { Die 'Not enough free disk space' }
    $want = [int64]$cap * 1GB
    if ($current -ne $want -and ($env:CAP_GB -or $want -gt $current)) {
        Say "Setting this PC to $cap GiB"
        foreach ($try in 1..10) {
            if ((Get-Capacity $myId) -eq $want) { break }
            if (-not (Test-Role $headId)) { Garage layout assign $headId -z dc1 --gateway *> $null }
            Garage layout assign $myId -z dc1 -c "${cap}GiB" *> $null
            Garage layout apply --version ((Get-Version) + 1) *> $null
            if ($LASTEXITCODE -ne 0) { Start-Sleep -Seconds (Get-Random -Minimum 2 -Maximum 7) }
        }
        if ((Get-Capacity $myId) -ne $want) { Die 'Could not join. Run the same command again' }
    }
    Garage bucket info nextcloud *> $null
    if ($LASTEXITCODE -eq 0) { Sync-Quota }
    Say 'This PC is part of the pool.'
}

function Initialize-Head {
    $port = 8080
    if ($env:HTTP_PORT) { $port = [int]$env:HTTP_PORT }
    Say 'Starting the storage gateway'
    docker.exe network create $Network *> $null
    $secretFile = Join-Path $Dir 'rpc_secret'
    if (-not (Test-Path $secretFile)) { [IO.File]::WriteAllText($secretFile, (New-Secret 32)) }
    $secret = (Get-Content $secretFile -Raw).Trim()
    Start-Garage $secret @('--network', $Network)
    $headAddress = "$(Garage node id -q)".Trim()
    $headId = $headAddress.Split('@')[0]
    if (-not (Test-Role $headId)) { Garage layout assign $headId -z dc1 --gateway | Out-Null }
    if (Test-Path (Join-Path $Dir 'peers')) {
        foreach ($peer in @(Get-Content (Join-Path $Dir 'peers') | Where-Object { $_ })) {
            foreach ($try in 1..10) {
                Garage node connect $peer *> $null
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Seconds 3
            }
        }
    }

    Say 'Run ONE of these on EACH storage server (keep them private, they contain the cluster secret):'
    Write-Host "`nLinux:`ncurl -fsSL $Repo/install.sh | sudo bash -s -- node $secret $headAddress"
    Write-Host "`nWindows:`npowershell -ExecutionPolicy Bypass -File .\install-windows.ps1 node $secret $headAddress"
    if ((Get-Version) -lt 1) {
        Say 'Waiting for the first storage server to join...'
        while ((Get-Version) -lt 1) { Start-Sleep -Seconds 5 }
    }

    Set-Location $Dir
    $envFile = Join-Path $Dir '.env'
    if (-not (Test-Path $envFile)) {
        Say 'Creating the Nextcloud storage bucket'
        foreach ($try in 1..20) {
            Garage bucket info nextcloud *> $null
            if ($LASTEXITCODE -eq 0) { break }
            Garage bucket create nextcloud *> $null
            Start-Sleep -Seconds 2
        }
        $output = Garage key create nextcloud-key
        $key = "$($output | Select-String '^Key ID:\s+(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value })"
        $keySecret = "$($output | Select-String '^Secret key:\s+(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value })"
        if (-not $key -or -not $keySecret) { Die 'Could not read the storage key' }
        Garage bucket allow nextcloud --read --write --owner --key $key | Out-Null
        $name = ((tailscale.exe status --json) -join "`n" | ConvertFrom-Json).Self.DNSName.TrimEnd('.')
        Write-Lines $envFile @("TS_IP=$($script:Ip)", "TS_NAME=$name", "HTTP_PORT=$port", "S3_KEY=$key", "S3_SECRET=$keySecret",
            "DB_PASSWORD=$(New-Secret 16)", "DB_ROOT_PASSWORD=$(New-Secret 16)", "ADMIN_PASSWORD=$(New-Secret 12)")
    }
    Sync-Quota

    Invoke-WebRequest -UseBasicParsing -Uri "$Repo/docker-compose.yml" -OutFile (Join-Path $Dir 'docker-compose.yml')
    # here Nextcloud reaches the storage gateway over a private Docker network
    Write-Lines (Join-Path $Dir 'docker-compose.override.yml') @(
        'services:',
        '  app:',
        '    environment:',
        '      OBJECTSTORE_S3_HOST: garage',
        '  cron:',
        '    environment:',
        '      OBJECTSTORE_S3_HOST: garage',
        'networks:',
        '  default:',
        "    name: $Network",
        '    external: true')
    $settings = @{}
    foreach ($line in Get-Content $envFile) { $n, $v = $line -split '=', 2; $settings[$n] = $v }
    Open-Firewall @(3901, [int]$settings['HTTP_PORT'])

    Say 'Starting Nextcloud'
    docker.exe compose up -d
    if ($LASTEXITCODE -ne 0) { Die 'Nextcloud did not start. Run this again, or see: docker compose logs' }
    Say "Waiting for Nextcloud's setup to finish (the first time can take a while)"
    $ready = $false
    foreach ($try in 1..240) {
        if ("$(docker.exe compose exec -T -u www-data app php occ status 2>$null)" -match 'installed: true') { $ready = $true; break }
        Start-Sleep -Seconds 10
    }
    if (-not $ready) { Die "Nextcloud is still not ready. In $Dir run: docker compose logs app" }

    # a moved head has a new address, which Nextcloud must trust
    docker.exe compose exec -T -u www-data app php occ config:system:set trusted_domains 11 "--value=$($settings['TS_IP'])" | Out-Null
    docker.exe compose exec -T -u www-data app php occ config:system:set trusted_domains 12 "--value=$($settings['TS_NAME'])" | Out-Null

    # failed uploads leave hidden pieces in the pool, so clear them daily
    $action = New-ScheduledTaskAction -Execute 'docker.exe' -Argument 'exec garage /garage bucket cleanup-incomplete-uploads --older-than 1d nextcloud'
    $trigger = New-ScheduledTaskTrigger -Daily -At '03:00'
    $options = New-ScheduledTaskSettingsSet -StartWhenAvailable
    Register-ScheduledTask -TaskName 'Storage Cluster cleanup' -Action $action -Trigger $trigger -Settings $options -Force | Out-Null

    Say "Ready. Open http://$($settings['TS_NAME']):$($settings['HTTP_PORT'])  (or http://$($settings['TS_IP']):$($settings['HTTP_PORT']))"
    Write-Host "Login: admin / $($settings['ADMIN_PASSWORD'])"
}

# Takes over from a Linux head: receives what "move-out" sends, restores it and starts
function Move-In {
    if (Test-Path (Join-Path $Dir '.env')) { Die 'This PC already has a head set up' }
    docker.exe volume inspect tailcluster_db *> $null
    if ($LASTEXITCODE -eq 0) { Die 'Docker already holds Nextcloud data from an earlier head on this PC' }
    $fullName = ((tailscale.exe status --json) -join "`n" | ConvertFrom-Json).Self.DNSName.TrimEnd('.')
    $work = Join-Path $Dir 'incoming'
    New-Item -ItemType Directory -Force $work | Out-Null
    $archive = Join-Path $work 'head-move.tar.gz'
    $downloaded = Join-Path $env:USERPROFILE 'Downloads/head-move.tar.gz'
    if (Test-Path $downloaded) { Die "Rename or delete the old file $downloaded first" }

    Say 'Now run this on the OLD Linux head:'
    Write-Host "`ncurl -fsSL $Repo/install.sh | sudo bash -s -- move-out $($fullName.Split('.')[0])"
    Say 'Waiting for its data...'
    while ($true) {
        tailscale.exe file get $work *> $null
        # the Tailscale app may save it to Downloads by itself
        if (Test-Path $downloaded) { Move-Item $downloaded $archive -Force -ErrorAction SilentlyContinue }
        if (Test-Path $archive) {
            tar.exe -tzf $archive *> $null
            if ($LASTEXITCODE -eq 0) { break }
        }
        Start-Sleep -Seconds 5
    }

    Say 'Restoring'
    $stage = Join-Path $work 'stage'
    New-Item -ItemType Directory -Force $stage | Out-Null
    tar.exe -xzf $archive -C $stage
    if (-not (Test-Path (Join-Path $stage 'data.tar'))) { Die 'The old head used an outdated installer. Update it and move again' }
    foreach ($item in @(@('meta.tar', 'garage_meta'), @('data.tar', 'garage_data'), @('db.tar', 'tailcluster_db'), @('nextcloud.tar', 'tailcluster_nextcloud'))) {
        $file, $volume = $item
        if ($volume -like 'tailcluster_*') {
            docker.exe volume create --label com.docker.compose.project=tailcluster --label "com.docker.compose.volume=$($volume.Split('_')[1])" $volume | Out-Null
        } else {
            docker.exe volume create $volume | Out-Null
        }
        # unpacked inside Linux, so that file owners survive
        docker.exe run --rm -v "${stage}:/stage:ro" -v "${volume}:/restore" --entrypoint tar mariadb:11.4 --numeric-owner -C /restore -xpf "/stage/$file"
        if ($LASTEXITCODE -ne 0) { Die "Could not restore $file. The old head still has everything" }
    }
    # settings last: their presence marks this head as set up
    tar.exe -xf (Join-Path $stage 'app.tar') -C $Dir
    Remove-Item (Join-Path $Dir 'docker-compose.override.yml'), (Join-Path $Dir 'Caddyfile') -ErrorAction SilentlyContinue
    $envFile = Join-Path $Dir '.env'
    $lines = @(Get-Content $envFile | ForEach-Object { $_ -replace '^TS_IP=.*', "TS_IP=$($script:Ip)" -replace '^TS_NAME=.*', "TS_NAME=$fullName" })
    Write-Lines $envFile $lines
    Remove-Item $stage -Recurse -Force
    Initialize-Head
}

switch ($Arguments[0]) {
    'head' { Test-Requirements; Initialize-Head }
    'move-in' { Test-Requirements; Move-In }
    'node' {
        if ($Arguments.Count -ne 3) { Die 'Use: node <secret> <head-address>, copied from the line the head printed' }
        Test-Requirements
        Join-Pool $Arguments[1] $Arguments[2]
    }
    default { Die 'Use: head | node <secret> <head-address> | move-in. Sharing and move-out are Linux only' }
}
Write-Host "`nKeep this PC on, awake and signed in. In Docker Desktop's settings, turn on starting at sign-in."
