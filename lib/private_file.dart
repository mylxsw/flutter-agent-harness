import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

// Darwin's mode_t is uint16_t. Keep a process spawn off the journal path.
final _chmodDarwin = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Uint16),
      int Function(Pointer<Utf8>, int)
    >('chmod');

void restrictPrivateFile(File temp) {
  if (Platform.isMacOS) {
    if (temp.path.contains('\x00')) {
      throw const FormatException('Could not make the file private.');
    }
    final path = temp.path.toNativeUtf8();
    try {
      if (_chmodDarwin(path, 0x180) == 0) return; // 0600
    } finally {
      malloc.free(path);
    }
  } else if (!Platform.isWindows) {
    if (Process.runSync('/bin/chmod', ['600', temp.path]).exitCode == 0) {
      return;
    }
  } else if (Platform.environment['SystemRoot'] case final root?) {
    // A newly created Windows file can already have explicit grants.
    // Replace the entire access list before writing any credential bytes.
    const script = r"""
$ErrorActionPreference = 'Stop'
$path = $env:HARNESS_PRIVATE_TEMP
$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$section = [System.Security.AccessControl.AccessControlSections]::Access
$acl = [System.Security.AccessControl.FileSecurity]::new()
$acl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$($sid.Value))", $section)
[System.IO.File]::SetAccessControl($path, $acl)
$written = [System.IO.File]::GetAccessControl($path, $section)
$rules = $written.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
if (!$written.AreAccessRulesProtected -or $rules.Count -ne 1) { exit 1 }
$rule = $rules[0]
if ($rule.IdentityReference.Value -ne $sid.Value -or
    $rule.AccessControlType -ne 'Allow' -or
    $rule.FileSystemRights -ne 'FullControl') { exit 1 }
""";
    final executable = p.windows.join(
      root,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
    final encoded = base64Encode([
      for (final unit in script.codeUnits) ...[unit & 0xff, unit >> 8],
    ]);
    final result = Process.runSync(
      executable,
      ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
      environment: {'HARNESS_PRIVATE_TEMP': temp.path},
    );
    if (result.exitCode == 0) return;
  }
  throw const FormatException('Could not make the file private.');
}
