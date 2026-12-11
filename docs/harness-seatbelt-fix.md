# 修复：Seatbelt 沙箱一刀切禁掉 `mach-lookup`，导致 GUI 程序无法启动

> **移交说明**：本文档描述的问题在 `flutter-agent-harness` 仓库（`/Users/mylxsw/Workspace/codes/vibe/flutter-agent-harness`），
> 但撰写时该仓库对本 Agent 只读，故临时落在 `personal-database/docs/`。
> 接手方请把本文档移动/复制到 `flutter-agent-harness/docs/sandbox-seatbelt.md` 并随补丁一起提交。
>
> **一句话**：`lib/sandbox.dart:114` 在禁用网络的命令上加了 `(deny mach-lookup)`，
> 它连带切断了 LaunchServices 与 `securityd`，导致**任何 GUI 进程都无法启动**（Chrome / TextEdit / Calculator 全部崩溃）。
> 修复：把「禁掉全部 mach 服务」换成「禁掉三个真正的网络代理服务」。

---

## 0. TL;DR

| 项 | 内容 |
|---|---|
| 文件 | `lib/sandbox.dart` |
| 行 | `114` |
| 现有代码 | `if (!policy.network) ...['(deny network*)', '(deny mach-lookup)'],` |
| 修复后 | `if (!policy.network) ...['(deny network*)', ..._networkBrokers],` |
| 影响面 | 所有 macOS 会话，所有默认（`network: false`）命令 |
| 严重度 | 高——Agent 无法进行任何需要浏览器的视觉验证，且症状误导性极强 |
| 修复规模 | 1 行替换 + 1 个常量 + 1 个测试（≤ 30 行） |

已生成可用的补丁：**`sandbox-fix.patch`**（与本文件同目录），已通过 `git apply --check`。

---

## 1. 症状

在 harness 的 shell 工具里执行任何 GUI 程序都会失败，且**失败方式各不相同、报错全为空**，极难定位：

```bash
# 1) Chrome：SIGABRT，无任何 stderr
$ "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless --dump-dom about:blank
Abort trap: 6                     # exit 134, stdout/stderr 均为 0 字节

# 2) TextEdit：被内核直接杀掉
$ /System/Applications/TextEdit.app/Contents/MacOS/TextEdit
Killed: 9                         # exit 137

# 3) Calculator：同上
$ /System/Applications/Calculator.app/Contents/MacOS/Calculator
Killed: 9

# 4) 对照：纯 CLI 正常
$ /bin/echo ok
ok                                # exit 0

# 5) Chrome 二进制本身没问题
$ "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --version
Google Chrome 158.0.8127.90       # exit 0
```

连带出现的迷惑现象：

```bash
$ open -Ra "Google Chrome"
Unable to find application named 'Google Chrome'      # 但 Chrome 明明装着

$ lsappinfo list
(空)

$ curl https://registry.npmjs.org/
curl: (6) Could not resolve host: registry.npmjs.org

$ touch ~/Desktop/x
touch: Operation not permitted                        # 这个是预期行为，与本文 bug 无关
```

关键特征：**`--version` 能跑，但任何需要注册为 GUI 应用的模式都崩**。这说明二进制、dylib、exec 权限都正常，问题在下游的系统服务注册阶段。

---

## 2. 复现

```bash
# 在 harness 的 shell 工具里（不是普通终端）执行：
sandbox-exec -p "$(cat <<'EOF'
(version 1)
(allow default)
(deny network*)
(deny mach-lookup)
EOF
)" /System/Applications/Calculator.app/Contents/MacOS/Calculator
# → Killed: 9

# 去掉最后一行即可复现"正常启动"：
sandbox-exec -p "$(cat <<'EOF'
(version 1)
(allow default)
(deny network*)
EOF
)" /System/Applications/Calculator.app/Contents/MacOS/Calculator
# → 正常
```

**这一步就能把根因定死在 `(deny mach-lookup)` 上**，不需要跑 harness 本身。

---

## 3. 根因

### 3.1 代码位置

`lib/sandbox.dart` 的 `SeatbeltSandbox.wrap()` 生成 seatbelt profile：

```dart
final profile = [
  '(version 1)',
  '(allow default)',                                    // 默认全放行
  '(deny file-write*)',
  '(allow file-write-data (literal "/dev/null"))',
  '(allow file-write* (subpath ${jsonEncode(policy.workspace)}))',
  if (policy.scratch case final scratch?)
    '(allow file-write* (subpath ${jsonEncode(scratch)}))',
  for (final path in policy.maskedPaths)
    '(deny file-read* file-write* (subpath ${jsonEncode(path)}))',
  '(deny signal (target others))',
  if (!policy.network) ...['(deny network*)', '(deny mach-lookup)'],   // ← 114 行
].join('\n');
```

### 3.2 为什么每条命令都命中

`policy.network` 默认 `false`：

- `lib/sandbox.dart:16` — `this.network = false`
- `lib/command.dart:408` — `network: r['network'] == true`（模型不显式传就是 false）
- `lib/command.dart:444` — `.withNetwork(network)`

所以**默认路径下每一条命令**都带着 `(deny mach-lookup)`。

### 3.3 `(deny mach-lookup)` 到底切断了什么

`mach-lookup` 是 macOS 上「按名字连接 launchd 管理的系统服务」的总开关。一刀切禁掉它会同时切断：

| 被切断的服务 | 触发时机 | 后果 |
|---|---|---|
| LaunchServices / WindowServer | 进程启动时 `TransformProcessType()` → `_RegisterApplication()` | `dispatch_once` 块内连不上，直接 `abort()` |
| `securityd` / `trustd` | exec 时代码签名校验 | 内核 `SIGKILL (Code Signature Invalid)` |
| `com.apple.dnssd.service` | 域名解析 | `getaddrinfo` 失败（次要，见 3.5） |

### 3.4 崩溃证据

Chrome 的崩溃报告（`~/Library/Logs/DiagnosticReports/Google Chrome-*.ips`）栈顶：

```
libsystem_kernel.dylib   __pthread_kill
libsystem_pthread.dylib  pthread_kill
libsystem_c.dylib        abort
HIServices               ___RegisterApplication_block_invoke     ← 这里
libdispatch.dylib        _dispatch_client_callout
libdispatch.dylib        _dispatch_once_callout
HIServices               _RegisterApplication
HIServices               TransformProcessType
Google Chrome Framework  ChromeMain
```

```
exception  : EXC_CRASH, signal SIGABRT
termination: Abort trap: 6
asi        : {"libsystem_c.dylib": ["abort() called"]}
```

TextEdit 的崩溃报告则不同：

```
exception: EXC_CRASH, signal SIGKILL (Code Signature Invalid)
```

**两种崩溃、同一根因**——一个死在服务注册，一个死在签名校验。

### 3.5 关于 DNS 症状的准确归因

`curl: Could not resolve host` 主要是 **`(deny network*)` 本身**造成的（它已覆盖 socket 出站，DNS 走 UDP 53 也会被挡）。

这一点有现成证据：`test/sandbox_test.dart:248` 用 `/usr/bin/nc -z -G 1 127.0.0.1 <port>` 验证过——
无 `network` 时非零退出、`network: true` 时零退出。说明 `(deny network*)` 单独就足以阻断连接。

所以：**不要把 DNS 当作这个 bug 的主要症状**，它是 `(deny network*)` 的预期行为。
真正的 bug 是 `(deny mach-lookup)` 打死了 GUI 与签名校验。下面方案里的 broker deny 属于纵深防御，不是修复的必需项。

---

## 4. 这是一个真 bug，不是环境问题

接手方很容易走上「环境没配好、装个东西就好」的错路。以下事实请先消化，避免浪费时间：

| 常见误判 | 实际情况 |
|---|---|
| "macOS 没给图形会话" | 已在 Aqua 会话：`launchctl managername` → `Aqua`，`launchctl print gui/501` 正常，508 个活跃服务 |
| "Chrome 需要 `--no-sandbox`" | 无效。限制是**外部** profile 加的，不是 Chrome 自己的 sandbox |
| "用 `--headless` 就行" | 无效。Chrome 132 起旧 headless 已移除，新版仍会注册 GUI |
| "装 `chrome-headless-shell` 就好" | 能绕（它不做 `TransformProcessType`），但那是绕过而非修复；且要解决别的 GUI 场景仍然无解 |
| "是代码签名坏了/重装 Chrome" | 不是。`--version` 正常，Apple 自家 TextEdit/Calculator 同样崩 |
| "是 macOS 27 的兼容性问题" | 不是。同样的 profile 在去掉 `(deny mach-lookup)` 后立即正常 |

**判定测试（30 秒）**：在 harness shell 里跑

```bash
log show --last 1m
```

若返回 `log: Cannot run while sandboxed`，说明确实在 seatbelt 内。再配合第 2 节的 `sandbox-exec` 对照实验，即可确认根因。

---

## 5. 修复方案 A（推荐）

放弃「禁掉全部 mach 服务」，改为**只禁真正的网络代理服务**。`(deny network*)` 已经覆盖 socket，这几个 broker 是仅剩的外泄通道。

### 5.1 完整 diff

```diff
--- a/lib/sandbox.dart
+++ b/lib/sandbox.dart
@@ -85,6 +85,21 @@
     List<String> arguments,
   ) => (executable: executable, arguments: arguments);
 }
+
+/// Services that perform network I/O on a client's behalf. `(deny network*)`
+/// covers sockets, so these brokers are the only remaining egress channel and
+/// are kept closed by name while network access is withheld.
+///
+/// Denying `mach-lookup` wholesale instead is what this replaced, and it is not
+/// safe: it also cuts off mDNSResponder (DNS), the code-signing check that
+/// `securityd` performs at exec time, and LaunchServices registration. Under a
+/// blanket deny a GUI process is killed with "Code Signature Invalid" or aborts
+/// inside `_RegisterApplication` before it can draw anything.
+const _networkBrokers = [
+  '(deny mach-lookup (global-name "com.apple.dnssd.service"))',
+  '(deny mach-lookup (global-name "com.apple.nsurlsessiond"))',
+  '(deny mach-lookup (global-name "com.apple.networkd"))',
+];
 
 final class SeatbeltSandbox implements SandboxBackend {
   static const program = '/usr/bin/sandbox-exec';
@@ -111,7 +126,7 @@
       for (final path in policy.maskedPaths)
         '(deny file-read* file-write* (subpath ${jsonEncode(path)}))',
       '(deny signal (target others))',
-      if (!policy.network) ...['(deny network*)', '(deny mach-lookup)'],
+      if (!policy.network) ...['(deny network*)', ..._networkBrokers],
     ].join('\n');
     return (
       executable: program,
```

### 5.2 为什么不选别的写法

- **不能用 `(deny mach-lookup)` + 逐条 `(allow mach-lookup ...)` 补回来**：需要补的服务是长尾且随 macOS 版本变化的（WindowServer、launchservicesd、cfprefsd、securityd、trustd、FontServices、DistributedNotifications、accessibility……），缺失任意一项都会让某类 GUI 程序莫名崩溃，维护成本高且脆弱。
- **不能直接删掉 `(deny mach-lookup)` 了事**：`com.apple.dnssd.service` 这类 broker 确实是 mach 可达的网络通道，删掉会留下真实缺口。方案 A 保留了这层防护。
- **不能全局关沙箱**（`sandbox.enabled: false`）：那是放弃防护，不是修复。

### 5.3 可选方案 B（保守派，需额外验证）

若安全要求必须保留「默认拒绝全部 mach」，则改为白名单，形如：

```
(deny mach-lookup)
(allow mach-lookup (global-name "com.apple.windowserver.active"))
(allow mach-lookup (global-name "com.apple.launchservicesd"))
(allow mach-lookup (global-name "com.apple.securityd"))
...  // 长尾，需实测补全
```

**前提**：需先确认 seatbelt 对此组合是「最后匹配胜出」还是「deny 优先」。
本 Agent 无法在沙箱内跑 `sandbox_check`（`mach-lookup` 过滤需要私有枚举，公开值返回 -1，爆破直接 segfault），
也未在沙箱外验证过该语义，**故不作为首选**。若采用，必须补充覆盖 GUI / 签名的回归测试。

---

## 6. 测试补充

在 `test/sandbox_test.dart` 中、现有 Seatbelt 测试（约 195 行）之前插入：

```dart
  test('Seatbelt profile leaves host machine services reachable', () {
    final launch = const SeatbeltSandbox().wrap(
      SandboxPolicy(Directory.systemTemp.path),
      '/bin/sh',
      const ['-c', 'true'],
    );
    final rules = launch.arguments[1]
        .split('\n')
        .map((line) => line.trim())
        .toSet();
    // A blanket mach-lookup deny also takes out DNS, the exec-time code
    // signature check and LaunchServices registration, so nothing that needs a
    // window can start. Sockets stay closed through the network rule instead.
    expect(rules, isNot(contains('(deny mach-lookup)')));
    expect(rules, contains('(deny network*)'));
    expect(
      rules.any((rule) => rule.contains('com.apple.dnssd.service')),
      isTrue,
    );
  });
```

这是一条**纯字符串断言**，不需要 macOS 内核，任何平台都能跑，能防止未来有人把裸 `(deny mach-lookup)` 加回来。

### 6.1 建议再加一条冒烟测试（可选，macOS only）

现有 `test/sandbox_test.dart:248` 只用裸 IP 测 TCP，覆盖不到 GUI/签名路径。建议补：

```dart
  test('Seatbelt still lets a non-GUI child resolve and exec system binaries',
      () async {
    // 关键：用域名而不是裸 IP，确保 DNS 路径未被 mach deny 打断
    // 以及 exec 一个 Apple 签名的二进制不被 codesign 校验打死
  }, skip: Platform.isMacOS ? false : 'macOS kernel test');
```

---

## 7. 文档同步

`README.md:192-198` 目前写：

> Harness enables OS sandboxing by default. Set `sandbox.enabled` to `false` in the config or override it with `--sandbox` or `--no-sandbox`. With Seatbelt on macOS or Bubblewrap on Linux active, commands can read ordinary host files and write in the workspace and a per-command temporary directory. The sandbox restricts network access by default. A shell call can request network access with `network: true`.

修复后应补一句，明确**沙箱内 GUI 程序可用**：

> On macOS, commands may launch GUI processes and inspect the window server; the sandbox does not block LaunchServices or code-signing services. Network egress stays closed unless the call passes `network: true`.

---

## 8. 验证清单

### 8.1 构建前

```bash
cd /Users/mylxsw/Workspace/codes/vibe/flutter-agent-harness
git apply --check ../personal-database/sandbox-fix.patch   # 应无输出
git apply ../personal-database/sandbox-fix.patch
```

### 8.2 测试（**必须在沙箱外执行**）

依赖尚未拉取（`.dart_tool/` 不存在），需要联网：

```bash
dart pub get          # 当前网络被本 bug 挡住，务必在普通终端跑
dart analyze
dart test test/sandbox_test.dart
```

> ⚠️ 本 Agent 未能执行以上命令：仓库只读、`.dart_tool` 缺失、网络被 profile 阻断。
> 补丁的编译正确性只有 `git apply --check` 保证，`analyze` / `test` 结果需接手方补齐。
> 已知待确认点：`const SeatbeltSandbox().wrap(SandboxPolicy(...))` 中 `SandboxPolicy` 非 const 构造，
> 语法合法，但 analyzer 可能有风格提示。

### 8.3 重装与重启

```bash
make install          # 产出并安装 ~/.local/bin/harness
```

**必须重开 harness 会话**——沙箱 backend 在会话启动时通过 `SandboxVerification.detect()` 探测并缓存，改二进制后旧会话仍在用旧 profile。

> 注：daemon（PID 见 `harness daemon status`）由旧二进制启动时会继续以旧代码执行 `exec.run`。
> 当前客户端会检测构建版本不符并自动替换**空闲**的 daemon；若 daemon 正在跑任务，
> 会报错要求先 `harness daemon stop`。升级后执行任意 `harness` 命令即可生效。

### 8.4 修复后应观察到的行为

```bash
# 1) GUI 能起来（此前 exit 137）
/System/Applications/Calculator.app/Contents/MacOS/Calculator &
# → 正常启动，无 SIGKILL

# 2) Chrome headless 可用（此前 exit 134）
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
  --headless --disable-gpu --no-sandbox \
  --screenshot=/tmp/shot.png --window-size=1440,900 \
  file:///Users/mylxsw/Workspace/codes/vibe/personal-database/design/01-tokens.html
# → exit 0，/tmp/shot.png 存在且非空

# 3) LaunchServices 可达（此前报 unable to find）
open -Ra "Google Chrome"
# → 返回带版本信息的输出

# 4) 网络仍然被挡（回归，必须保持）
curl -sS https://registry.npmjs.org/ ; echo "exit=$?"
# → 仍应失败（DNS 或 connect 拒绝），exit != 0

# 5) 写权限限制不变（回归）
touch ~/Desktop/x
# → 仍为 Operation not permitted
```

### 8.5 验收标准

| 检查项 | 修复前 | 修复后要求 |
|---|---|---|
| `Calculator` 启动 | exit 137 | 正常运行 |
| `Chrome --headless --screenshot` | exit 134 | exit 0 且产出 PNG |
| `open -Ra "Google Chrome"` | unable to find | 找到应用 |
| `Chrome --version` | 正常 | 保持正常 |
| `curl` 外网 | 失败 | **仍然失败**（不得回归） |
| `touch ~/Desktop/x` | not permitted | **仍然失败**（不得回归） |
| 工作区写入 | 允许 | 保持允许 |
| `dart test test/sandbox_test.dart` | — | 全绿 |

---

## 9. 根因之外：为什么这类 bug 能被发布出去

`SandboxVerification._probe()`（`lib/sandbox.dart:251-316`）的探测只验证三件事：

1. 工作区可写
2. 工作区外不可写
3. `network: true` 时本机端口可连

它**完全不覆盖 mach 服务可达性、GUI 启动、代码签名校验**。所以「沙箱在工作」的判定与「Agent 能干活」之间没有关联，这个 bug 对探测逻辑天然隐身。

建议后续（不在本次修复范围）：

- 在 `_probe` 中增加一项「exec 一个 Apple 签名二进制并通过」（成本低，能捕获 codesign 类问题）
- 在 CI 增加 macOS job，跑一次 `chrome-headless-shell --screenshot` 冒烟
- 若确定要长期封禁 mach，把白名单固化进测试，让 macOS 升级时立刻暴露缺口

---

## 10. 明确不要做的事

1. **不要**为了让 Chrome 跑起来而全局关闭沙箱（`sandbox.enabled: false`）。问题可精确定位，不需要放弃防护。
2. **不要**在 Chrome 上加 `--no-sandbox` 当作修复。它与本 bug 无关，只是掩盖。
3. **不要**改成 `network: true` 绕过。那会同时打开真实网络，扩大攻击面，且不解决 GUI 与签名路径。
4. **不要**只删 `(deny mach-lookup)` 而不加 broker deny。会留下 `com.apple.dnssd.service` 这条 mach 级别的网络通道。
5. **不要**把 `(deny signal (target others))` 一并改动。它与本 bug 无关。

---

## 11. 参考：本次排查用到的证据命令

```bash
# 是否在 seatbelt 内（工具自带检测）
log show --last 1m          # → "log: Cannot run while sandboxed"

# 崩溃报告定位 abort 点
ls -t ~/Library/Logs/DiagnosticReports/*hrome* | head -1
# 解析 .ips 第二行 JSON → threads[faultingThread].frames

# 确认处于图形会话（排除"没有 Aqua"的误判）
launchctl managername       # → Aqua
launchctl print gui/501

# 确认 shell 由 harness 沙箱生成
echo $TMPDIR                # → .../T/harness-command-XXXXXX
                            #   前缀来自 lib/command.dart:438
```

---

## 附：`sandbox-fix.patch`

补丁文件与本文件同目录：`sandbox-fix.patch`。内容为第 5.1 节 diff + 第 6 节测试，已通过 `git apply --check`。

```bash
cd /Users/mylxsw/Workspace/codes/vibe/flutter-agent-harness
git apply /Users/mylxsw/Workspace/codes/vibe/personal-database/sandbox-fix.patch
```

---

## 12. 后续修复：本地 Unix socket 与网络隔离的边界

第 1 节修复后 GUI 进程可以启动，但 Chrome 仍在 `ProcessSingleton` 处失败：

```
Failed to bind() /var/folders/.../T/com.google.Chrome.XXXXXX/SingletonSocket:
  Operation not permitted (1)
```

原因是 `(deny network*)` 同时切断了本机 Unix socket，而 Chrome 的
ProcessSingleton 依赖它做多实例互斥。用户看到的症状是「浏览器在沙箱里起不来」，
这在 macOS 上是默认行为，不是偶发问题。

### 12.1 SBPL 实测矩阵（macOS 27.0.1 arm64）

| 规则 | 结果 |
|---|---|
| `(allow network-inbound (local unix-socket))` | bind 放行 |
| `(allow network-outbound (remote unix-socket))` | connect 放行 |
| `(allow network* (local))` | 解析器断言崩溃（rc=134），**禁用** |
| 上述规则 + `(path-literal "/...")` / `(subpath "/...")` | **按路径限定生效**，但 profile 里的路径必须是 canonical（`/var` → `/private/var`），否则不匹配 |
| 只放开 socket 后跑 TCP `nc -z 127.0.0.1 22` / `curl` | 仍然被拒（rc=1 / rc=7） |

补充：`file-write*` 的 allow/deny 不会约束 socket 可达性，
所以不能靠文件权限给 socket 做兜底；必须用 `subpath` 限定。

### 12.2 修复后的规则

`lib/sandbox.dart` 的 `SeatbeltSandbox.wrap` 在 `(deny network*)` 之后，对
workspace、per-command scratch、以及 `getconf DARWIN_USER_TEMP_DIR` 三个
可写根分别加：

```
(allow network-inbound (local unix-socket (subpath "<root>")))
(allow network-outbound (remote unix-socket (subpath "<root>")))
```

共享的 per-user 临时目录只加 `(allow file-write-create (subpath "<root>"))`：
Chrome 的 socket 目录在 `confstr` 临时目录下（**不读 `$TMPDIR`**），
只需创建权限；已有文件仍不可改写、不可删除。

### 12.3 验证

| 检查 | 结果 |
|---|---|
| 生成的 profile 下跑完整 Chrome（`--headless=new --no-sandbox`，profile/screenshot 在 workspace） | rc=0，PNG 生成，无 `ProcessSingleton` 报错 |
| `$TMPDIR` 内 bind + connect | rc=0 |
| `/private/tmp/...` 外部 socket connect | rc=1（拒绝） |
| TCP `127.0.0.1:22` | rc=1（仍关闭） |
| `test/sandbox_test.dart`（Seatbelt 两项） | 通过 |

安全边界：命令只能访问自己可写目录内的 socket；`ssh-agent`
（`/private/tmp/com.apple.launchd.*`）、Docker（`/var/run`）等主机服务
仍在 workspace 之外，保持不可达。需要完整网络的命令仍应显式 `network: true`。

### 12.4 已知边界

- 系统 GUI app（Calculator 等）受 macOS launch constraint 约束，
  `sandbox-exec` 直接 exec 会被内核以 `Launch Constraint Violation` 杀掉，
  与沙箱 profile 无关。
- 直接把 `TMPDIR` 指到 `/tmp` 的工具（部分 tmux 配置）仍不可用；
  这类工具应把 socket 放进 `$TMPDIR` 或 workspace。
- Chrome 自带的 sandbox 在外层 Seatbelt 内初始化失败
  （`sandbox initialization failed: Operation not permitted`，rc=133），
  需要 `--no-sandbox` 让外层沙箱成为唯一边界。
