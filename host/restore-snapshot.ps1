param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("desktop", "server")]
    [string]$Target,

    [switch]$StartAfterRestore
)

$ErrorActionPreference = "Stop"

$Vmrun = "C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe"

$Targets = @{
    desktop = @{
        VmxPath = "C:\Users\dor\Documents\Virtual Machines\Ubuntu-Main\Ubuntu-Main.vmx"
        Snapshot = "clean-debug"
    }
    server = @{
        VmxPath = "C:\Users\dor\Documents\Virtual Machines\ubuntu-server\ubuntu-server.vmx"
        Snapshot = "clean-debug"
    }
}

if (-not (Test-Path -LiteralPath $Vmrun)) {
    throw "vmrun.exe was not found at '$Vmrun'"
}

$Config = $Targets[$Target]
if (-not $Config) {
    throw "Unknown target '$Target'"
}

if ($Config.VmxPath -like "C:\Path\To\*") {
    throw "Edit host/restore-snapshot.ps1 and set the real VMX path for '$Target'"
}

if (-not (Test-Path -LiteralPath $Config.VmxPath)) {
    throw "VMX path does not exist: '$($Config.VmxPath)'"
}

Write-Host "Stopping $Target if it is running..."
& $Vmrun -T ws stop $Config.VmxPath soft
if ($LASTEXITCODE -ne 0) {
    Write-Host "Soft stop failed or VM was not running; continuing to snapshot revert."
}

Write-Host "Reverting $Target to snapshot '$($Config.Snapshot)'..."
& $Vmrun -T ws revertToSnapshot $Config.VmxPath $Config.Snapshot
if ($LASTEXITCODE -ne 0) {
    throw "Snapshot revert failed with exit code $LASTEXITCODE"
}

if ($StartAfterRestore) {
    Write-Host "Starting $Target..."
    & $Vmrun -T ws start $Config.VmxPath
    if ($LASTEXITCODE -ne 0) {
        throw "VM start failed with exit code $LASTEXITCODE"
    }
}

Write-Host "Snapshot restore complete for $Target."

