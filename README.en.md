# Wuyi University Campus Network Auto-Login

[简体中文](./README.md) | **English**

This Windows utility checks your wired campus connection when you sign in to Windows, wake your PC or lose connectivity. It signs you back in through the **ESurfing Campus client** (天翼校园) when needed. Check the connection or pause monitoring to switch accounts from the system tray.

**[First install · Download ZIP](https://github.com/st-cx/WYU-ESurfing-Auto-Login/releases/download/v1.9.1/WYU-ESurfing-Auto-Login-v1.9.1.zip)** · [Offline upgrade · EXE](https://github.com/st-cx/WYU-ESurfing-Auto-Login/releases/download/v1.9.1/CampusNet-Update-1.9.1.exe) · [v1.9.1 release notes and checksums](https://github.com/st-cx/WYU-ESurfing-Auto-Login/releases/tag/v1.9.1)

You'll need **Windows 10 or 11**, a wired connection to Wuyi University's campus network and the Guangdong Telecom ESurfing Campus client used by the university. **Proxy integration is off by default.** You can use the utility without Clash or Verge. If Verge is already installed, the default configuration leaves it alone.

![Tray status when connected to the campus network](docs/tray-status.png)

## Get connected

1. **Plug in the Ethernet cable.** Extract the full ZIP, double-click `一键安装.bat` and approve the Windows installation prompt. If several physical network adapters are active, choose the one connected to the campus network. You can stay online throughout installation. No initial calibration is required.
2. **Confirm your account.** If ESurfing already remembers your credentials, you're ready. Otherwise, right-click the campus network icon in the system tray and choose **Add account** (添加账号). Check the hidden icons if you don't see it.
3. **Check your connection.** Click the tray icon to see the status. Scroll to read longer messages. The utility keeps your current connection if you're already online.

> Automatic account recognition and entry support ESurfing IDs with **6–16 digits**. For other formats, sign in manually through ESurfing. After a reboot, monitoring starts once Windows creates your user session.

## Switch accounts now or at the next sign-in

| Goal | What to do |
| --- | --- |
| Use another account next time | Right-click the tray icon, open **Accounts and settings** (账号与设置), select a saved account and make it the default. Your current connection stays active. |
| Switch accounts immediately | Right-click and choose **Pause monitoring** (暂停监测（手动换号）). Wait for **已暂停监测**, then disconnect and sign in with the other account in ESurfing. Right-click and choose **Resume monitoring** (恢复监测). |
| Change a saved password | Save the new password for the same account. It takes effect at the next authentication. |
| Let ESurfing pick the account | Select **Use the account remembered by ESurfing** (使用天翼记住的账号). Deleting the current default account also restores this setting. |

**Monitoring stays paused until you resume it**, even after sleep, restarts or upgrades. To keep using the account you switched to manually, set it as the default.

You can also open settings by double-clicking `校园网设置.cmd` in the extracted package. You can save multiple accounts. The first one becomes the default if none is set. Windows DPAPI encrypts saved passwords locally under your Windows account. The utility reads only the selected account's password during authentication.

<img src="docs/account-settings.png" alt="Add account dialog with account ID, password, default account and save controls" width="430">

## How connection checks and recovery work

| Situation | What the utility does |
| --- | --- |
| Online | `CampusNetMonitor.exe` manages the tray and checks connectivity directly through the campus adapter every 20 seconds by default. Adjust `check_interval_sec` to change the interval. Wake events, adapter changes and setting changes trigger additional checks. |
| Offline after waking, with an ESurfing error page | Restarts the physical adapter selected at installation. Once it gets a campus address, the utility clicks **Detect again** (重新探测) every few seconds until the sign-in button appears, then submits the selected account. If the error persists, it tries again on the next check. It stops when you're online or switch networks. |
| Windows session active, screen locked or desktop still loading | Signs in through the ESurfing window in the background. The tray icon appears later. ESurfing must be able to display a recognizable sign-in form. |

On the lock screen, if the account matches the one remembered by ESurfing and the password field is filled in, the utility tries that form once. If authentication is still needed, it uses the password you saved in the utility. It checks the account before every submission and verifies direct campus connectivity afterward. PowerShell runs only for authentication, recovery or additional status checks and exits when done.

## Optional Clash / Clash Verge integration

Skip this section if you only need campus access. To enable integration, open **Accounts and settings → Proxy integration** (账号与设置 → 代理联动), select **Enable proxy integration** (启用代理联动) and click **Save proxy settings** (保存代理设置). The change applies to subsequent checks and sign-ins.

<img src="docs/proxy-settings.png" alt="Proxy integration is unchecked by default, with a button to save proxy settings" width="430">

With integration enabled, the utility signs in through ESurfing and verifies internet access over the selected campus adapter before starting or restoring Verge, the system proxy, PAC and TUN according to your settings. If authentication times out, it keeps the proxy settings pending while it works on the campus connection. Pending restores from older versions also wait until the direct connection has been verified.

<details>
<summary>How TUN checks, port changes and proxy recovery work</summary>

- **Direct checks.** When TUN is enabled, the utility sends DNS queries and checks internet access through the same physical campus adapter. After a single timeout, the tray stays online while the utility retries in the background. After repeated failures, it checks the active connection again to avoid interrupting it.
- **Port changes.** The utility tests the local proxy port currently used by Windows. If Verge changes ports and the previous port stops forwarding traffic, the utility checks the port used by the running core. It updates the local setting only after a successful test. If the proxy is slow to respond, the tray still shows the campus connection as active and the utility checks again without restarting Verge.
- **Recovery status.** The Windows system proxy may recover before the TUN adapter. Once traffic passes through the proxy, the tray shows **校园网与代理转发已验证** (campus connection and proxy forwarding verified). Checks on the previous core mode and TUN settings continue in the background. The log identifies whether the pending check concerns the local controller, core settings or Windows adapter.
- **Startup order.** To let this utility decide when to start Verge, turn off **Launch at startup** (开机自启) in Verge's own settings. For portable Clash, set `clash_config_path` in `config.json` to point to the active configuration.

</details>

## Upgrade, troubleshoot or uninstall

- **Existing installation.** Use the offline EXE above to keep your adapter selection, calibration and saved accounts. Startup uses the default account immediately, skipping the old ten-second countdown. Installation and upgrades leave other campus network scripts untouched. If scheduled tasks were deleted, use the full ZIP to repair the installation.
- **Command-line upgrade.** [Download the CMD updater](https://github.com/st-cx/WYU-ESurfing-Auto-Login/releases/download/v1.9.1/CampusNet-Update-1.9.1.cmd) and run `.\CampusNet-Update-1.9.1.cmd --check` for a preflight check. The script checks for a valid EXE in the same directory or the local cache first. If neither has the updater, it downloads the EXE from the matching GitHub release and verifies its SHA-256 checksum.
- **Sign-in button no longer recognized after an ESurfing update.** Run `校准按钮坐标.bat` from the full package. Calibration requires you to disconnect once and sign in manually.
- **Check startup and verification results.** Settings and logs live in `%LOCALAPPDATA%\CampusNetWatchdog\`. Manage accounts and proxy integration in the settings window. See [config.example.json](config.example.json) for network parameters.
- **Uninstall.** Run `卸载.bat` from the full package. This removes the utility's scheduled tasks, installation directory and all accounts saved in that directory. ESurfing and other tools keep their own account stores.

<details>
<summary>Advanced diagnostics and regression tests</summary>

Use `watchdog.ps1 -Check` for a read-only check, `-RecoverOnce` for a single recovery attempt and `-RestoreNetwork` to restore previously saved proxy settings. Existing `command.txt` commands are still available. Use `shot` to request a screenshot.

From the root of the extracted package, run the command for your version of PowerShell to start the full regression suite.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-all.ps1
pwsh -NoProfile -File tests\run-all.ps1
```

</details>

[Changelog (Chinese)](CHANGELOG.md) · [MIT license](LICENSE)
