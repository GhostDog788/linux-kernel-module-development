param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("desktop", "server")]
    [string]$Target,

    [string]$PipeName,

    [int]$Port = 0,

    [string]$ListenAddress = "127.0.0.1",

    [int]$PipeConnectTimeoutMs = 30000
)

$ErrorActionPreference = "Stop"

$Defaults = @{
    desktop = @{
        PipeName = "kgdb-desktop"
        Port = 5510
    }
    server = @{
        PipeName = "kgdb-server"
        Port = 5520
    }
}

if (-not $PipeName) {
    $PipeName = $Defaults[$Target].PipeName
}

if ($Port -eq 0) {
    $Port = $Defaults[$Target].Port
}

if ($PipeName -match '^\\\\[^\\]+\\pipe\\(.+)$') {
    $PipeName = $Matches[1]
}

$Address = [System.Net.IPAddress]::Parse($ListenAddress)
$Listener = [System.Net.Sockets.TcpListener]::new($Address, $Port)

function Close-Quietly($Resource) {
    if ($null -ne $Resource) {
        try {
            $Resource.Dispose()
        } catch {
        }
    }
}

Write-Host "Starting KGDB bridge for $Target"
Write-Host "  TCP:  ${ListenAddress}:${Port}"
Write-Host "  Pipe: \\.\pipe\$PipeName"
Write-Host "Press Ctrl+C to stop."

$Listener.Start()

try {
    while ($true) {
        Write-Host "Waiting for GDB TCP connection..."
        $TcpClient = $Listener.AcceptTcpClient()
        $PipeClient = $null
        $NetworkStream = $null

        try {
            $Remote = $TcpClient.Client.RemoteEndPoint
            Write-Host "GDB connected from $Remote; connecting to \\.\pipe\$PipeName..."

            $PipeClient = [System.IO.Pipes.NamedPipeClientStream]::new(
                ".",
                $PipeName,
                [System.IO.Pipes.PipeDirection]::InOut,
                [System.IO.Pipes.PipeOptions]::Asynchronous
            )
            $PipeClient.Connect($PipeConnectTimeoutMs)
            Write-Host "Named pipe connected. Forwarding bytes until one side closes."

            $NetworkStream = $TcpClient.GetStream()
            $TcpToPipe = $NetworkStream.CopyToAsync($PipeClient)
            $PipeToTcp = $PipeClient.CopyToAsync($NetworkStream)
            $PumpTasks = [System.Threading.Tasks.Task[]]@($TcpToPipe, $PipeToTcp)

            [void][System.Threading.Tasks.Task]::WaitAny($PumpTasks)
            Write-Host "Bridge connection closed."
        } catch {
            Write-Host "Bridge connection failed: $($_.Exception.Message)"
        } finally {
            Close-Quietly $NetworkStream
            Close-Quietly $PipeClient
            Close-Quietly $TcpClient
        }
    }
} finally {
    $Listener.Stop()
}
