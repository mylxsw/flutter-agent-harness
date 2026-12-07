import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

void restrictPrivateFile(File temp) {
  if (!Platform.isWindows) {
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
