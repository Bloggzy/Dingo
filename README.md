# Dingo

Dingo goes some way to set up a fresh Windows 11 machine for a DFIR analyst (Digital Forensics and Incident Response).

It does three jobs:

1. **Changes Windows settings** to suit an analyst: UTC time, ISO dates, 24-hour clock, hidden files shown, file extensions shown.
2. **Removes Windows clutter**: Widgets, Copilot, Bing in Start, OneDrive, Edge promotions.
3. **Installs core tools** and wires them in: Start menu and Desktop shortcuts, file associations, and a PATH entry so you can run the command-line tools from any folder.

Nothing is applied until you select it. Every change is shown on a card first, and all but one are reversible.

![Dingo main window: the Tweaks section open on the Region & language tab, showing the Time zone, Region and formats and Display language cards with their scope and admin approval pills, and the area tabs across the top](Assets/Dingo-main-screen.png)

Current version: **0.8.23**.

## Use the window

1. Copy the whole Dingo folder to the machine.
2. Double-click `Start-Dingo.cmd`. Do **not** use *Run as administrator*. Dingo asks for administrator rights later, only when it needs them. If the only account on the computer is an administrator, and Windows starts everything elevated, Dingo still opens.
3. Pick a section:
   - **Tweaks** - Windows settings, with one tab per area: Region & language, Windows features, Privacy, Microsoft Edge, Windows Update, Taskbar, File Explorer, Start menu, and Windows Terminal. A pill on each card says who it affects: **Account only**, **Whole computer**, or **Account + computer**. A gold pill marks a tweak that needs admin approval.
   - **Tools** - Install tools, Tool shortcuts, File associations.
   - **Options** - Dingo's own choices, such as the log folder and where tools are installed.
4. Turn on the switch on each card you want. Or press **Choose all my preferred settings** in Tweaks, and **Choose all tools** in Tools.
5. Press **Apply selected changes**. Windows asks for approval if the plan touches the whole computer.

The display language is the slow one. When the computer has no pack for the chosen language, Windows takes about ten minutes to install it. So Dingo starts it as soon as you select the **Display language** card. Windows asks for approval at that moment. The pack then installs while you choose the other settings. If it is not done when you press Apply, Dingo waits for it. If you refuse that first prompt, Apply installs the pack instead.

You need nothing else. Windows PowerShell 5.1 is already part of Windows 11.

## Use the command line

**In short:** to apply everything, the settings and the tools, run this:

```bat
Start-Dingo.cmd -Apply -Include tweaks,tools
```

To apply everything except the display language, run this:

```bat
.\Start-Dingo.cmd -Apply -Include tweaks,tools -Exclude display-language
```

The display language takes longer than all the other changes together. When the computer has no pack for the language, Windows downloads it, which usually takes about ten minutes. Without it, a full run takes a few minutes.

The rest of this section is the detail.

Preview a plan. Nothing is changed:

```bat
Start-Dingo.cmd -WhatIf
```

Apply the preferred Windows settings:

```bat
Start-Dingo.cmd -Apply
```

Up to version 0.7.7 this switch was called `-ApplyPreferred`. That name still works as an alias, so
existing scripts and shortcuts do not need changing.

`-Apply` makes the changes and `-WhatIf` previews them. Neither one picks what to change; `-Include` and
`-Exclude` do that.

A bare `-Apply` applies the **Tweaks** section only. It installs no tools. The run prints that before it
starts, together with the number of tool cards it left alone. To include tools:

```bat
Start-Dingo.cmd -Apply -Include tools
Start-Dingo.cmd -Apply -Include tweaks,tools
```

`-Include` and `-Exclude` also take setting IDs, separated by commas:

```bat
Start-Dingo.cmd -Apply -Include widgets,taskbar-search
Start-Dingo.cmd -Apply -Include tools -Exclude tool-7zip
```

Other commands:

```bat
Start-Dingo.cmd -ListSettings
Start-Dingo.cmd -Help
Start-Dingo.cmd -Version
```

Add `-OutputFormat Json` to `-WhatIf`, `-Apply`, or `-ListSettings` for machine-readable output. In JSON, the apply mode is reported as `"Mode": "Apply"`. Add `-NoRestartExplorer` to skip the File Explorer restart.

### What a run prints

A run has two steps, and each one counts to its own total:

```
Dingo quick apply: applying 43 change(s).
Step 1 of 2: 26 of the 43 change(s) need administrator approval.
  1/26 Time zone
  2/26 Region and formats
  still working: Display language: Downloading - Windows is downloading the en-GB pack... [3:00 so far]
  26/26 Display language
Step 2 of 2: applying and checking all 43 change(s).
  1/43 [time-zone] Applying UTC...
  1/43 [time-zone] Succeeded: UTC
```

A change that is going to cost real time says so before the work starts, as a **Note** line. The display language is the one that matters: if this computer has no pack for the language you chose, Windows must fetch it from Windows Update, and that one step usually takes about ten minutes. Every other selected change still runs. Deselect the display language, or pick a language whose pack is already on the machine, to keep a run to a minute or two.

The word is **change**, not setting. A plan holds Windows settings, but also tools to install, shortcuts to write, file types to claim, and the PATH.

**Step 1** is the part Windows must approve. It runs first, in a second process, so it is counted out of its own total. A line appears as each change finishes.

**Step 2** is every selected change, the approved ones included. This is where each one is finished off and its final state read back, so this count is the whole plan.

A change that takes a long time, such as a language pack or a tool download, says `still working` once a minute with the time so far.

When the run ends, anything you still have to do is printed as a **Next** line:

```
Dingo finished: 42 succeeded; 1 partially applied; 0 failed. Log: ...
Next: Close this terminal and open a new one before the tool commands work. A PATH change reaches new windows only. The launchers are in C:\DFIR\Tools\bin.
Next: Display language needs you to sign out and back in, or restart Windows, before it can finish applying. Then run Dingo again to check.
```

The PATH line is left out when this terminal already has the folder, so it only appears when you really are waiting on something. A quiet screen never means a stopped run. Full detail goes to the log either way.

### Run the script directly

`Start-Dingo.cmd` is a convenience. It picks the right PowerShell switches for you and holds the window open if a run fails. For a command-line run you can call the script instead:

```powershell
.\Dingo.ps1 -Apply -Include tweaks,tools
```

Everything above works the same way. Two differences:

- **Tab completion works.** Type `.\Dingo.ps1 -` and press Tab. PowerShell reads the switches from the script. The `.cmd` cannot do this, because PowerShell cannot read the switches of a batch file.
- **The window does not wait.** A failed run closes straight away, so read the exit code or the log.

If PowerShell refuses to run the script, your machine blocks local scripts. Allow them for that one window:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

Add `-ToolRoot` to use a different tools folder for one run, without saving it:

```bat
Start-Dingo.cmd -Apply -Include tools -ToolRoot "D:\DFIR\Tools"
```

Add `-InstalledTools Keep` to leave tools that are already installed at the version they are, for one run only. `-InstalledTools Update` does the opposite. See [Tools that are already installed](#tools-that-are-already-installed).

```bat
Start-Dingo.cmd -Apply -Include tools -InstalledTools Keep
```

A folder Dingo cannot use ends the run with exit code `2` and says why. See [Where tools are installed](#where-tools-are-installed) for the saved option and the rules.

Exit codes: `0` success, `1` a setting failed, `2` bad command line, `3` Dingo already running.

Do not apply changes from an elevated console that runs as a different account. Dingo must stay in your signed-in account, so per-user settings land in the right profile. An elevated console that is the signed-in account is allowed.

## What it changes

Forty-seven cards. The ID is what `-Include` and `-Exclude` accept. **Admin** means Windows asks for approval.

An ID names the setting, never a value it can hold. `time-zone`, not `timezone-utc`: UTC is one choice of many, and an ID that names it goes stale the day a second choice appears. A test holds this for every card that offers a list.

### Region and language

Each card offers a list to choose from.

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `time-zone` | Time zone | yes | UTC |
| `region` | Region and formats | no | Australia (en-AU) |
| `display-language` | Display language | yes | Australian English (en-AU) |
| `date-time-format` | Date and time format | no | yyyy-MM-dd HH:mm |

### Taskbar

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `taskbar-search` | Search box | no | Hidden |
| `task-view` | Task View button | no | Hidden |
| `widgets` | Windows Widgets | no | Removed for this account |
| `m365-copilot` | Microsoft 365 Copilot app | no | Removed for this account |
| `taskbar-combine` | Combine taskbar buttons | no | Never combine |
| `end-task` | End task on right-click | no | Enabled |

### File Explorer

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `explorer-landing` | Default landing page | no | This PC |
| `hidden-files` | Hidden files and folders | no | Shown |
| `file-extensions` | File-name extensions | no | Shown |
| `protected-files` | Protected system files | no | Shown (caution) |
| `expand-nav` | Expand navigation pane | no | Enabled |
| `folder-view` | Default folder view | no | Details for every folder |

### Windows features and updates

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `onedrive` | OneDrive file sync | yes | Disabled by policy |
| `windows-copilot` | Windows Copilot | yes | Disabled |
| `long-paths` | Win32 long paths | yes | Enabled |
| `resume` | Cross-device Resume | yes | Disabled |
| `background-services` | Background services | yes | Start only when needed |
| `windows-update` | Automatic updates and restarts | yes | Manual (you choose when to update) |

`background-services` sets five services that start with Windows to start only when needed: Downloaded Maps Manager, Storage Service, Inventory and Compatibility Appraisal, Windows AI Components Host, and Windows Health and Optimized Experiences. It also disables Microsoft Usage and Quality Insights. A Windows version that lacks one of these services is skipped for that service. Switching back puts back the start types of a clean Windows 11 install.

### Privacy

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `diagnostic-data` | Diagnostic data and activity tracking | yes | Reduced (diagnostic data off, or required where off is not allowed) |
| `telemetry-service` | Telemetry service (DiagTrack) | yes | Disabled |
| `defender-samples` | Defender automatic sample submission | yes | Never send |

`diagnostic-data` turns diagnostic data **Off** on Enterprise, Education, and Server editions. Microsoft allows **Off** only on those editions, so on Pro and Home the card sets **Required**, the lowest level they allow. The card reads the edition when Dingo starts and says which level it will set. Switching back puts back the values a clean Windows install has. It leaves the advertising ID and tailored experiences alone, because you choose them during Windows setup.

`defender-samples` stops Defender from uploading suspicious files, which can be case evidence. **Caution:** this also turns off Block at first sight. A Group Policy or Intune setting wins over this card, and the card says so when one is set.

### Microsoft Edge

Restart Edge after these.

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `edge-first-run` | First-run and import extras | yes | Suppressed |
| `edge-passwords` | Edge password manager | yes | Disabled |
| `edge-copilot` | Copilot in Edge | yes | Disabled |
| `edge-search-engines` | Search engines | yes | DuckDuckGo (default) and Google, no Bing |
| `edge-debloat` | Clutter and new tab page | yes | Removed |

### Windows Terminal and Start menu

| ID | Setting | Admin | Preferred |
| --- | --- | --- | --- |
| `terminal-cwd` | PowerShell starting directory | no | Parent process directory |
| `start-bing` | Bing/web search | yes | Disabled |
| `start-recommendations` | Recommendations | yes | Disabled |

## Tools

Each tool card has two choices. Apply does what the card says:

- **Install if missing** installs a missing tool, and leaves a tool that is already there alone. The command line and its JSON output call this choice `Installed`.
- **Update installed tool** fetches a newer version of a tool that is already there. If it is up to date, nothing is downloaded.

A card with a newer version out starts on **Update installed tool**. Every other card starts on **Install if missing**. See [Tools that are already installed](#tools-that-are-already-installed). Neither choice removes a tool.

Two buttons at the top of the Tools section select cards for you. They act on every tab in Tools: the tools, their shortcuts, the **Run tools from anywhere** launchers, and the file types. They never touch a Tweaks card.

- **Choose all tools** selects every card in the Tools section.
- **Select only tools missing or out of date** selects only the cards that are amber: missing, incomplete, or, when the Options tab says to update installed tools, older than the latest version. A tool that is up to date is left out. A card Dingo could not read is left out too.

Both buttons put each card back on the choice it starts on, even if you changed it by hand.

### Licences of the tools

Each tool that Dingo installs is a separate product with its own licence. Dingo's own licence (Apache 2.0, in `LICENSE`) covers Dingo only. It does not cover the tools.

Before you use a tool, read its licence and make sure you accept its terms. Some tools are free only for some uses, such as personal or non-commercial work. Others need a paid licence for use at work. You are responsible for using each tool within its terms. The tool's own website, or the licence file in its folder, gives the terms.

### Tools that are already installed

When the window opens, Dingo looks for a newer version of every installed tool. This runs in the background, so the window is ready at once, and each card changes when its answer comes in. It takes a few seconds, and needs a network connection. Press **Read settings again** to check again.

A card then says one of these:

- **Installed (1.2); 1.4 is out.** A newer version is out.
- **Installed (1.4), up to date.** Nothing newer.
- **Installed; version not recorded, latest is v2.0.** Dingo does not know which version is in the folder. See below.

- **Installed; its own script fetches only changed files.** Eric Zimmerman's tools. See the table below.

If the check cannot finish, for example with no network, the card stays as it was. Hover over the card's state to read why.

A card with a newer version out, or with no recorded version, then moves to **Update installed tool** and turns amber. The card does not switch itself on: select it, or press **Select only tools missing or out of date**. A choice you make by hand on a card is never changed by the check.

The **Options** tab decides which choice those cards start on:

- **Start an out-of-date tool on Update installed tool.** This is the default.
- **Start every tool on Install if missing.** The cards still say when a newer version is out, but they stay green and on **Install if missing**. To update one tool, choose **Update installed tool** on its card.

A command-line run has no cards, so it checks each selected tool that is installed before it starts, and picks the same choice a card would. `-WhatIf` shows the choice in the `Target` column.

The choice is saved in `%LOCALAPPDATA%\Dingo\config.json`, next to the tools folder.

How Dingo knows the version, for each kind of tool:

| Tool comes from | Installed version | Latest version |
| --- | --- | --- |
| winget | `winget list` | `winget list`. Dingo runs `winget install` only when winget offers a newer version. |
| A GitHub release | `.dingo-release.json` in the tool's folder, or the version the program reports | The latest release on GitHub |
| Arsenal Image Mounter | `.dingo-release.json` in the tool's folder, or the version the program reports | The file name on the vendor's download page |
| Dissect (pip) | The venv's own record | PyPI |
| Eric Zimmerman's tools | Not needed | The author's script compares each file with the published one, and downloads only the files that changed. |

Dingo writes `.dingo-release.json` each time it unpacks a release, from version 0.8.13 on. It also writes down the version the program reported then. If the program reports another version later, someone has put a different release in the folder by hand, so Dingo stops trusting the record.

With no record to trust, Dingo asks the program itself. A program often reports more parts than its release: MemProcFS 5.14.13.203 is release v5.14, and AzCopy 10.32.8.0 is v10.32.8. So Dingo compares only as many parts as the release has. If the program reports no version, or one that cannot be compared, the card says **version not recorded** or **cannot compare**. Dingo then updates the tool once and records the version.

Sometimes winget cannot match an installed tool to its package. On the PC this was tested on, that happened to PowerShell 7. Then winget cannot compare versions, and the card says so and starts on **Install if missing**. If you choose **Update installed tool** on it anyway, the update fails and says why: Dingo does not run `winget install`, because it would treat the tool as missing and install the package again.

An update that fails leaves the card **Failed**, and says whether the tool is still installed. A tool that is open while it is updated can make the update fail. Close it, then apply again.

The cards are shown in name order, and the **Install tools** tab has a search box above the list. Type part of a name, such as `haya`, and only the matching cards stay on screen. Type more than one word and a card must match every word. The search only hides cards; a tool you already selected stays in the plan while it is out of sight. Press **Clear** to show the whole list again.

| ID | Tool | Admin |
| --- | --- | --- |
| `tool-7zip` | 7-Zip | yes |
| `tool-notepadplusplus` | Notepad++ | yes |
| `tool-ripgrep` | ripgrep | no |
| `tool-librewolf` | LibreWolf | yes |
| `tool-powershell` | PowerShell 7 | yes |
| `tool-python` | Python 3.13 | yes |
| `tool-uv` | uv | yes |
| `tool-git` | Git | yes |
| `tool-gh` | GitHub CLI | yes |
| `tool-sqlitebrowser` | DB Browser for SQLite | yes |
| `tool-hashcheck` | HashCheck | yes |
| `tool-dotnet-desktop-9` | .NET 9 Desktop Runtime | yes |
| `tool-dotnet-desktop-10` | .NET 10 Desktop Runtime | yes |
| `tool-eztools` | Eric Zimmerman's tools | yes |
| `tool-memprocfs` | MemProcFS | yes |
| `tool-volatility3` | Volatility 3 | yes |
| `tool-volatility2` | Volatility 2 | yes |
| `tool-hayabusa` | Hayabusa | yes |
| `tool-velociraptor` | Velociraptor | yes |
| `tool-duckdb` | DuckDB | yes |
| `tool-arsenalimagemounter` | Arsenal Image Mounter | yes |
| `tool-azurestorageexplorer` | Azure Storage Explorer | yes |
| `tool-azcopy` | AzCopy | yes |
| `tool-dissect` | Dissect | yes |

Select .NET 10 as well as Eric Zimmerman's tools. Those tools need it, and a fresh Windows 11 does not have it. Dingo installs it first, so one run installs both in the right order. Arsenal Image Mounter and Azure Storage Explorer need .NET 10 too.

.NET 9 is a separate card, for tools still built on .NET 9. Eric Zimmerman's tools moved from .NET 9 to .NET 10 in October 2026, and a .NET 9 install does not satisfy them. The two runtimes sit side by side; installing one does not touch or replace the other.

The table above is the order Dingo installs in, not the order the window shows. The window sorts the cards by name so a growing list stays easy to read. The plan still runs in the order above, so a runtime is always installed before the tools that need it.

Most tools come from winget, so you need a network connection. Dingo also checks the winget version before it installs anything. A client older than 1.6 cannot read the package list Microsoft publishes today, and every install fails with `0x8a15000f`, "Data required by the source is missing". When Dingo is running as an administrator it repairs winget itself with `Repair-WinGetPackageManager`, then carries on. Otherwise it stops and tells you to install the latest App Installer from <https://aka.ms/getwinget>. Before it repairs anything, Dingo checks it can reach the App Installer download, and the PowerShell Gallery when the repair module is missing or too old. A computer with no route out is told so by name, rather than waiting for a download to time out. Eric Zimmerman's tools are not in winget. Dingo runs the author's own `Get-ZimmermanTools.ps1` over HTTPS and checks its SHA256 before running it. They install to `EZTools\net` inside the tools folder, `C:\DFIR\Tools` by default, and the .NET 10 set is about 1.8 GB on disk. Dingo runs the script with `-NoUpdate`, so the checked copy is the one that runs. An older install left an `EZTools\net9` folder. The author's script no longer updates it, and you can delete it.

MemProcFS, Volatility 3, Volatility 2, Hayabusa, Velociraptor, DuckDB, and AzCopy are not in winget either. Each one ships a file on its own GitHub releases page, so Dingo reads the latest release, downloads the Windows file, and unpacks it into its own folder inside the tools folder:

| Tool | Folder | Command |
| --- | --- | --- |
| MemProcFS | `MemProcFS` | `MemProcFS` |
| Volatility 3 | `Volatility3` | `vol`, `volshell` |
| Volatility 2 | `Volatility2` | `vol2` |
| Hayabusa | `Hayabusa` | `hayabusa` |
| Velociraptor | `Velociraptor` | `velociraptor` |
| DuckDB | `DuckDB` | `duckdb` |
| AzCopy | `AzCopy` | `azcopy` |

All seven are command-line tools, so they get no Start menu or Desktop shortcut. Select **Run tools from anywhere** to type the commands above from any folder. Volatility 3 and Volatility 2 are the standalone Windows builds, so no Python install is needed.

Volatility 2 is the older 2.6 release. Its command is `vol2`, so it does not clash with `vol` from Volatility 3. The project is archived, and 2.6 from 2016 is its last release, so Dingo will not find an update for it.

Velociraptor publishes its Windows program compressed as a `.gz` file, such as `velociraptor-v0.77.3-windows-amd64.exe.gz`. Dingo takes the plain AMD64 program, not the `-legacy` build or the MSI. It unpacks it to `velociraptor.exe`, so the path stays the same after an update. The program asks Windows for administrator rights. If your account is an administrator, start it from an administrator terminal. A normal terminal gives "The requested operation requires elevation".

### Arsenal Image Mounter

Arsenal Image Mounter mounts a forensic disk image as a real disk, so ordinary Windows tools can read it. It needs the **.NET 10 Desktop Runtime**, so select that card as well.

It is the one tool that is in neither winget nor a GitHub release. Arsenal Recon publish it only through their own download page, behind a MEGA link that changes with every release. So the catalog holds a page address and a product name, never a download address:

1. Dingo reads <https://arsenalrecon.com/downloads> over HTTPS.
2. It finds the link whose product name sits just before it. If no link matches, or more than one does, the page has been laid out again. Then Dingo asks MEGA for the name of each file on the page, and uses the one file named like `Arsenal-Image-Mounter-v*.zip`. If there is not exactly one, Dingo stops and tells you to download it by hand. It never guesses which file to run.
3. It asks MEGA for the file, and refuses any address that is not MEGA's own storage.
4. It checks the file name MEGA reports against `Arsenal-Image-Mounter-v*.zip`.
5. It downloads and decrypts the file, then checks it against the checksum carried inside the link itself.

Step 5 is the important one. A MEGA link holds the decryption key after the `#`, and that key also carries a checksum of the original file. So Dingo can prove the bytes are exactly what Arsenal Recon uploaded, without any published SHA256. If the checksum does not match, the file is thrown away and nothing is unpacked.

This proves the file matches its link. It does not prove the link is theirs; that rests on the HTTPS certificate of `arsenalrecon.com`, the same trust Dingo already places in a GitHub download. Every run records the page, the link, the file name, its size, its SHA256, and both checksums in the log folder, so a run can be audited afterwards.

The archive wraps everything in a folder that carries the version, such as `Arsenal-Image-Mounter-v3.13.368`. Dingo takes that wrapper off, so the tool always sits at `ArsenalImageMounter` inside the tools folder and the Start menu shortcut keeps working after an update.

| Tool | Folder | Command | Shortcut |
| --- | --- | --- | --- |
| Arsenal Image Mounter | `ArsenalImageMounter` | `aim_cli` | Arsenal Image Mounter |

Use of the tool is governed by the Arsenal Recon licence, which is in that folder. Mounting an image for the first time makes Windows install Arsenal's disk driver, so expect a Windows prompt then. Dingo does not install that driver; only the tool does, when you use it.

Hayabusa puts its version in the program name, such as `hayabusa-4.1.0-win-x64.exe`. Dingo always names the launcher `hayabusa` and points it at the newest copy in the folder, so the command never changes when you update.

Dingo builds the download address itself from the repository name, so a catalog entry can never send the download to another site. A release file is rebuilt for every version, so no SHA256 can be pinned in advance; Dingo records the hash of what it actually fetched in the log and the journal. It also writes the release it unpacked to `.dingo-release.json` in the tool's folder, so it can tell later whether a newer one is out.

### PowerShell 7, Python, and Dissect

**PowerShell 7** installs `pwsh.exe` beside Windows PowerShell 5.1. It does not replace it, and Dingo itself still runs on 5.1. The installer puts `pwsh` on the PATH.

**Python 3.13** installs for every account, in `C:\Program Files\Python313`. The installer puts `python` and `py` on the PATH.

The version is 3.13 on purpose. Dissect installs on Python 3.14, but it does not start there: its path code covers Python 3.10 to 3.13 only. Python 3.14 goes in a different folder, so a later Python card does not replace this one.

**Dissect** is Fox-IT's forensic framework. It is on PyPI, not in winget. Select the Python card as well. Dingo installs Python first, so one run installs both.

Dingo puts Dissect in a venv of its own: `Dissect` inside the tools folder, so `C:\DFIR\Tools\Dissect` by default. A venv is a private Python folder. Dissect's many packages stay in it, and never mix with the Python you use for your own scripts.

1. Dingo makes the venv with `C:\Program Files\Python313\python.exe`. It never uses plain `python`, because on a fresh Windows that is the Microsoft Store stub.
2. It updates pip inside the venv.
3. It runs `pip install dissect`.
4. It writes the version of every package in the venv to the log and the journal, so a run can be audited afterwards.

**Update installed tool** runs `pip install --upgrade dissect` in the same venv.

| Tool | Folder | Command |
| --- | --- | --- |
| Dissect | `Dissect` | `target-query`, `target-shell`, `target-fs`, `target-info`, `rdump`, and about 30 more |

Select **Run tools from anywhere** to type these from any folder. The venv holds its own `python.exe` and `pip.exe` too. Dingo makes no launcher for those, so `python` still means the real Python.

A venv is tied to the Python that made it. If you remove Python 3.13, Dissect stops working. Install Python again, then choose **Update installed tool** on Dissect.

### Where tools are installed

A tool with its own installer goes where that installer puts it. A tool without one, such as Eric Zimmerman's set, goes in Dingo's **tools folder**: `C:\DFIR\Tools` by default. Change it on the **Options** tab.

- The choice is saved in `%LOCALAPPDATA%\Dingo\config.json`. No administrator approval needed.
- The launcher folder is always `bin` inside the tools folder, so moving one moves both.
- Changing it moves nothing. A tool already installed stays where it is. Install it again to put it in the new folder.
- Dingo refuses a network path, a drive letter on its own, and anything inside `%SystemRoot%`, `%ProgramFiles%`, or `C:\Users`. The launcher folder goes on the computer PATH, so a standard account must not be able to write to it.

### Shortcuts and PATH

| ID | Card | What it does |
| --- | --- | --- |
| `tools-start-menu` | Start menu shortcuts | Writes shortcuts to `...\Start Menu\Programs\DFIR Tools` |
| `tools-desktop` | Desktop shortcuts | Writes shortcuts to `C:\Users\Public\Desktop` |
| `tools-taskbar-pins` | Pin to taskbar | Pins Windows Terminal and LibreWolf to the taskbar |
| `tools-on-path` | Run tools from anywhere | Puts the tools `bin` folder on the computer PATH |

**Run tools from anywhere** writes one small `.cmd` launcher per command-line tool into `bin` inside the tools folder, `C:\DFIR\Tools\bin` by default, then adds that one folder to the PATH. You can then type this from any folder:

```bat
EvtxECmd -d "C:\Evidence"
```

The folder goes at the **end** of the PATH, so no tool can shadow a Windows command such as `find`. A PATH change reaches new windows only. Restart any open terminal.

Shortcuts are written for window tools only, and only for tools that are on disk. 7-Zip, Notepad++, and DB Browser make their own Start menu entries, so Dingo does not add more.

These cards turn the feature on or off. After a card is on, each tool you install or update later gets its launcher or shortcut straight away. You do not need to apply the card again. This also moves the `hayabusa` launcher to the new program after an update.

- A launcher is written only when `bin` is already on the computer PATH. A tool install never changes the PATH.
- A shortcut is written only to a folder that already holds a Dingo shortcut.
- If a file with the same name is not Dingo's, Dingo leaves it alone. The tool still installs, and the card says **Partly set up**. Apply the card to see why.

All four cards are reversible. Turning one off removes only the files Dingo marked as its own.

**Pin to taskbar** pins Windows Terminal and LibreWolf for every account on the computer. Windows 11 gives scripts only one supported way to pin: the Start Layout policy, with a taskbar layout file. Dingo writes the file to `C:\ProgramData\Dingo\TaskbarLayout.xml`, then sets these two values in `HKLM\SOFTWARE\Policies\Microsoft\Windows\Explorer`:

| Value | Data |
| --- | --- |
| `StartLayoutFile` | the path to the file |
| `LockedStartLayout` | `1` |

- Sign out and sign in again after you apply the card. On Windows 11 25H2 the pins can appear straight away. But until you sign in again, LibreWolf opened from its pin gets a second taskbar button. After the sign-in, the pin and the window share one button.
- Dingo adds pins after the apps already on the taskbar. It never removes a pin.
- LibreWolf is pinned through its own Start menu shortcut, so it is pinned only once it is installed. If you install LibreWolf after the card is on, Dingo adds it to the file straight away.
- The LibreWolf installer makes its Start menu shortcut with no app ID, but the LibreWolf window has one. Windows groups a pin and a window by this ID, so without it an open LibreWolf gets a second taskbar button. Dingo writes the ID onto the shortcut before it pins it. The ID is the one LibreWolf uses for its install, such as `83C1C0F3FA8524B1` for `C:\Program Files\LibreWolf`.
- On Windows 11 24H2 and later, you can unpin a Dingo pin, and Windows does not pin it again.
- If your organisation already sets the Start Layout policy, the card says **Set by another policy**, and Dingo does not change it.
- To remove the pins, choose **Not pinned** and apply, then sign out and sign in. Dingo keeps the policy but empties its layout file. Windows removes a pin only when the layout file stops listing it. Removing the policy leaves the pins on the taskbar.

Microsoft documents this in [Configure the Windows taskbar pinned apps](https://learn.microsoft.com/en-us/windows/configuration/taskbar/pinned-apps).

### File associations

These are your account's choices, so no administrator approval is needed.

| ID | Card | Types |
| --- | --- | --- |
| `assoc-notepadplusplus` | Notepad++ | `.json` `.md` `.yml` `.yaml` `.ini` `.conf` |
| `assoc-eztools` | Eric Zimmerman's tools | `.csv` `.tsv` to Timeline Explorer, `.dat` to Registry Explorer |
| `assoc-sqlitebrowser` | DB Browser for SQLite | `.db` `.sqlite` `.sqlite3` |

Windows only lets Dingo take a file type that nothing has claimed yet. A type that already carries a user choice is locked by Windows, and no method can take it on a machine that is not domain joined. That is why `.txt` and `.log` are absent: Windows Notepad owns them and will not give them up. For any type it cannot take, Dingo adds an **Open with** entry instead, and the card names the types and says why.

Turning a card off puts back whatever the type pointed at before.

## Good to know

- Tools and their shortcuts can be done in one run. Tool cards run first, then shortcuts, associations, and PATH.
- Rerunning Dingo is safe. It writes and verifies the same values.
- A failed setting does not stop the rest. There is no automatic rollback, so a part-applied change stays visible in the results.
- **Stop** finishes the card it is on, then starts no more. The cards it did not start show **Skipped**, not Failed, and nothing on them was changed. Select them and click Apply to run them later.
- The log lists every selected card when you click Apply. It also records each click on a select button, such as **Select only tools missing or out of date**, with the cards that button selected.
- Some settings need a sign-out or a restart. Dingo raises a dialog and names them.
- Widgets removal is the one change with no way back.
- Logs go to the `Logs` folder beside the script. Dingo keeps the 20 newest.
- Windows Terminal must have been opened once, so its settings file exists.
- A display language with no pack on the machine is a download of about ten minutes. Windows ships no Australian interface, so Australian English is supplied through the British pack with the language set to en-AU on top. Pick a language whose pack is already on the machine to skip the wait.
- Only one Dingo run per Windows account at a time.

Inspect a run that was interrupted:

```bat
Start-Dingo.cmd -RecoveryReport
```

A missing completion record means **unknown**, not safe. Read the settings again before you retry.

## Add your own tools

Put a `Tools.json` file next to `Dingo.ps1`. A new `id` adds a tool. A matching `id` replaces a built-in one.

Any path may hold `%DINGO_TOOL_ROOT%`, which Dingo replaces with the tools folder. Use it for a tool with no installer of its own. `%ProgramFiles%` and other environment variables work too.

```json
{
  "tools": [
    {
      "id": "tool-hxd",
      "name": "HxD",
      "category": "Text and data",
      "description": "Hex editor.",
      "install": { "kind": "winget", "package": "MHNexus.HxD", "scope": "machine" },
      "detect": [ { "kind": "uninstall-key", "match": "HxD*" } ]
    }
  ]
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `id` | yes | Like `tool-example`: lower case, digits, hyphens |
| `name` | yes | Shown on the card |
| `category` | no | Defaults to `Tools` |
| `description` | no | Defaults to "Install \<name\>" |
| `install.kind` | no | `winget` (default), `script`, `github-release`, `mega-page`, or `python-venv` |
| `install.package` | winget only | The exact winget package id |
| `install.url` | script and mega-page | `https://` address. Plain `http` is refused. For mega-page it is the page the link is published on, not the file |
| `install.sha256` | no | Expected SHA256 for a script. A mismatch blocks it |
| `install.repo` | github-release only | The repository as `owner/name`. Dingo builds the address from it |
| `install.assetPattern` | github-release and mega-page | Wildcard for the file, such as `duckdb?cli-windows-amd64.zip`. It must be a `.zip`. For github-release it must match exactly one release file; for mega-page the name the server reports must match it, or nothing is unpacked |
| `install.dest` | script, github-release, mega-page, and python-venv | Folder to install into. For python-venv it is the venv folder |
| `install.python` | python-venv only | Full path of the `python.exe` that builds the venv, such as `%ProgramFiles%/Python313/python.exe`. Plain `python` is refused |
| `install.packages` | python-venv only | List of pip package names. Each may carry an extra and one version condition, such as `dissect.target[full]==3.25.1`. Anything that looks like a pip option is refused |
| `install.linkName` | mega-page only | The product name to look for on the page. Exactly one link must sit next to it, or Dingo stops |
| `install.stripRoot` | no | github-release and mega-page. `true` takes off a single wrapping folder, for an archive whose top folder carries the version |
| `install.arguments` | no | Extra arguments. `-Dest` is always passed for you |
| `install.timeoutMinutes` | no | 1 to 240. Default 15 (winget), 30 (github-release, mega-page, and python-venv), or 45 (script) |
| `install.scope` | no | `machine` (default) or `user` |
| `install.source` | no | winget only. Defaults to `winget` |
| `install.installerType` | no | winget only. Passed as `--installer-type`, such as `wix`. Use it when a package also offers an MSIX that fails for a machine install |
| `detect` | yes | One or more detect rules |
| `detectMode` | no | `any` (default) or `all` |
| `requires` | no | Other tool IDs this one needs |
| `shims.from` | no | Folder to scan for command-line programs, for the PATH card |
| `shims.pattern` | no | Defaults to `*.exe` |
| `shims.recurse` | no | Defaults to `true` |
| `shims.exclude` | no | List of file name wildcards that get no launcher, such as `python*.exe` in a venv |
| `shims.name` | no | One steady launcher name. Use it when the program name holds its version. Dingo then writes one launcher, pointing at the newest matching file |
| `shortcuts[].name` | yes, in the list | Becomes a file name, so slashes and colons are refused |
| `shortcuts[].target` | yes, in the list | The program. Use forward slashes |
| `shortcuts[].arguments` | no | Extra arguments |
| `associations[].extension` | yes, in the list | Must start with a dot |
| `associations[].target` | yes, in the list | The program that opens it |
| `associations[].description` | no | Type name Explorer shows, such as `JSON file` |

Detect rules:

| Kind | Field | Meaning |
| --- | --- | --- |
| `uninstall-key` | `match` | Wildcard on the uninstall display name, such as `7-Zip*` |
| `file` | `path` | A file that must exist. Wildcards allowed. Use forward slashes |
| `command` | `command` | A program on the PATH, such as `rg.exe` |

A `mega-page` entry is for a vendor who publishes only through a MEGA link that changes with each release. Dingo reads the page, takes the one link that sits next to `linkName` (or, if the page no longer shows that, the one file on the page whose name matches `assetPattern`), checks the file name against `assetPattern`, and checks the decrypted file against the checksum carried in the link. See the Arsenal Image Mounter section above for what each step guards against.

A tool entry Dingo cannot read is skipped, and the reason is logged. A broken `Tools.json` is ignored, and the built-in list is used. Dingo always starts.

`Tools.json` names commands Dingo will run. Treat it as carefully as `Dingo.ps1`.

## Build a release

```powershell
.\Build-Release.ps1 -Verify
```

This writes `Dingo-<version>.zip` beside the script and prints its SHA256. The version is read from `Dingo.ps1`, so the file name cannot disagree with what the script reports.

The package holds `Dingo.ps1`, `Start-Dingo.cmd`, `README.md`, `LICENSE`, and `Tools.example.json`. That list lives in the build script. A file that is missing stops the build rather than producing a package with a hole in it.

`-Verify` unpacks the finished zip into a temporary folder and runs the self-tests from there, which is what proves the package works on its own rather than only where it was built.

## Tests

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\Tests\Phase1.Tests.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\Tests\Phase2.Tests.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\Tests\Phase3.Tests.ps1
```

All three suites run on Windows PowerShell 5.1 and on PowerShell 7. Phase 3 builds a small native probe with the
.NET Framework C# compiler that ships with Windows, so it needs no SDK.

These are isolated checks with mocked installers. They write no registry values. For real Windows validation, use the [Phase 4 VM test pack](Tests/Phase4/README.md) on a disposable VM, starting from a snapshot.

## Credits

**[Chris Titus Tech's WinUtil](https://github.com/ChrisTitusTech/winutil)** - most of Dingo's funtionality and features were inspired by this excellent project. Some of the Windows settings and tweaks, and the Edge debloat options come from WinUtil's well-researched `EdgeDebloat` list. WinUtil is a reference only. Dingo does not bundle or run any part of it.

- Microsoft's [Edge policy reference](https://learn.microsoft.com/en-us/deployedge/microsoft-edge-policies), for policy names, types, and values.
- Eric Lawrence's [Managing Edge via Policy](https://textslashplain.com/2020/08/24/managing-edge-via-policy/), which explains why some Edge policies are ignored on unmanaged devices.
