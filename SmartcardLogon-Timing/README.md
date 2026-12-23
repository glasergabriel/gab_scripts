# SmartcardLogon-Timing

Shows where the time goes in a slow Windows logon with a smartcard. Read-only.

## Run

On the slow PC, with the card inserted, in an elevated Windows PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\Get-SmartcardLogonTiming.ps1
```

Options: `-Last 10` (logons to show, default 5), `-SlowSeconds 45` (limit,
default 30), `-SkipNetworkTests`, `-Debug` (mails the output; copy
`Get-SmartcardLogonTiming.settings.example.psd1` to
`Get-SmartcardLogonTiming.settings.psd1` first). The mail has
names, addresses, paths and URLs replaced by placeholders such as
`<computer-1>`; the console shows the real ones.

To see why reading the card is slow (for example over RDP), add `-CardTest`:

```powershell
powershell -ExecutionPolicy Bypass -File .\Get-SmartcardLogonTiming.ps1 -CardTest
```

It times `certutil -scinfo -silent` and lists each wait of 2 seconds or more,
with certificate checks from the CAPI2 log if that is on.

Exit code 1 means at least one slow logon, so a deploy tool can flag the PC.
2 means no logons were found.

## For the RDS farm admin

Laptop -> farm -> PC: this collects what the farm server can tell. Copy the
`SmartcardLogon-Timing` and `Common` folders to the farm server, then in an
elevated Windows PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\Get-SmartcardLogonTiming.ps1 -Farm -User DOMAIN\name -PC pcname
```

It shows only that user's logons, plus the server's smart card services,
drivers, redirection policy and the network delay to the PC and to the client.
Send back `Get-SmartcardLogonTiming.farm.txt` (names are masked).

An admin who has a smartcard can also time the first leg: connect to the farm
server from a laptop with the card redirected and add `-CardTest`.

## Turn on the certificate log

Smartcard logons often wait on certificate revocation checks. Windows records
them only when the CAPI2 log is on (elevated):

```powershell
wevtutil set-log Microsoft-Windows-CAPI2/Operational /enabled:true /maxsize:52428800
```

Then log off, log on, and run the script again. Turn it off afterwards with
`/enabled:false`.

## Reading the result

| Slow part | Look at |
|-----------|---------|
| Authentication | Card reader and middleware, domain controller lookup, DC certificate, revocation URLs |
| User profile | Profile size, roaming profile share |
| Group Policy, GP extension | The named extension (drive maps, printers, software) |
| GP script | The logon script |
| Winlogon: name | The software behind that subscriber |
| "certificate check took" | The URL in the line: blocked by proxy or firewall, or offline |

Stages can overlap, so they do not add up to the total.

## Limits

- Not measured: time before you press Enter on the PIN, and time after the
  desktop appears (startup programs).
- The network checks use the certificates of the account running the script.
  If you elevate with another account, the card user's certificate is not
  there: run it once more without elevation as the card user.
- `ldap:` revocation URLs are not tested.
