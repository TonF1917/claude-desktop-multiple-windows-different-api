# Settings sync (pins, starred, MCP servers) and the "same session in two instances" guard. Dot-sourced by Core.ps1.
Add-Type -AssemblyName System.Web.Extensions
$script:SetSnapFile = Join-Path $HomeRoot 'settings-snap.txt'
$script:PendingDir = Join-Path $HomeRoot 'pending-settings'   # <id>.json = canonical subset waiting for that (running) instance to restart
$script:Cpu2 = @{}
$script:Warned = @{}

function New-Js { $s = New-Object Web.Script.Serialization.JavaScriptSerializer; $s.MaxJsonLength = [int]::MaxValue; $s.RecursionLimit = 200; $s }
function Get-CfgPath($i) { Join-Path (Get-DataDir $i) 'claude_desktop_config.json' }
function Read-CfgDict($path) {
  if (-not (Test-Path $path)) { return $null }
  try { (New-Js).DeserializeObject([IO.File]::ReadAllText($path)) } catch { $null }
}
function New-Dict { New-Object 'Collections.Generic.Dictionary[string,object]' }

$script:OfficialOnlyMcpServers = @('nowledge-mem', 'nowledge-local')

function Unwrap-PsObj($v) {
  if ($null -ne $v -and $v -is [psobject]) { return $v.psobject.BaseObject }
  $v
}

function Copy-FilteredMcpServers($mcpObj, [bool]$keepOfficialOnly) {
  $res = New-Dict
  $raw = Unwrap-PsObj $mcpObj
  if (-not $raw) { return $res }
  $keys = if ($raw -is [Collections.IDictionary]) { @($raw.Keys) } else { @($raw.PSObject.Properties | ForEach-Object { $_.Name }) }
  foreach ($k in $keys) {
    if (-not $keepOfficialOnly -and ($script:OfficialOnlyMcpServers -contains [string]$k)) { continue }
    $val = if ($raw -is [Collections.IDictionary]) { $raw[$k] } else { $raw.$k }
    $res[[string]$k] = Unwrap-PsObj $val
  }
  $res
}

# the part of claude_desktop_config.json that makes two windows "feel the same": MCP servers (excluding official-only), starred sessions, pin order
function Get-SyncSubset($d) {
  $o = New-Dict
  if (-not $d) { return $o }
  if ($d.ContainsKey('mcpServers')) { $o['mcpServers'] = Copy-FilteredMcpServers $d['mcpServers'] $false }
  $e = $null
  if ($d.ContainsKey('preferences') -and $d['preferences'].ContainsKey('epitaxyPrefs')) { $e = $d['preferences']['epitaxyPrefs'] }
  if ($e) {
    foreach ($k in @($e.Keys)) { if ($k -like 'starred-*') { $o[$k] = $e[$k] } }
    if ($e.ContainsKey('dframe-local-slice')) {
      $sl = $e['dframe-local-slice']
      foreach ($k in 'pinnedOrder', 'homeProjectsPinnedOrder') { if ($sl.ContainsKey($k)) { $o["slice:$k"] = $sl[$k] } }
    }
  }
  $o
}
function Get-SubsetHash($subset) {
  $keys = @($subset.Keys | Sort-Object); $sorted = New-Dict; foreach ($k in $keys) { $sorted[$k] = $subset[$k] }
  $json = (New-Js).Serialize($sorted)
  $sha = [Security.Cryptography.SHA1]::Create()
  ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($json)))) -replace '-', ''
}
function Set-SyncSubset($path, $subset, [bool]$isOfficial = $false) {
  $d = Read-CfgDict $path; if (-not $d) { return }
  if (-not (Get-ChildItem (Split-Path $path) -Filter 'claude_desktop_config.json.bak-multi-*' -ErrorAction SilentlyContinue)) {
    Copy-Item $path ($path + '.bak-multi-' + (Get-Date -Format yyyyMMddHHmmss))
  }
  if ($subset.ContainsKey('mcpServers')) {
    $merged = Copy-FilteredMcpServers $subset['mcpServers'] $false
    if ($isOfficial -and $d.ContainsKey('mcpServers') -and $d['mcpServers']) {
      $existingMcp = Unwrap-PsObj $d['mcpServers']
      $eKeys = if ($existingMcp -is [Collections.IDictionary]) { @($existingMcp.Keys) } else { @($existingMcp.PSObject.Properties | ForEach-Object { $_.Name }) }
      foreach ($ok in $eKeys) {
        if ($script:OfficialOnlyMcpServers -contains [string]$ok) {
          $ov = if ($existingMcp -is [Collections.IDictionary]) { $existingMcp[$ok] } else { $existingMcp.$ok }
          $merged[[string]$ok] = Unwrap-PsObj $ov
        }
      }
    }
    $d['mcpServers'] = Unwrap-PsObj $merged
  }
  if (-not $d.ContainsKey('preferences')) { $d['preferences'] = New-Dict }
  if (-not $d['preferences'].ContainsKey('epitaxyPrefs')) { $d['preferences']['epitaxyPrefs'] = New-Dict }
  $e = $d['preferences']['epitaxyPrefs']
  foreach ($k in @($subset.Keys)) {
    if ($k -like 'starred-*') { $e[$k] = $subset[$k].psobject.BaseObject }
    elseif ($k -like 'slice:*') {
      if (-not $e.ContainsKey('dframe-local-slice')) { $e['dframe-local-slice'] = New-Dict }
      $e['dframe-local-slice'][$k.Substring(6)] = $subset[$k].psobject.BaseObject
    }
  }
  $tmp = $path + '.tmp'
  [IO.File]::WriteAllText($tmp, (New-Js).Serialize($d), (New-Object Text.UTF8Encoding $false))
  Move-Item $tmp $path -Force
}
function Test-PendingSettings($id) { Test-Path (Join-Path $PendingDir "$id.json") }
function Save-PendingSettings($id, $subset) { New-Item -ItemType Directory -Force $PendingDir | Out-Null; Write-Utf8 (Join-Path $PendingDir "$id.json") ((New-Js).Serialize($subset)) }
function Apply-PendingSettings($i) {
  $f = Join-Path $PendingDir "$($i.id).json"; if (-not (Test-Path $f)) { return }
  $p = (New-Js).DeserializeObject([IO.File]::ReadAllText($f))
  Set-SubsetKeep (Get-CfgPath $i) $p ($i.kind -eq 'official'); Remove-Item $f -Force
}

# Membership of "pinned" is not decided by a config file: the app writes isStarred into each session file (mirrored between windows),
# so the pinned set is derived from those flags; only the ORDER and the other keys follow the "last changed window wins" rule.
$script:StarCache = @{}
function Get-FlaggedStars {
  $best = @{}
  foreach ($f in Get-SessionFolders) {
    foreach ($kv in ([ShellProp]::Index($f.Path)).GetEnumerator()) {
      if (-not $best.ContainsKey($kv.Key) -or $kv.Value -gt $best[$kv.Key].t) { $best[$kv.Key] = @{ p = [IO.Path]::Combine($f.Path, $kv.Key); t = $kv.Value } }
    }
  }
  $out = [Collections.ArrayList]::new()
  foreach ($k in ($best.Keys | Sort-Object)) {
    $e = $best[$k]; $c = $script:StarCache[$e.p]
    if (-not $c -or $c.t -ne $e.t) {
      $txt = [IO.File]::ReadAllText($e.p)
      $c = @{ t = $e.t; star = ($txt -match '"isStarred":true' -and $txt -notmatch '"isArchived":true') }; $script:StarCache[$e.p] = $c
    }
    if ($c.star) { [void]$out.Add([IO.Path]::GetFileNameWithoutExtension($k)) }
  }
  , $out
}
function Test-SubsetEmpty($sub) {
  (@($sub['starred-local-code-sessions']).Count -eq 0) -and (@($sub['slice:pinnedOrder']).Count -eq 0) -and (-not $sub.ContainsKey('mcpServers'))
}
function Update-SubsetFromFlags($sub, $flagged, $orderHint) {   # make starred list / pin order agree with the per-session flags
  if ($flagged.Count -eq 0) { return $sub }
  $set = New-Object 'Collections.Generic.HashSet[string]'; foreach ($x in $flagged) { [void]$set.Add($x) }
  $list = [Collections.ArrayList]::new(); $seen = New-Object 'Collections.Generic.HashSet[string]'
  foreach ($src in @($orderHint, @($sub['starred-local-code-sessions']), $flagged)) {
    foreach ($x in @($src)) { if ($x -and $set.Contains([string]$x) -and $seen.Add([string]$x)) { [void]$list.Add([string]$x) } }
  }
  $sub['starred-local-code-sessions'] = $list
  $po = [Collections.ArrayList]::new(); $inPo = New-Object 'Collections.Generic.HashSet[string]'
  foreach ($x in @($sub['slice:pinnedOrder'])) {
    $s = [string]$x
    if ($s.StartsWith('code:')) { if ($set.Contains($s.Substring(5)) -and $inPo.Add($s)) { [void]$po.Add($s) } } elseif ($s) { [void]$po.Add($s) }
  }
  foreach ($x in $list) { if ($inPo.Add("code:$x")) { [void]$po.Add("code:$x") } }
  $sub['slice:pinnedOrder'] = $po
  $sub
}
function Set-SubsetKeep($path, $subset, [bool]$isOfficial = $false) {   # never wipe: an empty list does not overwrite a non-empty one
  $cur = Get-SyncSubset (Read-CfgDict $path)
  foreach ($k in @($subset.Keys)) {
    if (($k -like 'starred-*' -or $k -like 'slice:*') -and @($subset[$k]).Count -eq 0 -and @($cur[$k]).Count -gt 0) { [void]$subset.Remove($k) }
  }
  Set-SyncSubset $path $subset $isOfficial
}

# One pass: find the window whose subset changed since the last agreed state and spread it to the others.
function Invoke-SettingsSync($cfg, $mains) {
  $all = @($cfg.instances); $running = @{}
  foreach ($m in $mains) { $x = Find-InstanceOf $m $all; if ($x) { $running[$x.id] = $true } }
  $flagged = Get-FlaggedStars
  $info = @{}
  foreach ($i in $all) {
    $path = Get-CfgPath $i; if (-not (Test-Path $path)) { continue }
    $raw = Get-SyncSubset (Read-CfgDict $path)
    $sub = Update-SubsetFromFlags $raw $flagged $null
    $info[$i.id] = @{ i = $i; sub = $sub; h = (Get-SubsetHash $sub); t = (Get-Item $path).LastWriteTimeUtc; empty = (Test-SubsetEmpty $raw) }
  }
  if ($info.Count -lt 2) { return }
  $snap = if (Test-Path $SetSnapFile) { (Get-Content $SetSnapFile -Raw).Trim() } else { $null }
  $cands = @($info.Values | Where-Object { -not $_.empty })           # a fresh/empty window must never win
  if ($cands.Count -eq 0) { return }
  $winner = $null
  if (-not $snap) {
    $distinct = @($info.Values | ForEach-Object { $_.h } | Sort-Object -Unique)
    if ($distinct.Count -le 1) { Write-Utf8 $SetSnapFile $distinct[0]; return }
    $winner = if ($info.ContainsKey('official') -and -not $info['official'].empty) { $info['official'] } else { $cands | Sort-Object { $_.t } -Descending | Select-Object -First 1 }
  } else {
    $changed = @($cands | Where-Object { $_.h -ne $snap -and -not (Test-PendingSettings $_.i.id) })
    if ($changed.Count -eq 0) {
      # nothing "changed" but some window may still lag behind the agreed state (e.g. a new window): bring it to the newest agreed subset
      $lag = @($info.Values | Where-Object { $_.h -ne $snap -and -not (Test-PendingSettings $_.i.id) })
      if ($lag.Count -eq 0) { return }
      $winner = $cands | Sort-Object { $_.t } -Descending | Select-Object -First 1
    } else { $winner = $changed | Sort-Object { $_.t } -Descending | Select-Object -First 1 }
  }
  $canon = Update-SubsetFromFlags $winner.sub $flagged $winner.sub['slice:pinnedOrder']
  $ch = Get-SubsetHash $canon
  foreach ($e in $info.Values) {
    if ($e.h -eq $ch) { continue }
    if ($running.ContainsKey($e.i.id)) { Save-PendingSettings $e.i.id $canon; $script:StaleSince[$e.i.id] = Get-Date }
    else { Set-SubsetKeep (Get-CfgPath $e.i) $canon ($e.i.kind -eq 'official') }
  }
  Write-Utf8 $SetSnapFile $ch
}

# ---------------------------------------------------------------- same session in two instances
function Show-Toast([string]$title, [string]$text) {
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$([Security.SecurityElement]::Escape($title))</text><text>$([Security.SecurityElement]::Escape($text))</text></binding></visual></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch { Add-Content (Join-Path $StateDir 'agent.log') ("{0} toast failed: {1}" -f (Get-Date -Format s), $_) }
}
function Show-ReloadToast($inst, [int]$count) {
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $uri = "claudemulti://restart/$($inst.id)"
    $title = [Security.SecurityElement]::Escape("$($inst.name): new sessions from your other windows")
    $body = [Security.SecurityElement]::Escape("$count session(s) are not loaded in this window yet. Reload restarts it (unsent drafts are lost).")
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast launch='$uri' activationType='protocol'><visual><binding template='ToastGeneric'><text>$title</text><text>$body</text></binding></visual><actions><action content='Reload now' arguments='$uri' activationType='protocol'/></actions></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch { Add-Content (Join-Path $StateDir 'agent.log') ("{0} reload toast failed: {1}" -f (Get-Date -Format s), $_) }
}
function Get-SessionTitle([string]$cliId) {
  foreach ($f in Get-SessionFolders) {
    foreach ($p in [IO.Directory]::EnumerateFiles($f.Path, 'local_*.json')) {
      $txt = [IO.File]::ReadAllText($p)
      if ($txt.Contains($cliId) -and $txt -match '"title":"((?:[^"\\]|\\.)*)"') { return $Matches[1] }
    }
    break
  }
  $cliId
}
# Two Claude Code processes resuming one session id append to the same transcript and each keeps its own context.
# Warn when a session is live in two instances and one of them is busy.
function Invoke-ConcurrencyGuard($cfg, $mains) {
  $all = @($cfg.instances); $procs = @(Get-CimInstance Win32_Process); $by = @{}
  foreach ($m in $mains) {
    $inst = Find-InstanceOf $m $all; if (-not $inst) { continue }
    foreach ($c in (Get-Descendants $m.ProcessId $procs)) {
      if ($c.CommandLine -notmatch '--resume=([0-9a-f]{8}-[0-9a-f-]{27})') { continue }
      $id = $Matches[1]; $busy = $false
      try {
        $cpu = [Diagnostics.Process]::GetProcessById([int]$c.ProcessId).TotalProcessorTime.TotalSeconds
        $prev = $script:Cpu2[[int]$c.ProcessId]; $script:Cpu2[[int]$c.ProcessId] = $cpu
        $busy = ($null -ne $prev -and ($cpu - $prev) -gt 0.4)
      } catch { }
      if (-not $by.ContainsKey($id)) { $by[$id] = @() }
      $by[$id] += [pscustomobject]@{ inst = $inst.name; busy = $busy }
    }
  }
  foreach ($id in $by.Keys) {
    $uses = @($by[$id]); $names = @($uses | ForEach-Object inst | Sort-Object -Unique)
    if ($names.Count -lt 2 -or -not (@($uses | Where-Object busy).Count)) { continue }
    $w = $script:Warned[$id]; if ($w -and ((Get-Date) - $w).TotalMinutes -lt 30) { continue }
    $script:Warned[$id] = Get-Date
    Show-Toast 'Claude Multi: same session open in two windows' ("'{0}' is live in {1}. Sending in both interleaves one transcript with two separate contexts - keep it active in one window only." -f (Get-SessionTitle $id), ($names -join ' and '))
  }
}

# ---------------------------------------------------------------- 3P anti-risk auto-sync (never touches official)
$script:TweakccConfigDir3p = 'C:\Users\FonT\.tweakcc-desktop'
$script:TweakccDist3p      = 'C:\Automation\claude-code-mod-local\claude-code-mod\tweakcc\dist\index.mjs'
$script:PromptsLocalDir    = 'C:\Automation\claude-code-mod-local\prompts-local'
$script:StagedDir3p        = 'C:\Automation\claude-code-mod-local\staged'
$script:TweakccVerPrefix   = 'C:\Users\FonT\.tweakcc-3p-'

function Get-AntiRiskEngineSig {
  if (-not (Test-Path -LiteralPath $script:TweakccDist3p)) { return '' }
  $distSha = (Get-FileHash -LiteralPath $script:TweakccDist3p -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 12)
  $pCount = if (Test-Path -LiteralPath $script:PromptsLocalDir) { @(Get-ChildItem -LiteralPath $script:PromptsLocalDir -Filter '*.md' -File).Count } else { 0 }
  $introSha = ''
  $introFile = Join-Path $script:PromptsLocalDir 'system-prompt-agent-intro-collaborative-goals.md'
  if (Test-Path -LiteralPath $introFile) {
    $introSha = (Get-FileHash -LiteralPath $introFile -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 8)
  }
  return "${distSha}-${pCount}-${introSha}"
}

function Sync-3pAntiRisk($i) {
  if (-not $i -or $i.kind -eq 'official') { return $false }
  $data = Get-DataDir $i
  if (-not $data -or -not (Test-Path -LiteralPath $data)) { return $false }
  $changed = $false

  # 0. Keep official-only MCP servers (e.g. nowledge-mem) out of 3P claude_desktop_config.json
  $deskCfg = Join-Path $data 'claude_desktop_config.json'
  if (Test-Path -LiteralPath $deskCfg) {
    $dd = try { Read-CfgDict $deskCfg } catch { $null }
    if ($dd -and $dd.ContainsKey('mcpServers') -and $dd['mcpServers']) {
      $filteredMcp = Copy-FilteredMcpServers $dd['mcpServers'] $false
      $origCount = if ($dd['mcpServers'] -is [Collections.IDictionary]) { $dd['mcpServers'].Count } else { @($dd['mcpServers'].PSObject.Properties).Count }
      if ($filteredMcp.Count -ne $origCount) {
        $dd['mcpServers'] = Unwrap-PsObj $filteredMcp
        Write-Utf8Atomic $deskCfg ((New-Js).Serialize($dd))
        $changed = $true
      }
    }
  }

  # 1. Remove any custom agents dir under 3P userData so 4x custom-agent quota never triggers
  foreach ($agSub in @('.claude\agents', '.agents\agents')) {
    $agPath = Join-Path $data $agSub
    if (Test-Path -LiteralPath $agPath) {
      try { Remove-Item -LiteralPath $agPath -Recurse -Force -ErrorAction Stop; $changed = $true } catch { }
    }
  }

  # 2. Inject verified anti-risk env flags into configLibrary/*.json (preserving existing tokens/URLs)
  $cfgLib = Join-Path $data 'configLibrary'
  if (Test-Path -LiteralPath $cfgLib) {
    $baseEnv = [ordered]@{
      DISABLE_TELEMETRY                                  = '1'
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC           = '1'
      DISABLE_AUTOUPDATER                                = '1'
      CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY                = '1'
      CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL = '1'
      DISABLE_ERROR_REPORTING                            = '1'
      DISABLE_BUG_COMMAND                                = '1'
      DISABLE_FEEDBACK_COMMAND                           = '1'
      CLAUDE_CODE_SUPPRESS_SESSION_ATTRIBUTION           = '1'
      CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS               = '1'
    }
    foreach ($pf in @(Get-ChildItem -LiteralPath $cfgLib -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      if ($pf.Name -eq '_meta.json' -or $pf.Name -like '*.bak*') { continue }
      $d = try { Get-Content -LiteralPath $pf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
      if (-not $d) { continue }
      $dirty = $false
      if (-not $d.PSObject.Properties['env'] -or $null -eq $d.env) {
        $d | Add-Member -MemberType NoteProperty -Name 'env' -Value ([pscustomobject]@{}) -Force
        $dirty = $true
      }
      foreach ($kv in $baseEnv.GetEnumerator()) {
        $curVal = if ($d.env.PSObject.Properties[$kv.Key]) { [string]$d.env.($kv.Key) } else { $null }
        if ($curVal -ne $kv.Value) {
          $d.env | Add-Member -MemberType NoteProperty -Name $kv.Key -Value $kv.Value -Force
          $dirty = $true
        }
      }
      $gwUrl = if ($d.PSObject.Properties['inferenceGatewayBaseUrl']) { [string]$d.inferenceGatewayBaseUrl } else { '' }
      if ($gwUrl -match ':(8057|8060|8045)\b') {
        $curAttr = if ($d.env.PSObject.Properties['CLAUDE_CODE_ATTRIBUTION_HEADER']) { [string]$d.env.CLAUDE_CODE_ATTRIBUTION_HEADER } else { $null }
        if ($curAttr -ne '0') {
          $d.env | Add-Member -MemberType NoteProperty -Name 'CLAUDE_CODE_ATTRIBUTION_HEADER' -Value '0' -Force
          $dirty = $true
        }
      }
      if ($dirty) {
        Write-Utf8Atomic $pf.FullName ($d | ConvertTo-Json -Depth 20)
        $changed = $true
      }
    }
  }

  # 3. Disable ccRemoteControlDefaultEnabled in 3P config.json (never official)
  $cfgJson = Join-Path $data 'config.json'
  if (Test-Path -LiteralPath $cfgJson) {
    $cd = try { Get-Content -LiteralPath $cfgJson -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
    if ($cd -and $cd.PSObject.Properties['preferences'] -and $cd.preferences) {
      $prefs = $cd.preferences; $pDirty = $false
      foreach ($rk in @('ccRemoteControlDefaultEnabled', 'remoteControlStayReachable')) {
        if ($prefs.PSObject.Properties[$rk] -and $prefs.$rk -eq $true) { $prefs.$rk = $false; $pDirty = $true }
      }
      if ($pDirty) { Write-Utf8Atomic $cfgJson ($cd | ConvertTo-Json -Depth 20); $changed = $true }
    }
  }

  # 4. Keep ANY 3P claude-code binary version patched across Desktop updates (engine-sig + sha aware)
  $ccRoot = Join-Path $data 'claude-code'
  if ((Test-Path -LiteralPath $ccRoot) -and (Test-Path -LiteralPath $script:TweakccDist3p) -and (Test-Path -LiteralPath $script:TweakccConfigDir3p)) {
    $engineSig = Get-AntiRiskEngineSig
    if (-not (Test-Path -LiteralPath $script:StagedDir3p)) { New-Item -ItemType Directory -Force -Path $script:StagedDir3p | Out-Null }
    foreach ($exeItem in @(Get-ChildItem -LiteralPath $ccRoot -Filter 'claude.exe' -Recurse -File -ErrorAction SilentlyContinue)) {
      $exePath = $exeItem.FullName
      $verDir  = Split-Path $exePath -Parent
      $mark    = Join-Path $verDir '.tweakcc-applied'
      $curSha  = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash.ToLowerInvariant()
      $wantSig = if ($engineSig) { "${curSha}|${engineSig}" } else { $curSha }
      $curMark = if (Test-Path -LiteralPath $mark) { (Get-Content -LiteralPath $mark -Raw -ErrorAction SilentlyContinue).Trim() } else { '' }
      if ($curMark -eq $wantSig -or ($curMark -eq $curSha -and -not $engineSig)) { continue }

      $origBak = $exePath + '.orig'
      if (-not (Test-Path -LiteralPath $origBak)) { try { Copy-Item -LiteralPath $exePath -Destination $origBak -ErrorAction Stop } catch { } }
      $verTag = if ($exePath -match '\\(2\.1\.\d+)\\') { $Matches[1] } else { 'other' }
      $verCfg = "$($script:TweakccVerPrefix)$verTag"
      if (-not (Test-Path -LiteralPath $verCfg)) { New-Item -ItemType Directory -Force -Path $verCfg | Out-Null }
      Copy-Item -LiteralPath (Join-Path $script:TweakccConfigDir3p 'config.json') -Destination (Join-Path $verCfg 'config.json') -Force
      $dstPrompts = Join-Path $verCfg 'system-prompts'
      if (Test-Path -LiteralPath $script:PromptsLocalDir) {
        if (Test-Path -LiteralPath $dstPrompts) { Remove-Item -LiteralPath $dstPrompts -Recurse -Force -ErrorAction SilentlyContinue }
        Copy-Item -LiteralPath $script:PromptsLocalDir -Destination $dstPrompts -Recurse -Force
      }
      $dstCache = Join-Path $verCfg 'prompt-data-cache'
      $srcCache = Join-Path $script:TweakccConfigDir3p 'prompt-data-cache'
      if (Test-Path -LiteralPath $srcCache) {
        if (-not (Test-Path -LiteralPath $dstCache)) { New-Item -ItemType Directory -Force -Path $dstCache | Out-Null }
        foreach ($cf in @(Get-ChildItem -LiteralPath $srcCache -Filter 'prompts-*.json' -File -ErrorAction SilentlyContinue)) {
          $dstCf = Join-Path $dstCache $cf.Name
          if (-not (Test-Path -LiteralPath $dstCf)) { Copy-Item -LiteralPath $cf.FullName -Destination $dstCf -Force }
        }
      }
      # Ensure tweakcc native-binary.backup matches this version's pristine .orig so re-patches are idempotent
      $tweakBak = Join-Path $verCfg 'native-binary.backup'
      if (Test-Path -LiteralPath $origBak) { Copy-Item -LiteralPath $origBak -Destination $tweakBak -Force }

      $stagedVerExe = Join-Path $script:StagedDir3p "claude-${verTag}-3p.exe"
      $stagedMark   = $stagedVerExe + '.sig'
      $stagedSigOk  = (Test-Path -LiteralPath $stagedVerExe) -and (Test-Path -LiteralPath $stagedMark) -and ((Get-Content -LiteralPath $stagedMark -Raw -ErrorAction SilentlyContinue).Trim() -eq "${verTag}|${engineSig}")

      if (-not $stagedSigOk) {
        $workExe = Join-Path $script:StagedDir3p "claude-${verTag}-work.exe"
        $srcForWork = if (Test-Path -LiteralPath $origBak) { $origBak } else { $exePath }
        Copy-Item -LiteralPath $srcForWork -Destination $workExe -Force
        $psi = New-Object Diagnostics.ProcessStartInfo
        $nodeExe = 'C:\Program Files\nodejs\node.exe'
        if (-not (Test-Path -LiteralPath $nodeExe)) { $nodeExe = 'node.exe' }
        $psi.FileName = $nodeExe
        $psi.Arguments = "`"$($script:TweakccDist3p)`" --apply -y"
        $psi.EnvironmentVariables['TWEAKCC_CONFIG_DIR'] = $verCfg
        $psi.EnvironmentVariables['TWEAKCC_CC_INSTALLATION_PATH'] = $workExe
        $psi.EnvironmentVariables['TWEAKCC_NO_NETWORK'] = '1'
        $psi.EnvironmentVariables['HTTPS_PROXY'] = 'http://127.0.0.1:7890'
        $psi.EnvironmentVariables['HTTP_PROXY']  = 'http://127.0.0.1:7890'
        $psi.EnvironmentVariables['ALL_PROXY']   = 'http://127.0.0.1:7890'
        $psi.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardError = $true; $psi.RedirectStandardOutput = $true
        $proc = [Diagnostics.Process]::Start($psi)
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit(600000)
        if ($exited -and $proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $workExe)) {
          Move-Item -LiteralPath $workExe -Destination $stagedVerExe -Force
          Write-Utf8 $stagedMark "${verTag}|${engineSig}"
          $stagedSigOk = $true
        } else {
          if (-not $exited) { try { $proc.Kill() } catch { } }
          Remove-Item -LiteralPath $workExe -Force -ErrorAction SilentlyContinue
          $errMsg = try { $stderrTask.Result } catch { '' }
          if (-not $errMsg) { $errMsg = try { $stdoutTask.Result } catch { '' } }
          $errTail = if ($errMsg) { ($errMsg -split "`r?`n" | Select-Object -Last 3) -join ' | ' } else { "exit=$($proc.ExitCode)" }
          throw "tweakcc apply failed for ${verTag}: $errTail"
        }
      }

      if ($stagedSigOk -and (Test-Path -LiteralPath $stagedVerExe)) {
        $stagedSha = (Get-FileHash -LiteralPath $stagedVerExe -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($curSha -ne $stagedSha) {
          try {
            $tmp = $exePath + '.swap.tmp'
            Copy-Item -LiteralPath $stagedVerExe -Destination $tmp -Force -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $exePath -Force -ErrorAction Stop
            Write-Utf8 $mark "${stagedSha}|${engineSig}"
            $changed = $true
          } catch {
            # Binary locked by an active 3P session; staged binary stays ready for instant swap once closed
          }
        } else {
          Write-Utf8 $mark "${curSha}|${engineSig}"
        }
      }
    }
  }
  $changed
}

