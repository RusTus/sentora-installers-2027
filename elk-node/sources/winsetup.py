"""Sentora Elk node: the setup script (PowerShell) for one domain controller's Winlogbeat.

winsetup.py NODE-ADDRESS DC-ADDRESS NODE-CA.crt DC.crt DC.key > sentora-dc-ADDRESS.ps1
winsetup.py NODE-ADDRESS SERVER-ADDRESS NODE-CA.crt SERVER.crt SERVER.key server > sentora-srv-ADDRESS.ps1   (a member server)
winsetup.py NODE-ADDRESS DC-ADDRESS NODE-CA.crt DC.crt DC.key dns 'C:\\DNSLogs\\dns.log' > sentora-dcdns-ADDRESS.ps1
    (Filebeat on that DC for its DNS server's debug log: who asked what; the same certificate and port as Winlogbeat)

The script finds winlogbeat.exe (C:\\winlogbeat, or -Folder), writes the certificates (the key readable by SYSTEM and
Administrators only) and winlogbeat.yml for this node, installs and starts the Winlogbeat service, tests the connection
and shows which of the audit settings the dashboards need are off. Written by RusTus, 2026-11-21. GPL-3.0.
"""
import ipaddress, re, sys

node, dc, ca_f, crt_f, key_f = sys.argv[1:6]
SERVER = len(sys.argv) > 6 and sys.argv[6] == "server"
DNS = len(sys.argv) > 7 and sys.argv[6] == "dns"
if DNS:
    DNSLOG = sys.argv[7]
    # (a plain Windows path: a drive, then folders and a file name; nothing that could leave its quotes)
    assert re.fullmatch(r"[A-Za-z]:\\[A-Za-z0-9 _().\\-]{1,200}", DNSLOG) and ".." not in DNSLOG
ipaddress.ip_address(node), ipaddress.ip_address(dc)
ca, crt, key = (open(f).read().strip() for f in (ca_f, crt_f, key_f))
for pem in (ca, crt, key):
    assert pem.startswith("-----BEGIN ") and "'@" not in pem

# The events the dashboards and alerts use (Winlogbeat takes at most 22 ids and ranges in one list). Left out on purpose
# (the owner's audit, 2026-12-11; about 60% of a DC's Security log): logoffs 4634/4647, 4689 (process ended), 4769
# (service tickets), and logons other than at the keyboard (2) and remote desktop (10).
IDS = ("4624, 4625, 4740, 4767, 4720-4726, 4738, 4781, 4728-4729, 4732-4733, 4756-4757, 4768, 4771, 4776, 1102, 4719, 5136, "
       "4672, 4688, 4697-4698")
# Windows' per-user service templates (a copy of each is made for every logon session: not an install)
PERUSER = "|".join(["AarSvc", "BcastDVRUserService", "BluetoothUserService", "CaptureService", "cbdhsvc", "CDPUserSvc",
                    "CloudBackupRestoreSvc", "ConsentUxUserSvc", "CredentialEnrollmentManagerUserSvc", "DeviceAssociationBrokerSvc",
                    "DevicePickerUserSvc", "DevicesFlowUserSvc", "MessagingService", "NPSMSvc", "OneSyncSvc", "P9RdrService",
                    "PenService", "PimIndexMaintenanceSvc", "PrintWorkflowUserSvc", "UdkUserSvc", "UnistoreSvc", "UserDataSvc",
                    "WpnUserService", "webthreatdefusersvc"])

YML = r"""# Sentora Elk node: Winlogbeat on this domain controller (%(dc)s), sending to the Elk node %(node)s.
# Made by sentora-elk-node windows %(dc)s; run that again (and its new script) to change it.
winlogbeat.event_logs:
  - name: Security
    ignore_older: 72h
    event_id: %(ids)s
    processors:
      - drop_event:
          when:
            or:
              # (computer accounts, names ending in $: machines, not people)
              - regexp:
                  winlog.event_data.TargetUserName: '\$$'
              # (logons: only at the keyboard and remote desktop; network logons are every file share)
              - and:
                  - equals.winlog.event_id: "4624"
                  - not:
                      or:
                        - equals.winlog.event_data.LogonType: "2"
                        - equals.winlog.event_data.LogonType: "10"
              # (admin rights at logon: not computer accounts, SYSTEM, LOCAL SERVICE or NETWORK SERVICE)
              - and:
                  - equals.winlog.event_id: "4672"
                  - or:
                      - regexp:
                          winlog.event_data.SubjectUserName: '\$$'
                      - equals.winlog.event_data.SubjectUserSid: "S-1-5-18"
                      - equals.winlog.event_data.SubjectUserSid: "S-1-5-19"
                      - equals.winlog.event_data.SubjectUserSid: "S-1-5-20"
              # (Windows' own per-user services: at each logon the computer itself makes a copy of these for the session,
              #  named TEMPLATE_<session number in hex>, run by svchost; about 19 a logon. A service installed by anyone else
              #  or under any other name still comes through.)
              - and:
                  - equals.winlog.event_id: "4697"
                  - regexp:
                      winlog.event_data.SubjectUserName: '\$$'
                  - regexp:
                      winlog.event_data.ServiceName: '^(%(peruser)s)_[0-9a-fA-F]{4,8}$'
                  - regexp:
                      winlog.event_data.ServiceFileName: '(?i)^(%%systemroot%%|[a-z]:\\windows)\\system32\\svchost\.exe -k [a-z]+'
              # (NTLM checks: only the failed ones)
              - and:
                  - equals.winlog.event_id: "4776"
                  - equals.winlog.event_data.Status: "0x0"
  # (a service installed: also in the System log, with the account it runs as)
  - name: System
    ignore_older: 72h
    event_id: 7045
    processors:
      - drop_event:
          when:
            and:
              - regexp:
                  winlog.event_data.ServiceName: '^(%(peruser)s)_[0-9a-fA-F]{4,8}$'
              - regexp:
                  winlog.event_data.ImagePath: '(?i)^(%%systemroot%%|[a-z]:\\windows)\\system32\\svchost\.exe -k [a-z]+'
  # (PowerShell script blocks: those Windows finds suspicious always; every one when Script Block Logging is on)
  - name: Microsoft-Windows-PowerShell/Operational
    ignore_older: 72h
    event_id: 4104
processors:
  - add_locale: ~
  - drop_fields:
      fields: ["event.original", "winlog.api", "winlog.keywords", "winlog.opcode", "winlog.process", "winlog.activity_id", "winlog.task"]
      ignore_missing: true
output.logstash:
  hosts: ["%(node)s:6518"]
  ssl.enabled: true
  ssl.verification_mode: full
  ssl.supported_protocols: [TLSv1.2, TLSv1.3]
  ssl.certificate_authorities: ['SENTORA_DIR\sentora-elk-ca.crt']
  ssl.certificate: 'SENTORA_DIR\sentora-dc.crt'
  ssl.key: 'SENTORA_DIR\sentora-dc.key'
setup.ilm.enabled: false
setup.template.enabled: false
logging.level: warning
logging.to_files: true
logging.files:
  path: 'C:\ProgramData\winlogbeat\logs'
  keepfiles: 7
""" % {"dc": dc, "node": node, "ids": IDS, "peruser": PERUSER}

# A member server (sentora-elk-node windows-server): logons (at the keyboard, network, remote desktop) and failed ones,
# processes, services installed, PowerShell; services that crash or hang, unexpected restarts and blue screens, programs
# that crash or hang. Network logons (type 3) are every file share access: on a file server the biggest part by far.
YML_SERVER = r"""# Sentora Elk node: Winlogbeat on this server (%(dc)s), sending to the Elk node %(node)s.
# Made by sentora-elk-node windows-server %(dc)s; run that again (and its new script) to change it.
winlogbeat.event_logs:
  - name: Security
    ignore_older: 72h
    event_id: 4624, 4625, 4688, 4697
    processors:
      - drop_event:
          when:
            or:
              # (computer accounts, names ending in $: machines, not people)
              - regexp:
                  winlog.event_data.TargetUserName: '\$$'
              # (logons: at the keyboard, network (file shares) and remote desktop; not services, batch or unlocks)
              - and:
                  - equals.winlog.event_id: "4624"
                  - not:
                      or:
                        - equals.winlog.event_data.LogonType: "2"
                        - equals.winlog.event_data.LogonType: "3"
                        - equals.winlog.event_data.LogonType: "10"
              # (network logons of nobody: ANONYMOUS LOGON, the null sessions Windows makes itself)
              - and:
                  - equals.winlog.event_id: "4624"
                  - equals.winlog.event_data.TargetUserSid: "S-1-5-7"
              # (Windows' own per-user services, as on the domain controllers)
              - and:
                  - equals.winlog.event_id: "4697"
                  - regexp:
                      winlog.event_data.SubjectUserName: '\$$'
                  - regexp:
                      winlog.event_data.ServiceName: '^(%(peruser)s)_[0-9a-fA-F]{4,8}$'
                  - regexp:
                      winlog.event_data.ServiceFileName: '(?i)^(%%systemroot%%|[a-z]:\\windows)\\system32\\svchost\.exe -k [a-z]+'
  # (services that crashed (7031, 7034) or did not answer (7011), services installed (7045), an unexpected restart (41,
  #  6008) and a blue screen (1001))
  - name: System
    ignore_older: 72h
    event_id: 7031, 7034, 7011, 7045, 41, 6008, 1001
    processors:
      - drop_event:
          when:
            or:
              - and:
                  - equals.winlog.event_id: "7045"
                  - regexp:
                      winlog.event_data.ServiceName: '^(%(peruser)s)_[0-9a-fA-F]{4,8}$'
                  - regexp:
                      winlog.event_data.ImagePath: '(?i)^(%%systemroot%%|[a-z]:\\windows)\\system32\\svchost\.exe -k [a-z]+'
              # (1001 in the System log is a blue screen only from Windows Error Reporting)
              - and:
                  - equals.winlog.event_id: "1001"
                  - not:
                      equals.winlog.provider_name: "Microsoft-Windows-WER-SystemErrorReporting"
  # (programs that crashed (1000) or hung (1002))
  - name: Application
    ignore_older: 72h
    event_id: 1000, 1002
    processors:
      - drop_event:
          when:
            not:
              or:
                - equals.winlog.provider_name: "Application Error"
                - equals.winlog.provider_name: "Application Hang"
  - name: Microsoft-Windows-PowerShell/Operational
    ignore_older: 72h
    event_id: 4104
""" % {"dc": dc, "node": node, "peruser": PERUSER} + YML[YML.index("processors:\n  - add_locale"):]
if SERVER:
    YML = YML_SERVER

PS = r"""# Sentora Elk node: set up Winlogbeat on this %(what)s (%(dc)s) to send its events to %(node)s.
# Run as an administrator:  powershell -ExecutionPolicy Bypass -File .\sentora-%(pre)s-%(dc)s.ps1 [-Folder 'C:\winlogbeat']
# It holds this %(what)s's private key: delete this file once it ran.
param([string]$Folder = 'C:\winlogbeat')
$ErrorActionPreference = 'Stop'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this as an administrator (right-click PowerShell > Run as administrator).' }
$exe = Get-ChildItem -Path $Folder -Filter winlogbeat.exe -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $exe) { throw "winlogbeat.exe is not in $Folder. Unzip Winlogbeat (elastic.co/downloads/beats/winlogbeat, the Windows ZIP) there, or give -Folder." }
$dir = $exe.DirectoryName
$ver = (& $exe.FullName version) -join ' '
Write-Host "Winlogbeat: $ver in $dir"
if ($ver -match 'version (\d+)\.' -and [int]$Matches[1] -lt 8) { throw 'This Winlogbeat is older than 8: take 8 or newer (best the same as the Elk node, 9).' }

if (Get-Service winlogbeat -ErrorAction SilentlyContinue) { Stop-Service winlogbeat -ErrorAction SilentlyContinue }

# the certificates: the node's authority (to check the node), this %(what)s's own certificate and key
Set-Content -Path "$dir\sentora-elk-ca.crt" -Encoding ascii -Value @'
%(ca)s
'@
Set-Content -Path "$dir\sentora-dc.crt" -Encoding ascii -Value @'
%(crt)s
'@
Set-Content -Path "$dir\sentora-dc.key" -Encoding ascii -Value @'
%(key)s
'@
& icacls.exe "$dir\sentora-dc.key" /inheritance:r /grant:r '*S-1-5-18:R' '*S-1-5-32-544:R' | Out-Null

$yml = @'
%(yml)s
'@
Set-Content -Path "$dir\winlogbeat.yml" -Encoding ascii -Value $yml.Replace('SENTORA_DIR', $dir)

# the service (Winlogbeat's own script in its folder), started with the settings above
# (its script replaces a service set up before, so the service runs this folder with these settings)
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$dir\install-service-winlogbeat.ps1" | Out-Null
Set-Service winlogbeat -StartupType Automatic
& $exe.FullName test config -c "$dir\winlogbeat.yml" --path.home $dir
& $exe.FullName test output -c "$dir\winlogbeat.yml" --path.home $dir
Start-Service winlogbeat
Write-Host ''
Write-Host "Winlogbeat sends this %(what)s's events to %(node)s (service: $((Get-Service winlogbeat).Status))."

# the audit settings the dashboards need (set them in %(gpo)s if one is off)
Write-Host ''
Write-Host 'Audit settings (Computer Configuration > Policies > Windows Settings > Security Settings > Advanced Audit Policy):'
$need = @(%(need)s)
$all = & auditpol.exe /get /category:* /r | ConvertFrom-Csv
foreach ($n in $need) {
    $row = $all | Where-Object { $_.Subcategory -eq $n } | Select-Object -First 1
    $set = if ($row) { $row.'Inclusion Setting' } else { '?' }
    $ok = $set -match 'Success'
    Write-Host ('  {0,-36} {1}{2}' -f $n, $set, $(if ($ok) { '' } else { '   <- turn on Success and Failure' }))
}
# (4688 carries the command line only with this policy; PowerShell sends every script block only with Script Block Logging)
$cmd = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit' -Name ProcessCreationIncludeCmdLine_Enabled -ErrorAction SilentlyContinue
Write-Host ('  {0,-36} {1}' -f 'Command line in process events', $(if ($cmd -and $cmd.ProcessCreationIncludeCmdLine_Enabled -eq 1) { 'on' } else {
    'off   <- Administrative Templates > System > Audit Process Creation > Include command line in process creation events' }))
$sbl = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging' -Name EnableScriptBlockLogging -ErrorAction SilentlyContinue
Write-Host ('  {0,-36} {1}' -f 'PowerShell Script Block Logging', $(if ($sbl -and $sbl.EnableScriptBlockLogging -eq 1) { 'on (every script block)' } else {
    'off (only the suspicious ones)   <- Administrative Templates > Windows Components > Windows PowerShell > Turn on PowerShell Script Block Logging' }))
Write-Host ''
Write-Host "Done. On the Elk node: sentora-elk-node sources. Delete this file now (it holds this %(what)s's key)."
""" % {"dc": dc, "node": node, "ca": ca, "crt": crt, "key": key, "yml": YML.strip(),
       "what": "server" if SERVER else "domain controller", "pre": "srv" if SERVER else "dc",
       "gpo": "a Group Policy linked to the servers" if SERVER else "the Default Domain Controllers Policy",
       "need": "'Logon', 'Process Creation', 'Security System Extension'" if SERVER else
               "'Credential Validation', 'Kerberos Authentication Service', 'User Account Management',\n          'Security Group Management', "
               "'Logon', 'Special Logon', 'Account Lockout', 'Audit Policy Change',\n          'Directory Service Changes', 'Process Creation', "
               "'Security System Extension', 'Other Object Access Events'"}

# The DNS server's debug log (DNS Manager > the server > Properties > Debug Logging: packets, incoming, UDP and TCP, queries,
# requests): only its "PACKET ... Rcv" lines go (the questions it received), each read once. When the file is full the DNS
# server starts it again from empty: Filebeat sees it shrink, or its first bytes change, and reads the new one from the
# start, so nothing is sent twice. The first start sends what the file already holds (at most its size, from that DC).
YML_DNS = r"""# Sentora Elk node: Filebeat on this domain controller (%(dc)s) for its DNS questions, sending to the Elk node %(node)s.
# Made by sentora-elk-node windows-dns %(dc)s; run that again (and its new script) to change it.
filebeat.inputs:
  - type: filestream
    id: sentora-dns
    paths: ['%(log)s']
    include_lines: ['PACKET +[0-9A-Fa-f]+ +(UDP|TCP) +Rcv ']
    fields:
      sentora: dnslog
    prospector.scanner.check_interval: 5s
    close.on_state_change.inactive: 5m
    clean_removed: true
processors:
  - add_locale: ~
  - drop_fields:
      fields: ["agent", "ecs", "input", "log"]
      ignore_missing: true
output.logstash:
  hosts: ["%(node)s:6518"]
  ssl.enabled: true
  ssl.verification_mode: full
  ssl.supported_protocols: [TLSv1.2, TLSv1.3]
  ssl.certificate_authorities: ['SENTORA_DIR\sentora-elk-ca.crt']
  ssl.certificate: 'SENTORA_DIR\sentora-dc.crt'
  ssl.key: 'SENTORA_DIR\sentora-dc.key'
setup.ilm.enabled: false
setup.template.enabled: false
logging.level: warning
logging.to_files: true
logging.files:
  path: 'C:\ProgramData\filebeat\logs'
  keepfiles: 7
""" % {"dc": dc, "node": node, "log": DNSLOG} if DNS else ""

PS_DNS = r"""# Sentora Elk node: set up Filebeat on this domain controller (%(dc)s) to send its DNS questions to %(node)s.
# Run as an administrator:  powershell -ExecutionPolicy Bypass -File .\sentora-dcdns-%(dc)s.ps1 [-Folder 'C:\filebeat']
# It holds this domain controller's private key: delete this file once it ran.
param([string]$Folder = 'C:\filebeat')
$ErrorActionPreference = 'Stop'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this as an administrator (right-click PowerShell > Run as administrator).' }
$exe = Get-ChildItem -Path $Folder -Filter filebeat.exe -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $exe) { throw "filebeat.exe is not in $Folder. Unzip Filebeat (elastic.co/downloads/beats/filebeat, the Windows ZIP) there, or give -Folder." }
$dir = $exe.DirectoryName
$ver = (& $exe.FullName version) -join ' '
Write-Host "Filebeat: $ver in $dir"
if ($ver -match 'version (\d+)\.' -and [int]$Matches[1] -lt 8) { throw 'This Filebeat is older than 8: take 8 or newer (best the same as the Elk node, 9).' }

# the DNS server's debug log: it has to be on, writing to this file
$log = '%(log)s'
if (-not (Test-Path -LiteralPath $log)) {
    Write-Warning "$log is not there yet. In DNS Manager: this server > Properties > Debug Logging: Log packets for debugging; Incoming; UDP and TCP; Queries/Transfers; Request; File path $log. Filebeat starts reading once it appears." }

if (Get-Service filebeat -ErrorAction SilentlyContinue) { Stop-Service filebeat -ErrorAction SilentlyContinue }

# the certificates: the node's authority (to check the node), this domain controller's own certificate and key (as Winlogbeat's)
Set-Content -Path "$dir\sentora-elk-ca.crt" -Encoding ascii -Value @'
%(ca)s
'@
Set-Content -Path "$dir\sentora-dc.crt" -Encoding ascii -Value @'
%(crt)s
'@
Set-Content -Path "$dir\sentora-dc.key" -Encoding ascii -Value @'
%(key)s
'@
& icacls.exe "$dir\sentora-dc.key" /inheritance:r /grant:r '*S-1-5-18:R' '*S-1-5-32-544:R' | Out-Null

$yml = @'
%(yml)s
'@
Set-Content -Path "$dir\filebeat.yml" -Encoding ascii -Value $yml.Replace('SENTORA_DIR', $dir)

# the service (Filebeat's own script in its folder), started with the settings above
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$dir\install-service-filebeat.ps1" | Out-Null
Set-Service filebeat -StartupType Automatic
& $exe.FullName test config -c "$dir\filebeat.yml" --path.home $dir
& $exe.FullName test output -c "$dir\filebeat.yml" --path.home $dir
Start-Service filebeat
Write-Host ''
Write-Host "Filebeat sends this domain controller's DNS questions to %(node)s (service: $((Get-Service filebeat).Status))."
Write-Host "Done. On the Elk node: sentora-elk-node sources. Delete this file now (it holds this domain controller's key)."
""" % {"dc": dc, "node": node, "ca": ca, "crt": crt, "key": key, "yml": YML_DNS.strip(), "log": DNSLOG} if DNS else ""
if DNS:
    PS = PS_DNS
sys.stdout.write(PS)
