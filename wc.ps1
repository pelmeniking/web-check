<#
.SYNOPSIS
    Simple website check: DNS, TCP, TLS certificate and HTTP status.

.DESCRIPTION
    Checks a host or URL step by step and stops at the first hard failure:
      DNS   - name resolution (IPv4 and IPv6)
      TCP   - connection to the port, with timeout
      TLS   - handshake and certificate validation (name, chain, expiry)
      HTTP  - status code, following redirects

    The exit code ($LASTEXITCODE) is 0 if every check passed (warnings allowed)
    and 1 otherwise.

.PARAMETER Target
    Host name, host:port or full URL. Without a scheme, https:// is assumed.

.PARAMETER Port
    Overrides the port from the URL (default: 443 for https, 80 for http).

.PARAMETER TimeoutSec
    Timeout in seconds for each network step. Default: 5.

.PARAMETER CertWarnDays
    Warn if the certificate expires within this many days. Default: 14.

.PARAMETER PassThru
    Also writes one result object per target to the pipeline.

.EXAMPLE
    wc example.com

.EXAMPLE
    wc https://example.com:8443/health -TimeoutSec 10

.EXAMPLE
    'example.com', 'github.com' | wc -PassThru | Format-Table Host, Dns, Tcp, Tls, Http, HttpStatus
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)]
    [Alias('HostName', 'Url')]
    [string[]]$Target,

    [ValidateRange(1, 65535)]
    [int]$Port,

    [ValidateRange(1, 120)]
    [int]$TimeoutSec = 5,

    [ValidateRange(0, 365)]
    [int]$CertWarnDays = 14,

    [switch]$PassThru
)

begin {
    $anyFailed = $false
    $timeoutMs = $TimeoutSec * 1000
    $isWindowsOs = $env:OS -eq 'Windows_NT'
    $curlName = if ($isWindowsOs) { 'curl.exe' } else { 'curl' }
    $nullDevice = if ($isWindowsOs) { 'NUL' } else { '/dev/null' }
    $statusColors = @{ OK = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; SKIP = 'DarkGray' }
    $curlErrors = @{
        6  = 'could not resolve host'
        7  = 'connection failed'
        28 = 'timeout'
        35 = 'TLS handshake failed'
        47 = 'too many redirects'
        52 = 'empty reply from server'
        56 = 'connection reset'
    }

    function Write-Step {
        param([string]$Name, [string]$Status, [string]$Detail)
        Write-Host ('{0,-5} ' -f $Name) -NoNewline
        Write-Host ('{0,-5} ' -f $Status) -ForegroundColor $statusColors[$Status] -NoNewline
        Write-Host $Detail
    }

    function Get-ErrorMessage {
        param($ErrorRecord)
        $ex = $ErrorRecord.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        return $ex.Message
    }

    function Test-WebTarget {
        param([string]$InputTarget)

        $result = [ordered]@{
            Target        = $InputTarget
            Host          = $null
            Port          = $null
            IPAddress     = @()
            Dns           = 'SKIP'
            Tcp           = 'SKIP'
            TcpMs         = $null
            Tls           = 'SKIP'
            TlsProtocol   = $null
            CertSubject   = $null
            CertIssuer    = $null
            CertExpires   = $null
            CertDaysLeft  = $null
            Http          = 'SKIP'
            HttpStatus    = $null
            RedirectChain = @()
            FinalUrl      = $null
            Success       = $false
        }

        Write-Host '===== WEB CHECK =====' -ForegroundColor Cyan

        # --- Parse target -----------------------------------------------------
        $raw = $InputTarget.Trim()
        if ($raw -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $raw = "https://$raw" }

        $uri = $null
        $parsed = [uri]::TryCreate($raw, [System.UriKind]::Absolute, [ref]$uri)
        if (-not $parsed -or -not $uri.Host -or $uri.Scheme -notin @('http', 'https')) {
            Write-Host "Invalid target: $InputTarget" -ForegroundColor Red
            Write-Host ''
            $result.Dns = 'FAIL'
            return [pscustomobject]$result
        }
        if ($script:PortOverride) {
            $builder = New-Object System.UriBuilder $uri
            $builder.Port = $script:PortOverride
            $uri = $builder.Uri
        }

        $hostName = $uri.IdnHost
        $useTls = $uri.Scheme -eq 'https'
        $result.Host = $hostName
        $result.Port = $uri.Port

        Write-Host "Target: $($uri.AbsoluteUri)" -ForegroundColor DarkGray
        Write-Host ''

        # --- DNS --------------------------------------------------------------
        $addresses = @()
        $literalIp = $null
        if ([System.Net.IPAddress]::TryParse($hostName.Trim('[', ']'), [ref]$literalIp)) {
            $addresses = @($literalIp)
            Write-Step 'DNS' 'SKIP' 'target is an IP address'
        }
        else {
            try {
                $addresses = @([System.Net.Dns]::GetHostAddresses($hostName))
                if ($addresses.Count -eq 0) { throw 'no addresses returned' }
                $result.Dns = 'OK'
                Write-Step 'DNS' 'OK' ($addresses -join ', ')
            }
            catch {
                $result.Dns = 'FAIL'
                Write-Step 'DNS' 'FAIL' (Get-ErrorMessage $_)
            }
        }
        $result.IPAddress = @($addresses | ForEach-Object { $_.ToString() })

        # --- TCP --------------------------------------------------------------
        $client = $null
        if ($addresses.Count -gt 0) {
            # IPv4 first, at most four attempts
            $candidates = @($addresses | Sort-Object { $_.AddressFamily -ne 'InterNetwork' } | Select-Object -First 4)
            $lastError = 'no address to connect to'
            foreach ($address in $candidates) {
                $attempt = New-Object System.Net.Sockets.TcpClient($address.AddressFamily)
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                try {
                    $task = $attempt.ConnectAsync($address, $uri.Port)
                    if (-not $task.Wait($timeoutMs)) { throw "timeout after ${TimeoutSec}s" }
                    $watch.Stop()
                    $client = $attempt
                    $result.Tcp = 'OK'
                    $result.TcpMs = [int]$watch.ElapsedMilliseconds
                    Write-Step 'TCP' 'OK' ("{0} port {1} ({2} ms)" -f $address, $uri.Port, $result.TcpMs)
                    break
                }
                catch {
                    $lastError = "{0} port {1}: {2}" -f $address, $uri.Port, (Get-ErrorMessage $_)
                    $attempt.Close()
                }
            }
            if (-not $client) {
                $result.Tcp = 'FAIL'
                Write-Step 'TCP' 'FAIL' $lastError
            }
        }
        else {
            Write-Step 'TCP' 'SKIP' 'no address'
        }

        # --- TLS --------------------------------------------------------------
        if ($client -and $useTls) {
            $script:tlsPolicyErrors = $null
            $script:tlsChainStatus = @()
            # Accept every certificate here so the handshake completes and the
            # certificate can be inspected; the verdict comes from the errors.
            $callback = [System.Net.Security.RemoteCertificateValidationCallback] {
                param($sender, $certificate, $chain, $errors)
                $script:tlsPolicyErrors = $errors
                # The chain is only valid inside the callback, so copy its findings now
                $script:tlsChainStatus = @($chain.ChainStatus | ForEach-Object { $_.Status.ToString() } | Select-Object -Unique)
                $true
            }
            $ssl = $null
            try {
                $stream = $client.GetStream()
                $stream.ReadTimeout = $timeoutMs
                $stream.WriteTimeout = $timeoutMs
                $ssl = New-Object System.Net.Security.SslStream($stream, $false, $callback)
                $ssl.AuthenticateAsClient($hostName)

                $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
                $daysLeft = [int][math]::Floor(($cert.NotAfter - (Get-Date)).TotalDays)
                $result.TlsProtocol = $ssl.SslProtocol.ToString()
                $result.CertSubject = $cert.GetNameInfo('SimpleName', $false)
                $result.CertIssuer = $cert.GetNameInfo('SimpleName', $true)
                $result.CertExpires = $cert.NotAfter
                $result.CertDaysLeft = $daysLeft

                $expiry = if ($daysLeft -lt 0) {
                    "expired {0:yyyy-MM-dd} ({1} days ago)" -f $cert.NotAfter, (-$daysLeft)
                }
                else {
                    "expires {0:yyyy-MM-dd} ({1} days)" -f $cert.NotAfter, $daysLeft
                }
                $detail = "{0}, {1} (issuer: {2}), {3}" -f `
                    $result.TlsProtocol, $result.CertSubject, $result.CertIssuer, $expiry

                if ("$script:tlsPolicyErrors" -ne 'None') {
                    $result.Tls = 'FAIL'
                    $reason = "$script:tlsPolicyErrors"
                    if ($script:tlsChainStatus.Count -gt 0) { $reason += " [$($script:tlsChainStatus -join ', ')]" }
                    $detail = "certificate invalid: $reason - $detail"
                }
                elseif ($daysLeft -lt $CertWarnDays) {
                    $result.Tls = 'WARN'
                    $detail = "certificate expires soon - $detail"
                }
                else {
                    $result.Tls = 'OK'
                }
                Write-Step 'TLS' $result.Tls $detail
            }
            catch {
                $result.Tls = 'FAIL'
                Write-Step 'TLS' 'FAIL' ("handshake failed: {0}" -f (Get-ErrorMessage $_))
            }
            finally {
                if ($ssl) { $ssl.Dispose() }
            }
        }
        elseif ($client) {
            Write-Step 'TLS' 'SKIP' 'plain http'
        }
        else {
            Write-Step 'TLS' 'SKIP' 'no connection'
        }
        if ($client) { $client.Close() }

        # --- HTTP -------------------------------------------------------------
        if ($result.Tcp -ne 'OK') {
            Write-Step 'HTTP' 'SKIP' 'no connection'
        }
        elseif (-not (Get-Command $curlName -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Step 'HTTP' 'SKIP' "$curlName not found"
        }
        else {
            # -k on purpose: the certificate is judged by the TLS step above, so
            # the HTTP status is still reported for sites with a bad certificate.
            $curlArgs = @(
                '-sS', '-k', '-L', '--max-redirs', '10',
                '--connect-timeout', $TimeoutSec, '--max-time', ($TimeoutSec * 4),
                '--suppress-connect-headers',
                '-D', '-', '-o', $nullDevice,
                '-w', '\nWC_FINAL_URL=%{url_effective}\n',
                $uri.AbsoluteUri
            )
            $output = @(& $curlName @curlArgs 2>$null)
            $curlExit = $LASTEXITCODE

            $codes = @()
            foreach ($line in $output) {
                if ("$line" -match '^HTTP/\S+\s+(\d{3})') {
                    $code = [int]$Matches[1]
                    if ($code -ge 200) { $codes += $code }   # ignore 1xx interim responses
                }
                elseif ("$line" -match '^WC_FINAL_URL=(.+)$') {
                    $result.FinalUrl = $Matches[1].Trim()
                }
            }

            if ($codes.Count -eq 0) {
                $reason = $curlErrors[$curlExit]
                if (-not $reason) { $reason = 'request failed' }
                $result.Http = 'FAIL'
                Write-Step 'HTTP' 'FAIL' "no response ($reason, curl exit code $curlExit)"
            }
            else {
                $final = $codes[-1]
                $result.HttpStatus = $final
                $result.RedirectChain = $codes
                if ($final -lt 300) { $result.Http = 'OK' }
                elseif ($final -lt 400) { $result.Http = 'WARN' }
                else { $result.Http = 'FAIL' }

                $detail = $codes -join ' -> '
                if ($codes.Count -gt 1 -and $result.FinalUrl) { $detail += "  ($($result.FinalUrl))" }
                if ($curlExit -eq 47) { $detail += '  (too many redirects)' }
                Write-Step 'HTTP' $result.Http $detail
            }
        }

        # --- Summary ----------------------------------------------------------
        $states = @($result.Dns, $result.Tcp, $result.Tls, $result.Http)
        $result.Success = ($states -notcontains 'FAIL') -and ($result.Tcp -eq 'OK')

        Write-Host ''
        Write-Host '===== SUMMARY =====' -ForegroundColor Cyan
        $stepNames = @('DNS', 'TCP', 'TLS', 'HTTP')
        for ($i = 0; $i -lt $stepNames.Count; $i++) {
            if ($i -gt 0) { Write-Host ' | ' -NoNewline }
            Write-Host "$($stepNames[$i]) " -NoNewline
            Write-Host $states[$i] -ForegroundColor $statusColors[$states[$i]] -NoNewline
        }
        Write-Host ''
        Write-Host ''

        return [pscustomobject]$result
    }

    $script:PortOverride = if ($PSBoundParameters.ContainsKey('Port')) { $Port } else { $null }
}

process {
    foreach ($item in $Target) {
        $checkResult = Test-WebTarget -InputTarget $item
        if (-not $checkResult.Success) { $anyFailed = $true }
        if ($PassThru) { $checkResult }
    }
}

end {
    $exitCode = if ($anyFailed) { 1 } else { 0 }
    if ($PassThru) {
        # 'exit' would cut off downstream pipeline commands (Format-Table, ...)
        $global:LASTEXITCODE = $exitCode
    }
    else {
        exit $exitCode
    }
}
