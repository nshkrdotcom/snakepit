param([Parameter(Mandatory=$true)][int]$OwnerPid)
$ErrorActionPreference = 'Stop'
if ($OwnerPid -le 0) { throw 'invalid qualification owner' }
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FoundationMachine {
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern IntPtr OpenProcess(UInt32 access, bool inherit, UInt32 pid);
  [DllImport("kernel32.dll", SetLastError=true)]
  [return: MarshalAs(UnmanagedType.Bool)]
  public static extern bool IsWow64Process2(IntPtr process, out UInt16 processMachine, out UInt16 nativeMachine);
  [DllImport("kernel32.dll", SetLastError=true)]
  [return: MarshalAs(UnmanagedType.Bool)]
  public static extern bool CloseHandle(IntPtr handle);
}
'@
$handle = [FoundationMachine]::OpenProcess(0x1000, $false, [uint32]$OwnerPid)
if ($handle -eq [IntPtr]::Zero) { throw 'qualification owner cannot be opened' }
try {
  [uint16]$processMachine = 0
  [uint16]$nativeMachine = 0
  if (-not [FoundationMachine]::IsWow64Process2($handle, [ref]$processMachine, [ref]$nativeMachine)) {
    throw 'IsWow64Process2 failed'
  }
  # This is the BEAM owner's handle, not the architecture of PowerShell. A
  # native ARM64 PowerShell must not turn an emulated x64 BEAM into native proof.
  [ordered]@{schema='snakepit.native-machine/1';owner_pid=$OwnerPid;
    process_machine=[int]$processMachine;native_machine=[int]$nativeMachine} |
    ConvertTo-Json -Compress
} finally {
  if (-not [FoundationMachine]::CloseHandle($handle)) { throw 'process handle retirement failed' }
}
