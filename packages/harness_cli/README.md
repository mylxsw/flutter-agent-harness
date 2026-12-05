# Harness terminal agent

From the repository root, run `dart pub global activate --source path packages/harness_cli`. Add the pub cache bin directory to your PATH. Use `harness init` to select a provider, model and credential environment variable. Start `harness` in your project or try `harness --model scripted` offline.

Enter submits a message. Shift+Enter inserts a newline. Page Up and Page Down scroll the conversation. Type `/` for command suggestions and Tab to complete one. Use the arrow keys and Enter in pickers. Ctrl+C cancels active work. At an empty composer, press Ctrl+C twice to exit, or use `/exit`. Hold Shift while dragging to select terminal text.

Use `/tier` to set permissions, `/model` to switch profiles, `/rules` to review or revoke saved permissions, and `/sessions` to open a previous conversation. Run `harness --resume` to reopen the latest session for the current workspace. Use `harness providers`, `harness config path`, and `harness config show` to inspect setup.

Pipes and `--plain` use the line-based interface. Set `HARNESS_CONFIG` and `HARNESS_STORE` to override the default locations. Keep the session store outside the project.
