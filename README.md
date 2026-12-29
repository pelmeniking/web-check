# web-check

Simple website check for PowerShell. It tests a host or URL step by step and
shows where a connection breaks:

| Step | What is checked |
|------|-----------------|
| DNS  | Name resolution (IPv4 and IPv6) |
| TCP  | Connection to the port, with timeout |
| TLS  | Handshake and certificate: name, chain, expiry date |
| HTTP | Status code, including the redirect chain |

## Requirements

- Windows PowerShell 5.1 or PowerShell 7
- `curl.exe` for the HTTP step (included in Windows 10 1803 and later)

## Installation

Copy `wc.ps1` into a folder that is in your `PATH`, for example `C:\Tools`.
After that the command `wc` works in every PowerShell window. No profile
function is needed.

If you do not want to change `PATH`, add an alias to your PowerShell profile
instead (`notepad $PROFILE`):

```powershell
Set-Alias wc C:\Tools\wc.ps1
```

## Usage

```powershell
wc example.com
wc https://example.com/login
wc example.com:8443
wc example.com -Port 8443 -TimeoutSec 10
wc http://intranet.local
```

Without a scheme, `https://` is assumed. A port and path in the URL are used
for the check.

| Parameter       | Default | Meaning |
|-----------------|---------|---------|
| `-Target`       |         | Host, `host:port` or URL. Accepts pipeline input. |
| `-Port`         | 443 / 80 | Overrides the port from the URL. |
| `-TimeoutSec`   | 5       | Timeout per network step. |
| `-CertWarnDays` | 14      | Warn if the certificate expires within this many days. |
| `-PassThru`     |         | Also return one result object per target. |

## Example output

```text
PS> wc example.com
===== WEB CHECK =====
Target: https://example.com/

DNS   OK    104.18.26.120, 104.18.27.120
TCP   OK    104.18.26.120 port 443 (14 ms)
TLS   OK    Tls13, example.com (issuer: Example CA), expires 2027-01-15 (60 days)
HTTP  OK    200

===== SUMMARY =====
DNS OK | TCP OK | TLS OK | HTTP OK
```

Each step reports one of these states:

- `OK`: the step passed.
- `WARN`: it works, but needs attention. The certificate expires soon, or the
  final response is still a redirect.
- `FAIL`: the step failed. Later steps that depend on it are skipped. An
  invalid certificate is a `FAIL`, but the HTTP status is still shown.
- `SKIP`: the step does not apply (IP address as target, plain `http://`) or
  an earlier step failed.

HTTP status codes of 400 and above count as `FAIL`.

## Use in scripts

The exit code is `0` if no step failed and `1` otherwise:

```powershell
wc example.com
if ($LASTEXITCODE -ne 0) { Write-Warning 'example.com has a problem' }
```

With `-PassThru` you get objects for further processing:

```powershell
'example.com', 'github.com' | wc -PassThru |
    Format-Table Host, Dns, Tcp, Tls, Http, HttpStatus, CertDaysLeft
```

The object contains `Target`, `Host`, `Port`, `IPAddress`, `Dns`, `Tcp`,
`TcpMs`, `Tls`, `TlsProtocol`, `CertSubject`, `CertIssuer`, `CertExpires`,
`CertDaysLeft`, `Http`, `HttpStatus`, `RedirectChain`, `FinalUrl` and
`Success`.
