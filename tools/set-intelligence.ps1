#!/usr/bin/env pwsh
<#
.SYNOPSIS
  查看/调整 ChatGPT 网页版的思考强度（可选模型），只改设置、不发消息、不耗对话额度。
.DESCRIPTION
  同一个页面上，**账号套餐不同看到的控件不同**（不是页面改版）。脚本按**实际探测结果**走：

  A. 开关型（免费账号）——composer 里一个「思考 / Thinking」按钮，状态在 `aria-pressed`
     （true=开）。没有模型选择器，模型由套餐决定。后端可用模型可用 `/backend-api/models`
     只读列出（-List 会一并显示）。

  B. 菜单型（付费账号）——composer 里「模型+思考强度」合并菜单：
     模型是 `role="menuitemradio"`，强度是 `role="slider"`（0=即时 1=中 2=高 3=极高 4=Pro）。
     该菜单是 Radix UI，合成 click 被拦，打开/选择必须走 CDP 可信事件。

  未登录时两种都没有（匿名会话不能选模型/强度）。

  注意：`ask-gpt.ps1` 在开关型页面上**默认把思考打开**（`-NoThinking` 关闭）；
  本脚本是手动调整用的，不会自动改任何东西。
.PARAMETER Thinking
  开关型：开/关（也接受 on/off/true/false/1/0）。
  菜单型：档位名（即时/中/高/极高/Pro）或数字 0-4。
  留空 = 不改。
.PARAMETER Model
  模型名（部分匹配，如 "5.6"、"Sol"）。仅在菜单型页面可用；留空 = 不改。
.PARAMETER WbSession
  webbridge session 名（默认 cc-probe）。会复用该 session 里已有的 ChatGPT 标签。
.PARAMETER ChatSession
  讨论 slug（ask-gpt.ps1 -Session 的值）。把设置改在**那条讨论的标签页**上，
  而不是另开一个根页面。
.PARAMETER ConvUrl
  直接指定会话链接（优先级高于 -ChatSession）。
.PARAMETER List
  只读：显示控件形态、当前状态、后端可用模型。不改任何设置。
.PARAMETER Json
  与 -List 搭配，输出 JSON（给 agent 解析用）。
.PARAMETER Daemon
  webbridge daemon 地址，留空自动探测。
.EXAMPLE
  pwsh -File set-intelligence.ps1                        # 只读显示当前
  pwsh -File set-intelligence.ps1 -List                  # 控件形态 + 当前状态 + 可用模型
  pwsh -File set-intelligence.ps1 -List -Json            # 同上，JSON
  pwsh -File set-intelligence.ps1 -Thinking 开           # 开关型：打开思考
  pwsh -File set-intelligence.ps1 -Thinking 极高         # 菜单型：切到极高
  pwsh -File set-intelligence.ps1 -ChatSession rigol-perf -Thinking 中
.EXITCODES
  0 成功（含只读显示 / -List）
  3 daemon 不可用
  5 页面/控件未就绪
  6 未登录（匿名会话没有这些控件）
  7 目标档位/模型不存在，或该页面不支持这个参数
  13 参数错误（-ChatSession 找不到对应讨论）
#>
param(
  [string]$Thinking = "",
  [string]$Model = "",
  [string]$WbSession = "cc-probe",
  [string]$ChatSession = "",
  [string]$ConvUrl = "",
  [switch]$List,
  [switch]$Json,
  [string]$Daemon = ""
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)
. "$PSScriptRoot\..\scripts\lib\common.ps1"
. "$PSScriptRoot\..\scripts\lib\wb.ps1"
. "$PSScriptRoot\..\scripts\lib\chatgpt-anchor.ps1"

$STATE_DIR = if ($env:CHATGPT_DISCUSS_STATE) { $env:CHATGPT_DISCUSS_STATE } else { Join-Path $env:LOCALAPPDATA "chatgpt-discuss\state" }

# 菜单型页面的强度档位（实测，剥离模型前缀）
$THINKING_LEVELS = [ordered]@{ '即时'=0; '中'=1; '高'=2; '极高'=3; 'Pro'=4 }
$LEVEL_NAMES = @($THINKING_LEVELS.Keys)

function Fail { param([int]$Code, [string]$Message) [Console]::Error.WriteLine("ERROR[$Code] $Message"); exit $Code }

function CDP-Click([double]$X, [double]$Y) {
  foreach ($t in @('mousePressed','mouseReleased')) {
    Invoke-WB "cdp" @{ method='Input.dispatchMouseEvent'; params=@{ type=$t; x=$X; y=$Y; button='left'; clickCount=1 } } $WbSession | Out-Null
  }
}
function CDP-Key([string]$Key, [string]$Code, [int]$Vk) {
  foreach ($t in @('keyDown','keyUp')) {
    Invoke-WB "cdp" @{ method='Input.dispatchKeyEvent'; params=@{ key=$Key; code=$Code; windowsVirtualKeyCode=$Vk; nativeVirtualKeyCode=$Vk; type=$t } } $WbSession | Out-Null
  }
}

function Get-LoggedIn {
  $js = '(async()=>{try{const r=await fetch("/api/auth/session",{credentials:"include"});const j=await r.json();return (j&&j.user&&j.user.id)?"in":"out"}catch(e){return "unknown"}})()'
  try { $v = Eval-JS $js $WbSession; if ($v) { return [string]$v } } catch {}
  return 'unknown'
}

function Resolve-ChatSessionUrl {
  param([string]$Slug)
  if ($Slug -notmatch '^[A-Za-z0-9._-]+$') { Fail 13 "-ChatSession 只允许字母/数字/._-（当前: $Slug）" }
  $p = Join-Path $STATE_DIR "$Slug.json"
  $raw = Read-Text $p
  if (-not $raw) { Fail 13 "找不到讨论 '$Slug' 的 state（$p）。先跑一次 ask-gpt.ps1 -Session $Slug，或改用 -ConvUrl。" }
  $st = $null
  try { $st = $raw | ConvertFrom-Json } catch { Fail 13 "讨论 '$Slug' 的 state 解析失败: $p" }
  $u = Get-CanonicalConvUrl ([string]$st.convUrl)
  if (-not $u) { Fail 13 "讨论 '$Slug' 的 state 里没有有效会话链接（可能还没发过问）。改用 -ConvUrl。" }
  return $u
}

function Ensure-LoggedInTab {
  $want = ""
  if ($ConvUrl) {
    $want = Get-CanonicalConvUrl $ConvUrl
    if (-not $want) { Fail 13 "-ConvUrl 不是合法的 chatgpt.com/c|uc/<id> 链接: $ConvUrl" }
  } elseif ($ChatSession) {
    $want = Resolve-ChatSessionUrl $ChatSession
  }

  $tabs = @()
  try { $r = Invoke-WB "list_tabs" @{} $WbSession; if ($r -and $r.tabs) { $tabs = @($r.tabs | Where-Object { $_.url -like "*chatgpt.com/*" }) } } catch {}

  if ($want) {
    $hit = @($tabs | Where-Object { (Get-CanonicalConvUrl $_.url) -eq $want }) | Select-Object -First 1
    if ($hit) {
      try { Invoke-WB "find_tab" @{ url = $hit.url } $WbSession | Out-Null } catch {}
    } else {
      Invoke-WB "navigate" @{ url = $want; newTab = $true; group_title = "模型与思考强度调整" } $WbSession | Out-Null
      Start-Sleep -Seconds 4
    }
  } elseif ($tabs.Count -gt 0) {
    try { Invoke-WB "find_tab" @{ url = $tabs[0].url } $WbSession | Out-Null } catch {}
  } else {
    Invoke-WB "navigate" @{ url = "https://chatgpt.com/"; newTab = $true; group_title = "模型与思考强度调整" } $WbSession | Out-Null
    Start-Sleep -Seconds 5
  }

  $login = Get-LoggedIn
  if ($login -eq 'out') { Fail 6 "当前是匿名会话（未登录）——思考强度/模型选择只在登录态可用。请先在 Edge 登录 ChatGPT。" }
  if ($login -ne 'in') { Fail 5 "登录态探测失败（unknown）——页面可能没加载完" }
}

# 探测控件形态：'toggle'（免费账号：思考 开/关）/ 'picker'（付费账号：模型+档位菜单）/ ''（都没有）
function Get-IntelligenceKind {
  $js = @'
(()=>{
  const form=document.querySelector('form');
  if(!form) return '';
  const t=[...form.querySelectorAll('button')].find(b=>/^(思考|Thinking)$/i.test((b.textContent||'').trim()));
  if(t) return 'toggle';
  const p=[...form.querySelectorAll('button[aria-haspopup="menu"]')].find(x=>x.getAttribute('data-testid')!=='composer-plus-btn');
  if(p) return 'picker';
  return '';
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return [string]$v } } catch {}
  return ''
}

# 开关型：读 on/off + 按钮坐标（readonly，零副作用）
function Get-ToggleState {
  $js = @'
(()=>{
  const form=document.querySelector('form');
  if(!form) return '';
  const b=[...form.querySelectorAll('button')].find(x=>/^(思考|Thinking)$/i.test((x.textContent||'').trim()));
  if(!b) return '';
  const r=b.getBoundingClientRect();
  return JSON.stringify({
    on: b.getAttribute('aria-pressed')==='true',
    label: (b.textContent||'').trim(),
    x: Math.round(r.x+r.width/2), y: Math.round(r.y+r.height/2)
  });
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return ($v | ConvertFrom-Json) } } catch {}
  return $null
}

# 菜单型（付费账号）：打开菜单后的按钮坐标
function Get-PickerBtnPoint {
  $js = @'
(()=>{
  const form=document.querySelector('form.group')||document.querySelector('form');
  if(!form) return '';
  const b=[...form.querySelectorAll('button[aria-haspopup="menu"]')].find(x=>x.getAttribute('data-testid')!=='composer-plus-btn');
  if(!b) return '';
  const r=b.getBoundingClientRect();
  return JSON.stringify({x:Math.round(r.x+r.width/2), y:Math.round(r.y+r.height/2), text:(b.textContent||'').trim()});
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return ($v | ConvertFrom-Json) } } catch {}
  return $null
}
function Read-PickerState {
  $js = @'
(()=>{
  const vis=e=>{try{const r=e.getBoundingClientRect();return r.width>0&&r.height>0}catch(_){return false}};
  const radios=[...document.querySelectorAll('[role="menuitemradio"]')].filter(vis);
  const model = (radios.find(r=>r.getAttribute('aria-checked')==='true')||{}).textContent||'';
  const s=[...document.querySelectorAll('[role="slider"]')].filter(vis)[0];
  return JSON.stringify({ model: model.trim(), thinking: s ? s.getAttribute('aria-valuenow') : null });
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return ($v | ConvertFrom-Json) } } catch {}
  return $null
}
function Read-PickerOptions {
  $js = @'
(()=>{
  const vis=e=>{try{const r=e.getBoundingClientRect();return r.width>0&&r.height>0}catch(_){return false}};
  const radios=[...document.querySelectorAll('[role="menuitemradio"]')].filter(vis);
  const models=radios.map(r=>({label:(r.textContent||'').trim(), checked:r.getAttribute('aria-checked')==='true'}));
  const s=[...document.querySelectorAll('[role="slider"]')].filter(vis)[0];
  const slider = s ? {min:s.getAttribute('aria-valuemin'), max:s.getAttribute('aria-valuemax'), now:s.getAttribute('aria-valuenow')} : null;
  return JSON.stringify({models:models, slider:slider});
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return ($v | ConvertFrom-Json) } } catch {}
  return $null
}
function Close-PickerMenu {
  try { Eval-JS '(()=>{const a=document.activeElement;if(a)a.dispatchEvent(new KeyboardEvent("keydown",{key:"Escape",bubbles:true}));return "ok"})()' $WbSession | Out-Null } catch {}
}
function Get-LevelName {
  param($Val)
  if ($null -eq $Val -or "$Val" -eq '') { return '?' }
  $i = 0
  if (-not [int]::TryParse([string]$Val, [ref]$i)) { return '?' }
  if ($i -lt 0 -or $i -ge $LEVEL_NAMES.Count) { return '?' }
  return $LEVEL_NAMES[$i]
}
# 后端可用模型（只读 HTTP，不点 UI；免费版没有选择器但模型清单仍可查）
function Get-BackendModels {
  $js = @'
(async()=>{
  try{
    const r = await fetch('/backend-api/models', {credentials:'include'});
    if(!r.ok) return JSON.stringify({error:'HTTP '+r.status});
    const j = await r.json();
    return JSON.stringify({
      defaultSlug: j.default_model_slug || null,
      models: (j.models||[]).map(m=>({slug:m.slug, title:m.title}))
    });
  }catch(e){ return JSON.stringify({error:e.message}) }
})()
'@
  try { $v = Eval-JS $js $WbSession; if ($v) { return ($v | ConvertFrom-Json) } } catch {}
  return $null
}

# ---------- 主流程 ----------
if (-not $Daemon) { $Daemon = Resolve-DaemonAddr }
$ds = Get-DaemonStatus -Base $Daemon -Attempts 6
if (-not $ds) { Fail 3 (Get-DaemonDiag -Base $Daemon) }

Ensure-LoggedInTab

$kind = Get-IntelligenceKind
if (-not $kind) { Fail 5 "composer 里既没有「思考」开关，也没有模型/强度菜单——页面结构可能变了，或页面没加载完" }

# ============ 开关型（免费账号：只有 思考 开/关） ============
if ($kind -eq 'toggle') {
  $st = Get-ToggleState
  if (-not $st) { Fail 5 "找到「思考」按钮但读不到状态（页面可能还在渲染）" }
  $backend = Get-BackendModels

  if ($Model) {
    Fail 7 "当前页面（免费版开关型 UI）没有模型选择器——模型由账号套餐决定，无法在此切换。可用模型清单见 -List。"
  }

  # 只读模式
  if ($List) {
    if ($Json) {
      [pscustomobject]@{
        kind    = 'toggle'
        label   = $st.label
        on      = $st.on
        models  = $(if ($backend) { @($backend.models) } else { @() })
        defaultModel = $(if ($backend) { $backend.defaultSlug } else { $null })
        modelsError = $(if ($backend) { $backend.error } else { 'unavailable' })
        note    = '开关型 UI：只有思考 开/关，没有强度档位与模型选择器'
      } | ConvertTo-Json -Depth 6
    } else {
      Write-Output "控件形态: 开关型（思考 on/off）"
      Write-Output ("当前状态: {0}  (按钮文本: {1})" -f $(if ($st.on) { '开' } else { '关' }), $st.label)
      Write-Output ""
      if ($backend -and $backend.models) {
        Write-Output ("后端可用模型（默认: {0}）:" -f $backend.defaultSlug)
        foreach ($m in $backend.models) { Write-Output ("  {0,-16} {1}" -f $m.slug, $m.title) }
        Write-Output ""
        Write-Output "注意：该页面没有模型选择器，以上只是账号可用的模型清单，不能在此切换。"
      } else {
        Write-Output "后端模型清单读取失败（不影响开关操作）。"
      }
    }
    exit 0
  }

  if ($Thinking -eq "") {
    Write-Output ("当前: 思考={0}（按钮文本: {1}）" -f $(if ($st.on) { '开' } else { '关' }), $st.label)
    Write-Output "未做改动（只读显示）。要切换：-Thinking 开 / -Thinking 关"
    exit 0
  }

  $want = $null
  switch -Regex ($Thinking.Trim()) {
    '^(开|on|true|1|是)$'   { $want = $true;  break }
    '^(关|off|false|0|否)$' { $want = $false; break }
    '^(即时|中|高|极高|Pro|[0-4])$' {
      Fail 7 "当前页面是开关型 UI（只有 思考 开/关），没有「$Thinking」这个强度档位。请用 -Thinking 开 或 -Thinking 关。"
    }
    default { Fail 7 "未知取值 '$Thinking'。开关型页面只接受：开 / 关（或 on/off/true/false/1/0）" }
  }

  if ($st.on -eq $want) {
    Write-Output ("思考已是{0}，无需调整。" -f $(if ($want) { '开' } else { '关' }))
    exit 0
  }

  CDP-Click $st.x $st.y
  Start-Sleep -Milliseconds 900
  $after = Get-ToggleState
  if (-not $after) { Fail 5 "点击后读不到「思考」状态" }
  if ($after.on -ne $want) { Fail 5 ("切换未生效：期望 {0}，实际 {1}。页面可能改版或按钮被遮挡。" -f $(if ($want) { '开' } else { '关' }), $(if ($after.on) { '开' } else { '关' })) }
  Write-Output ("已调整: 思考={0}" -f $(if ($after.on) { '开' } else { '关' }))
  exit 0
}

# ============ 菜单型（付费账号：模型 + 强度档位） ============
$pt = Get-PickerBtnPoint
if (-not $pt) { Fail 5 "找到菜单按钮但读不到坐标（页面可能还在渲染）" }
CDP-Click $pt.x $pt.y
Start-Sleep -Seconds 2

if ($List) {
  $opts = Read-PickerOptions
  Close-PickerMenu
  if (-not $opts) { Fail 5 "菜单没打开或读不到选项" }
  $backend = Get-BackendModels
  $levels = @()
  foreach ($k in $LEVEL_NAMES) { $levels += @{ name = $k; value = $THINKING_LEVELS[$k] } }
  if ($Json) {
    [pscustomobject]@{
      kind            = 'picker'
      composerLabel   = $pt.text
      models          = @($opts.models)
      thinkingLevels  = $levels
      slider          = $opts.slider
      currentThinking = $(if ($opts.slider) { Get-LevelName $opts.slider.now } else { $null })
      backendModels   = $(if ($backend) { @($backend.models) } else { @() })
    } | ConvertTo-Json -Depth 6
  } else {
    Write-Output "控件形态: 菜单型（模型 + 强度滑块）"
    Write-Output ("composer 按钮: " + $pt.text)
    Write-Output ""
    Write-Output "可选模型（* = 当前）:"
    foreach ($m in $opts.models) {
      $mark = if ($m.checked) { '*' } else { ' ' }
      Write-Output ("  {0} {1}" -f $mark, $m.label)
    }
    Write-Output ""
    Write-Output "思考强度（滑块）:"
    $nowV = if ($opts.slider) { [string]$opts.slider.now } else { '' }
    foreach ($k in $LEVEL_NAMES) {
      $v = [string]$THINKING_LEVELS[$k]
      $mark = if ($v -eq $nowV) { '*' } else { ' ' }
      Write-Output ("  {0} {1} = {2}" -f $mark, $v, $k)
    }
    if ($opts.slider) { Write-Output ("  (slider min={0} max={1} now={2})" -f $opts.slider.min, $opts.slider.max, $opts.slider.now) }
  }
  exit 0
}

$cur = Read-PickerState
if (-not $cur) { Fail 5 "菜单没打开或读不到状态" }
Write-Output ("当前: 模型={0} | 思考强度={1}({2})" -f $cur.model, $cur.thinking, (Get-LevelName $cur.thinking))

$changed = $false

if ($Thinking -ne "") {
  if ($Thinking -match '^(开|关|on|off|true|false)$') {
    Close-PickerMenu
    Fail 7 "当前页面是菜单型 UI（有具体强度档位），不接受 '$Thinking'。请用档位名：$($LEVEL_NAMES -join ' / ')（或 0-4）。"
  }
  $target = $null
  if ($Thinking -match '^\d$') { $target = [int]$Thinking }
  elseif ($THINKING_LEVELS.Contains($Thinking)) { $target = $THINKING_LEVELS[$Thinking] }
  else { Fail 7 "未知思考强度 '$Thinking'。可选：$($LEVEL_NAMES -join ' / ')（或 0-4）" }
  if ($target -lt 0 -or $target -gt 4) { Fail 7 "思考强度档位超界（0-4）: $target" }
  if ($cur.thinking -ne $null -and [int]$cur.thinking -ne $target) {
    $fjs = '(()=>{const s=[...document.querySelectorAll("[role=\"slider\"]")].filter(e=>{try{const r=e.getBoundingClientRect();return r.width>0&&r.height>0}catch(_){return false}})[0]; if(!s) return "no"; s.focus(); return "ok"})()'
    try { Eval-JS $fjs $WbSession | Out-Null } catch {}
    $nowV = [int]$cur.thinking
    while ($nowV -lt $target) { CDP-Key 'ArrowRight' 'ArrowRight' 39; $nowV++; Start-Sleep -Milliseconds 350 }
    while ($nowV -gt $target) { CDP-Key 'ArrowLeft' 'ArrowLeft' 37; $nowV--; Start-Sleep -Milliseconds 350 }
    $changed = $true
    Write-Output "思考强度 → $target ($($LEVEL_NAMES[$target]))"
  } else { Write-Output "思考强度已是目标档，无需调整" }
}

if ($Model -ne "") {
  if ($cur.model -notlike "*$Model*") {
    $xy = @"
(()=>{
  const vis=e=>{try{const r=e.getBoundingClientRect();return r.width>0&&r.height>0}catch(_){return false}};
  const items=[...document.querySelectorAll('[role="menuitemradio"]')].filter(vis);
  const t=items.find(i=>(i.textContent||'').includes('$Model'));
  if(!t) return '';
  const r=t.getBoundingClientRect();
  return JSON.stringify({x:Math.round(r.x+r.width/2), y:Math.round(r.y+r.height/2)});
})()
"@
    $pt2 = $null
    try { $v = Eval-JS $xy $WbSession; if ($v) { $pt2 = ($v | ConvertFrom-Json) } } catch {}
    if (-not $pt2) { Fail 7 "模型选项里找不到含 '$Model' 的项（先跑 -List 看可选模型）" }
    CDP-Click $pt2.x $pt2.y
    Start-Sleep -Seconds 1
    $changed = $true
    Write-Output "模型 → $Model"
  } else { Write-Output "模型已是目标，无需调整" }
}

Start-Sleep -Milliseconds 600
$final = Read-PickerState
Close-PickerMenu

Write-Output ""
Write-Output ("结果: 模型={0} | 思考强度={1}({2})" -f $(if ($final) { $final.model } else { '?' }), $(if ($final) { $final.thinking } else { '?' }), (Get-LevelName $(if ($final) { $final.thinking } else { $null })))
if ($changed) { Write-Output "已调整。" } else { Write-Output "未做改动（只读显示）。" }
exit 0
