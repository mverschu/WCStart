function Test-WebClientRunning {
    return ((Get-Service WebClient -ErrorAction SilentlyContinue).Status -eq 'Running')
}

function Start-WebClientNativeEtw {
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) { return }
    $work = Join-Path $env:TEMP ('wcstart_' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $csFile = Join-Path $work 'WebClientEtw.cs'
    $exeFile = Join-Path $work 'WebClientEtw.exe'
    @'
using System;
using System.Runtime.InteropServices;
internal static class WebClientEtw {
    [StructLayout(LayoutKind.Explicit, Size = 16)]
    struct EVENT_DESCRIPTOR {
        [FieldOffset(0)] public ushort Id;
        [FieldOffset(4)] public byte Level;
    }
    [DllImport("advapi32.dll")] static extern uint EventRegister(ref Guid g, IntPtr a, IntPtr b, ref long h);
    [DllImport("advapi32.dll")] static extern uint EventWrite(long h, ref EVENT_DESCRIPTOR d, uint n, IntPtr p);
    [DllImport("advapi32.dll")] static extern uint EventUnregister(long h);
    public static int Main() {
        Guid g = new Guid("22B6D684-FA63-4578-87C9-EFFCBE6643C7");
        long handle = 0;
        if (EventRegister(ref g, IntPtr.Zero, IntPtr.Zero, ref handle) != 0) return 1;
        var desc = new EVENT_DESCRIPTOR { Id = 1, Level = 4 };
        EventWrite(handle, ref desc, 0, IntPtr.Zero);
        EventUnregister(handle);
        return 0;
    }
}
'@ | Set-Content -LiteralPath $csFile -Encoding ASCII
    $build = Start-Process -FilePath $csc -ArgumentList @(
        '/nologo', '/optimize+', '/out:' + $exeFile, $csFile
    ) -Wait -PassThru -NoNewWindow -ErrorAction SilentlyContinue
    if ($build.ExitCode -eq 0 -and (Test-Path -LiteralPath $exeFile)) {
        Start-Process -FilePath $exeFile -Wait -NoNewWindow -ErrorAction SilentlyContinue | Out-Null
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

function Start-WebClientManagedEtw {
    Add-Type -AssemblyName System.Core -ErrorAction SilentlyContinue
    $webClientTrigger = [Guid]'22B6D684-FA63-4578-87C9-EFFCBE6643C7'
    $handle = New-Object System.Diagnostics.Eventing.EventProvider -ArgumentList @(,$webClientTrigger)
    $writeOne = [System.Diagnostics.Eventing.EventProvider].GetMethod(
        'WriteEvent', [Type[]]@([int]))
    try { [void]$writeOne.Invoke($handle, @(1)) } finally { $handle.Dispose() }
}

function Start-WebClientDavKick {
  try {
    $null = Start-Process -FilePath 'rundll32.exe' -ArgumentList @(
        'davclnt.dll,DavSetCookie', 'http://127.0.0.1/', ' '
    ) -Wait -PassThru -WindowStyle Hidden
  } catch {}
  foreach ($method in @('PROPFIND', 'OPTIONS')) {
    try {
      $request = [Net.WebRequest]::Create('http://127.0.0.1/')
      $request.Method = $method
      $request.Timeout = 2000
      [void]$request.GetResponse()
    } catch {}
  }
}

if (Test-WebClientRunning) { return }
$qc = & sc.exe qc WebClient 2>$null
if ($qc -match 'DISABLED') {
    $null = & sc.exe config WebClient start= demand 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Error @"
WebClient is DISABLED (START_TYPE 4). ETW/WebDAV triggers never fire while disabled.
Run elevated once: sc.exe config WebClient start= demand
Then run this script again as a normal user.
"@
        exit 1
    }
}
foreach ($step in @(
    { Start-WebClientNativeEtw },
    { Start-WebClientManagedEtw },
    { Start-WebClientDavKick }
)) {
    try { & $step } catch {}
    Start-Sleep -Milliseconds 500
    if (Test-WebClientRunning) { break }
}

$Source = @"
using System;
using System.Text;
using System.Security;
using System.Collections.Generic;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Diagnostics.CodeAnalysis;
namespace JosL.WebClient{
public static class Starter{
[StructLayout(LayoutKind.Explicit, Size=16)]
public class EVENT_DESCRIPTOR{
[FieldOffset(0)]ushort Id = 1;
[FieldOffset(2)]byte Version = 0;
[FieldOffset(3)]byte Channel = 0;
[FieldOffset(4)]byte Level = 4;
[FieldOffset(5)]byte Opcode = 0;
[FieldOffset(6)]ushort Task = 0;
[FieldOffset(8)]long Keyword = 0;
}

[StructLayout(LayoutKind.Explicit, Size = 16)]
public struct EventData{
[FieldOffset(0)]
internal UInt64 DataPointer;
[FieldOffset(8)]
internal uint Size;
[FieldOffset(12)]
internal int Reserved;
}

public static void startService(){
Guid webClientTrigger = new Guid("22B6D684-FA63-4578-87C9-EFFCBE6643C7");

long handle = 0;
uint output = EventRegister(ref webClientTrigger, IntPtr.Zero, IntPtr.Zero, ref handle);

bool success = false;

if (output == 0){
EVENT_DESCRIPTOR desc = new EVENT_DESCRIPTOR();
unsafe
{
uint writeOutput = EventWrite(handle, ref desc, 0, null);
success = writeOutput == 0;
EventUnregister(handle);
}
}
}

[DllImport("Advapi32.dll", SetLastError = true)]
public static extern uint EventRegister(ref Guid guid, [Optional] IntPtr EnableCallback, [Optional] IntPtr CallbackContext, [In][Out] ref long RegHandle);

[DllImport("Advapi32.dll", SetLastError = true)]
public static extern unsafe uint EventWrite(long RegHandle, ref EVENT_DESCRIPTOR EventDescriptor, uint UserDataCount, EventData* UserData);

[DllImport("Advapi32.dll", SetLastError = true)]
public static extern uint EventUnregister(long RegHandle);
}
}
"@
$compilerParameters = New-Object System.CodeDom.Compiler.CompilerParameters
$compilerParameters.CompilerOptions="/unsafe"