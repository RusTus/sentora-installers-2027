"""Test events shaped as Winlogbeat sends them from a Windows member server (one JSON object per line), for the Elk node test.

python3 srvevents.py [SERVER-NAME] > events.ndjson
"""
import datetime, json, sys

srv = sys.argv[1] if len(sys.argv) > 1 else "FS01.office.example"
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)


def ev(eid, data, channel="Security", provider="Microsoft-Windows-Security-Auditing", mins=5, level="information", user=None):
    w = {"event_id": str(eid), "channel": channel, "computer_name": srv, "provider_name": provider, "event_data": data}
    if user:
        w["user"] = user
    t = now - datetime.timedelta(minutes=mins)
    return {"@timestamp": t.strftime("%Y-%m-%dT%H:%M:%S.000Z"), "event": {"code": str(eid), "provider": provider, "timezone": "+00:00"},
            "winlog": w, "log": {"level": level}, "message": "Event %s\nThe long explanation Windows adds." % eid}


SYS = "Service Control Manager"
E = [
    # logons: a file share (network), remote desktop, and a failed one
    ev(4624, {"TargetUserName": "jsmith", "TargetDomainName": "OFFICE", "LogonType": "3", "IpAddress": "172.16.5.40", "WorkstationName": "PC-40"}),
    ev(4624, {"TargetUserName": "akhan", "TargetDomainName": "OFFICE", "LogonType": "10", "IpAddress": "172.16.6.100", "WorkstationName": "PC-100"}),
    ev(4625, {"TargetUserName": "jsmith", "TargetDomainName": "OFFICE", "LogonType": "3", "IpAddress": "172.16.5.40", "WorkstationName": "PC-40",
              "Status": "0xC000006D", "SubStatus": "0xC000006A"}),
    ev(4688, {"SubjectUserName": "akhan", "SubjectUserSid": "S-1-5-21-1-2-3-1104", "NewProcessName": "C:\\Windows\\System32\\robocopy.exe",
              "CommandLine": "robocopy D:\\Share E:\\Copy /MIR", "ParentProcessName": "C:\\Windows\\System32\\cmd.exe", "NewProcessId": "0x1a2c", "ProcessId": "0x99c"}),
    # services: one that crashed twice, one that did not answer, one installed
    ev(7031, {"param1": "SQL Server (MSSQLSERVER)", "param2": "2", "param3": "60000", "param4": "1", "param5": "Restart the service"}, "System", SYS, 30, "error"),
    ev(7034, {"param1": "Print Spooler", "param2": "1"}, "System", SYS, 25, "error"),
    ev(7011, {"param1": "30000", "param2": "Windows Update"}, "System", SYS, 20, "error"),
    ev(7045, {"ServiceName": "BackupAgent", "ImagePath": "C:\\Program Files\\Backup\\agent.exe", "ServiceType": "user mode service",
              "StartType": "auto start", "AccountName": "LocalSystem"}, "System", SYS, 18, user={"name": "admin.rb", "identifier": "S-1-5-21-1-2-3-500"}),
    # an unexpected restart and a blue screen
    ev(41, {"BugcheckCode": "209", "SleepInProgress": "0", "PowerButtonTimestamp": "0"}, "System", "Microsoft-Windows-Kernel-Power", 15, "critical"),
    ev(6008, {"param1": "3:01:02 AM", "param2": "12/12/2026"}, "System", "EventLog", 15, "error"),
    ev(1001, {"param1": "0x000000d1 (0x0000000000000000, 0x0000000000000002, 0x0000000000000000, 0xfffff8034a5c1234)",
              "param2": "C:\\Windows\\MEMORY.DMP", "param3": "0a1b2c3d"}, "System", "Microsoft-Windows-WER-SystemErrorReporting", 14, "error"),
    # programs: a crash (named parts, newer Windows) and a hang (param1.., older)
    ev(1000, {"AppName": "w3wp.exe", "AppVersion": "10.0.20348.1", "ModuleName": "ntdll.dll", "ExceptionCode": "c0000374",
              "AppPath": "C:\\Windows\\System32\\inetsrv\\w3wp.exe"}, "Application", "Application Error", 12, "error"),
    ev(1002, {"param1": "explorer.exe", "param2": "10.0.20348.2", "param3": "1a2b"}, "Application", "Application Hang", 11, "error"),
    ev(4104, {"ScriptBlockText": "Get-ChildItem D:\\Share -Recurse | Remove-Item", "ScriptBlockId": "{5b7e}", "MessageNumber": "1", "MessageTotal": "1"},
       "Microsoft-Windows-PowerShell/Operational", "Microsoft-Windows-PowerShell", 10, "verbose", {"name": "akhan", "identifier": "S-1-5-21-1-2-3-1104"}),
]
for e in E:
    print(json.dumps(e))
