/// Build stamp injected by `tool/package.sh` with `-DHARNESS_VERSION`.
///
/// The daemon reports it so a client never keeps driving a process started
/// from a different build after `make install` replaced the binary.
const harnessVersion = String.fromEnvironment(
  'HARNESS_VERSION',
  defaultValue: '0.5.0',
);
