<#
.SYNOPSIS
  Runs auto-deploy.ps1 against throwaway repos and a fake docker.
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\test-auto-deploy.ps1
  -Part flow / names runs one half; the halves can run side by side.
#>
param([ValidateSet('all', 'flow', 'names')][string]$Part = 'all')
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) "auto-deploy-test-$PID"
$dev = Join-Path $root 'dev'
$nuc = Join-Path $root 'nuc'
$dockerLog = Join-Path $root 'docker.log'
$approvedFile = Join-Path $root 'local\MoonTV\approved-sha'
$heldFile = Join-Path $nuc 'logs\held'
$script:failures = 0

function Invoke-Git {
  param([string]$Dir, [string[]]$Arguments)
  $ErrorActionPreference = 'Continue'
  $out = & git -C $Dir @Arguments 2>$null
  if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed" }
  return "$out".Trim()
}

function Push-Change {
  param([string[]]$Files, [switch]$Delete)
  foreach ($f in $Files) {
    $path = Join-Path $dev $f
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    if ($Delete) {
      Remove-Item -LiteralPath $path
      $parent = Split-Path $path
      if ($parent -ne $dev -and -not (Get-ChildItem -LiteralPath $parent -Force)) { Remove-Item -LiteralPath $parent }
    } else { Add-Content -LiteralPath $path -Value "# $([guid]::NewGuid())" -Encoding ASCII }
  }
  Invoke-Git $dev @('add', '-A') | Out-Null
  Invoke-Git $dev @('commit', '-q', '-m', 'change') | Out-Null
  Invoke-Git $dev @('push', '-q', 'origin', 'app') | Out-Null
  return Invoke-Git $dev @('rev-parse', 'HEAD')
}

function Approve {
  param([string]$Sha)
  New-Item -ItemType Directory -Path (Split-Path $approvedFile) -Force | Out-Null
  Set-Content -LiteralPath $approvedFile -Value $Sha -Encoding ASCII
}

# Runs the script once and checks which commit is checked out, whether docker
# compose ran, and which commit (if any) is waiting for approval.
function Assert-Run {
  param([string]$Name, [string]$Head, [bool]$Deployed, [string]$Held = '')
  Remove-Item -LiteralPath $dockerLog -ErrorAction SilentlyContinue
  & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $nuc 'scripts\auto-deploy.ps1') -Branch app | Out-Null
  $code = $LASTEXITCODE
  $actualHead = Invoke-Git $nuc @('rev-parse', 'HEAD')
  $ran = (Test-Path $dockerLog) -and [bool](Select-String -LiteralPath $dockerLog -Pattern 'up -d --build' -Quiet)
  $waiting = if (Test-Path $heldFile) { "$(Get-Content $heldFile -TotalCount 1)" } else { '' }
  $ok = $actualHead -eq $Head -and $ran -eq $Deployed -and $waiting -eq $Held -and $code -eq [int][bool]$Held
  if (-not $ok) { $script:failures++ }
  Write-Host ('{0} {1}' -f $(if ($ok) { 'ok  ' } else { 'FAIL' }), $Name)
  if (-not $ok) { Write-Host "     head=$actualHead deployed=$ran held='$waiting' exit=$code" }
}

$saved = $env:PATH, $env:LOCALAPPDATA
try {
  $bin = Join-Path $root 'bin'
  New-Item -ItemType Directory -Path $bin, $dev -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $bin 'docker.cmd') -Encoding ASCII -Value @(
    "@echo %*>>`"$dockerLog`"", '@if "%1"=="compose" for /L %%i in (1,1,60) do @echo build line %%i', '@exit /b 0')
  $env:PATH = "$bin;$env:PATH"
  $env:LOCALAPPDATA = Join-Path $root 'local'
  foreach ($who in 'AUTHOR', 'COMMITTER') {
    Set-Item "env:GIT_${who}_NAME" 'test'
    Set-Item "env:GIT_${who}_EMAIL" 'test@example.invalid'
  }

  Invoke-Git $root @('init', '-q', '--bare', 'origin.git') | Out-Null
  Invoke-Git $dev @('init', '-q') | Out-Null
  Invoke-Git $dev @('checkout', '-q', '-b', 'app') | Out-Null
  Invoke-Git $dev @('remote', 'add', 'origin', (Join-Path $root 'origin.git')) | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $dev 'scripts') | Out-Null
  Copy-Item (Join-Path $PSScriptRoot 'auto-deploy.ps1') (Join-Path $dev 'scripts')
  Set-Content -LiteralPath (Join-Path $dev '.gitignore') -Value 'logs/' -Encoding ASCII
  $first = Push-Change @('docker-compose.yml', 'src\a.ts')
  Invoke-Git $root @('clone', '-q', '-b', 'app', 'origin.git', 'nuc') | Out-Null

  Assert-Run 'first run deploys the current commit' $first $true
  if ($Part -ne 'names') {
    Assert-Run 'nothing new: nothing happens' $first $false
    $c = Push-Change @('src\a.ts', 'VERSION.txt', 'docs\auto-deploy.md', 'services\kazumi-bridge\app.py')
    Assert-Run 'ordinary change deploys by itself' $c $true

    $c = Push-Change @('src\a.ts')
    $log = Join-Path $nuc 'logs\auto-deploy.log'
    Add-Content -LiteralPath $log -Value (1..3000 | ForEach-Object { 'filler ' + 'x' * 80 }) -Encoding UTF8
    $reader = Start-Job -ArgumentList $log -ScriptBlock { while ($true) { Get-Content -LiteralPath $args[0] | Out-Null; 'read' } }
    while (-not (Receive-Job $reader)) { Start-Sleep -Milliseconds 200 }
    Assert-Run 'someone reading the log does not stop a deployment' $c $true
    Stop-Job $reader; Remove-Job $reader

    $held = Push-Change @('docker-compose.yml')
    Assert-Run 'compose change is held' $c $false $held
    Assert-Run 'still held on the next run' $c $false $held
    Approve $c
    Assert-Run 'approval of another commit does not count' $c $false $held
    Approve $held
    Assert-Run 'approved commit deploys' $held $true
    Assert-Run 'and only once' $held $false

    $a = Push-Change @('scripts\auto-deploy.ps1')
    Assert-Run 'change to this script is held' $held $false $a
    Approve $a
    $b = Push-Change @('src\a.ts')
    Assert-Run 'ordinary commit on top of an approved one deploys' $b $true

    $a = Push-Change @('Dockerfile')
    Approve $a
    $b2 = Push-Change @('services\kazumi-bridge\Dockerfile')
    Assert-Run 'held again when a later commit touches such a file' $b $false $b2
    Approve $b2
    Assert-Run 'approving the later commit covers both' $b2 $true
  }
  if ($Part -ne 'flow') {
    # The checkout never moves here, so each run sees only the file just pushed.
    $before = Invoke-Git $nuc @('rev-parse', 'HEAD')
    Set-Content -LiteralPath (Join-Path $dev '.gitignore') -Value '' -Encoding ASCII
    $names = 'Docker-Compose.Prod.YAML', '.env', '.dockerignore', '.gitattributes', '.gitmodules', 'logs', 'logs\deployed-sha',
      '.env.kazumi\x', 'services\kazumi-bridge\HEAD',
      'tools\git.exe', 'start.bat', "x$([char]0x5668)\compose.yml", "scripts\$([char]0x5668).mjs"
    foreach ($name in $names) {
      $sha = Push-Change @($name)
      $label = -join ($name.ToCharArray() | ForEach-Object { if ([int]$_ -gt 126) { '?' } else { $_ } })
      Assert-Run "held: $label" $before $false $sha
      $undone = Push-Change @($name) -Delete
    }
    Assert-Run 'nothing left to approve once it is undone' $undone $true
  }
} finally {
  $env:PATH, $env:LOCALAPPDATA = $saved
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failures) { Write-Host "$script:failures failed"; exit 1 }
Write-Host 'all passed'
