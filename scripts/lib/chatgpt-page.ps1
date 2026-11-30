# chatgpt-discuss 共享库：ChatGPT 页面 DOM 事实层
# （登录态探测、会话标签发现、Edge 激活、对话框/发送键定位、DOM 兜底读答案）。
# 依赖：lib/wb.ps1（Eval-JS / Invoke-WB）。
# 防重复加载的依赖声明（让本文件可被单独 dot-source / lint）：
if (-not (Get-Command Eval-JS -ErrorAction SilentlyContinue)) { . "$PSScriptRoot\wb.ps1" }
# 全部无自有状态（只经 Eval-JS 读写页面 DOM）；dot-source 后与调用方共享 $script: 作用域。

function Get-LoginState {
  # 探测当前 ChatGPT 页面的登录态：/api/auth/session 带 user.id 即已登录。
  # 它只用于"开场判断与告知"，**不**决定恢复策略——恢复策略以锚点的会话种类
  # （/c/ 登录会话 vs /uc/ 匿名会话）为准，那是事实，而登录态可能中途变化。
  param([string]$S)
  $js = @'
(async()=>{
  try{
    const r = await fetch('/api/auth/session', {credentials:'include'});
    if(!r.ok) return 'unknown';
    const j = await r.json();
    return (j && j.user && j.user.id) ? 'in' : 'out';
  }catch(e){ return 'unknown' }
})()
'@
  try { $v = Eval-JS $js $S; if ($v) { return [string]$v } } catch {}
  return 'unknown'
}
function Get-SessionChatGptTabs {
  param([string]$S)
  try {
    $r = Invoke-WB "list_tabs" @{} $S
    if ($r -and $r.tabs) { return @($r.tabs | Where-Object { $_.url -like "*chatgpt.com/*" -or $_.url -like "*chat.openai.com/*" }) }
  } catch {}
  return @()
}
function Activate-EdgeWindow {
  # **默认不抢焦点**（2026-11-30 修正）。webbridge 走 CDP：evaluate / fill / click
  # 都是页面内操作，**不需要**窗口在前台。原来每次调用都抢焦点，用户在别的窗口打字时
  # 会被硬拉走——第一版用 AppActivate(进程名) 几乎不生效所以没暴露，换成 Win32 组合拳
  # 后才真的会抢。现在只在明确需要时（-BringToFront）才激活。
  #
  # 需要激活的唯一真实场景：-PauseBeforeSend 让用户手动粘贴图片——那时窗口得看得见。
  #
  # Edge 与 Edge Beta 进程名都是 msedge.exe（Beta 路径 ...\Edge Beta\...），
  # 只按进程名 AppActivate 会激活错窗口，所以：
  #   ① 先看前台窗口是不是 Chromium 且标题含 ChatGPT/GPT（说明我们已经在前台）
  #   ② 再按 "标题含 ChatGPT/GPT" 找主窗口，用 Win32 前台锁绕过组合拳激活
  #   ③ 都不行才退回 AppActivate（不带标题匹配，只作为最后兜底）
  param([switch]$Force)
  if (-not $Force) { return $false }
  if (-not ("Win32CgptAct" -as [type])) {
    try {
      Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Win32CgptAct {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
}
"@
    } catch {}
  }
  $chromium = @('msedge', 'chrome', 'brave', 'vivaldi')

  # ① 前台已经是 Chromium 且标题含 ChatGPT/GPT → 无需激活
  try {
    $fg = [Win32CgptAct]::GetForegroundWindow()
    if ($fg -ne [IntPtr]::Zero) {
      $fgPid = 0
      [void][Win32CgptAct]::GetWindowThreadProcessId($fg, [ref]$fgPid)
      if ($fgPid -ne 0) {
        $fp = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
        if ($fp -and ($chromium -contains $fp.ProcessName) -and $fp.MainWindowTitle -match 'ChatGPT|GPT') { return $true }
      }
    }
  } catch {}

  # ② 按标题找 ChatGPT/GPT 窗口（覆盖 Edge 与 Edge Beta）
  $target = $null
  foreach ($name in $chromium) {
    foreach ($p in (Get-Process $name -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle })) {
      if ($p.MainWindowTitle -match 'ChatGPT|GPT') { $target = $p; break }
    }
    if ($target) { break }
  }
  if ($target) {
    $h = $target.MainWindowHandle
    try {
      if ([Win32CgptAct]::IsIconic($h)) { [void][Win32CgptAct]::ShowWindow($h, 9); Start-Sleep -Milliseconds 400 }
      $fgPid = 0
      $fgWnd = [Win32CgptAct]::GetForegroundWindow()
      $fgTid = [Win32CgptAct]::GetWindowThreadProcessId($fgWnd, [ref]$fgPid)
      $curTid = [Win32CgptAct]::GetCurrentThreadId()
      if ($fgTid -ne 0 -and $fgTid -ne $curTid) { [void][Win32CgptAct]::AttachThreadInput($curTid, $fgTid, $true) }
      [void][Win32CgptAct]::BringWindowToTop($h)
      [void][Win32CgptAct]::SetForegroundWindow($h)
      if ($fgTid -ne 0 -and $fgTid -ne $curTid) { [void][Win32CgptAct]::AttachThreadInput($curTid, $fgTid, $false) }
      Start-Sleep -Milliseconds 350
      if ([Win32CgptAct]::GetForegroundWindow() -eq $h) { return $true }
    } catch {}
  }

  # ③ 最后兜底：按进程名 AppActivate（可能在 Edge/Beta 并存时激活错窗口）
  foreach ($name in $chromium) {
    try {
      $ws = New-Object -ComObject WScript.Shell
      if ($ws.AppActivate($name)) { Start-Sleep -Milliseconds 500; return $true }
    } catch {}
  }
  return $false
}
function Get-LastAnswerText {
  param([string]$S)
  try { return Eval-JS '(()=>{const els=document.querySelectorAll("[data-message-author-role=\"assistant\"]");const el=els[els.length-1];return el?el.innerText:""})()' $S }
  catch { return $null }
}
function Test-GenActive {
  # 页面是否仍在生成：定位"停止"按钮（生成中才存在）。返回 $true/$false；信号不可用返回 $null。
  # 2026-10-15 加：作为"整轮落档"的页面侧完成信号——多段交付时，先完成的段不落档的判据。
  # 不押单一选择器：新版无 data-testid 时按 aria-label（停止/stop）兜底，并做可见性检查。
  # 2026-10-26 真机实测（登录态、新版页面）：`button[data-testid="stop-button"]` 已不存在，
  # 停止键只有 aria-label="停止"；生成中稳定 $true、结束后 $false（双候选设计成立）。
  # **契约**：只有 [bool] 才算有效信号；Eval-JS 返回 $null/字符串/多值一律返回 $null。
  #   "探测失败" ≠ "生成已结束"——把前者当后者会直接落档前缀（静默写残缺）。
  param([string]$S)
  $js = @'
(()=>{
  const vis = e => { try { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 } catch(_) { return false } };
  const a = document.querySelector('button[data-testid="stop-button"]');
  if (a && vis(a)) return true;
  const b = [...document.querySelectorAll('button')].find(x => vis(x) && /停止|stop/i.test(x.getAttribute('aria-label') || ''));
  return !!b;
})()
'@
  try {
    $v = Eval-JS $js $S
    if ($v -is [bool]) { return $v }
    return $null
  } catch { return $null }
}
function Resolve-ComposerTarget {
  # 定位对话框并打标记 data-cc-composer，返回命中描述（空串 = 没找到）。
  # 不押单一选择器：composer 在登录/未登录、新旧版之间结构不同
  # （textarea#prompt-textarea ↔ ProseMirror contenteditable），写死一个必然脆。
  # 候选按"最具体 → 最通用"排序；全落空时退到"页面上最后一个可见可编辑元素"。
  param([string]$S)
  $js = @'
(()=>{
  const vis = e => { try { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 } catch(_) { return false } };
  document.querySelectorAll('[data-cc-composer]').forEach(e => e.removeAttribute('data-cc-composer'));
  const ok = e => e && vis(e) && !e.disabled && !e.readOnly;
  const cands = [
    '#prompt-textarea',
    'div[contenteditable="true"]#prompt-textarea',
    'form .ProseMirror[contenteditable="true"]',
    'form [contenteditable="true"]',
    'main [contenteditable="true"]',
    'form textarea',
    'textarea'
  ];
  let el = null;
  for (const c of cands) {
    try { const e = document.querySelector(c); if (ok(e)) { el = e; break } } catch(_) {}
  }
  if (!el) {
    const all = [...document.querySelectorAll('[contenteditable="true"],textarea')].filter(ok);
    el = all.length ? all[all.length - 1] : null;
  }
  if (!el) return '';
  el.setAttribute('data-cc-composer', '1');
  return el.tagName.toLowerCase() + (el.getAttribute('contenteditable') === 'true' ? '/ce' : '/val');
})()
'@
  try { $v = Eval-JS $js $S; if ($v) { return [string]$v } } catch {}
  return ''
}
function Resolve-SendTarget {
  # 定位发送按钮并打标记 data-cc-send，返回命中描述（空串 = 没找到）。
  # **必须在填完内容之后调用**：输入框为空时 ChatGPT 把发送键换成语音按钮，
  # 那一刻"最后一个按钮"并不是发送键。
  param([string]$S)
  $js = @'
(()=>{
  const vis = e => { try { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 } catch(_) { return false } };
  document.querySelectorAll('[data-cc-send]').forEach(e => e.removeAttribute('data-cc-send'));
  const cands = [
    'button[data-testid="send-button"]',
    'button[aria-label*="Send"]',
    'button[aria-label*="发送"]',
    'form button[type="submit"]'
  ];
  let el = null;
  for (const c of cands) {
    try { const e = document.querySelector(c); if (e && vis(e) && !e.disabled) { el = e; break } } catch(_) {}
  }
  if (!el) {
    const comp = document.querySelector('[data-cc-composer]') || document.querySelector('#prompt-textarea');
    const scope = comp ? (comp.closest('form') || comp.parentElement) : null;
    if (scope) {
      const skip = /voice|dictat|microphone|attach|upload|tool|语音|话筒|附件|上传|工具/i;
      const btns = [...scope.querySelectorAll('button')].filter(b =>
        vis(b) && !b.disabled && !skip.test(b.getAttribute('aria-label') || ''));
      el = btns.length ? btns[btns.length - 1] : null;
    }
  }
  if (!el) return '';
  el.setAttribute('data-cc-send', '1');
  return (el.getAttribute('aria-label') || el.getAttribute('data-testid') || el.tagName.toLowerCase());
})()
'@
  try { $v = Eval-JS $js $S; if ($v) { return [string]$v } } catch {}
  return ''
}
function Get-CurrentThinkingName {
  # 从 composer 读当前思考强度（**不开菜单**，零副作用）。返回档位名或开关态：
  #   菜单型（付费版）：按钮文本形如 "5.6即时"（模型简写+档位名），返回 即时/中/高/极高/Pro。
  #   开关型（免费版）：只有一个「思考」按钮，状态在 aria-pressed，返回 "开"/"关"。
  # 两代都没有（未登录/匿名会话）返回空串——调用方据此跳过强度检查。
  # 档位名按"先长后短"匹配，避免"高"误中"极高"。
  param([string]$S)
  $js = @'
(()=>{
  const form=document.querySelector('form.group')||document.querySelector('form');
  if(!form) return '';
  // 开关型（免费版：只有 思考 开/关）
  const t=[...form.querySelectorAll('button')].find(b=>/^(思考|Thinking)$/i.test((b.textContent||'').trim()));
  if(t) return t.getAttribute('aria-pressed')==='true' ? '开' : '关';
  // 菜单型（付费版：模型 + 档位滑块）
  const b=[...form.querySelectorAll('button[aria-haspopup="menu"]')].find(x=>x.getAttribute('data-testid')!=='composer-plus-btn');
  if(!b) return '';
  const txt=(b.textContent||'').trim();
  for(const lv of ['即时','极高','Pro','中','高']) { if(txt.includes(lv)) return lv; }
  return '';
})()
'@
  try { $v = Eval-JS $js $S; if ($v) { return [string]$v } } catch {}
  return ''
}

function Set-ThinkingToggle {
  # 开关型页面专用：把「思考」拨到 $On，返回切换后的真实状态（"开"/"关"）。
  # 只点按钮本身（CDP 可信点击）；失败返回原状态，由调用方决定是否报错。
  # 菜单型页面没有这个按钮 → 返回空串，调用方跳过。
  param([string]$S, [bool]$On)
  $js = @'
(()=>{
  const form=document.querySelector('form.group')||document.querySelector('form');
  if(!form) return '';
  const b=[...form.querySelectorAll('button')].find(x=>/^(思考|Thinking)$/i.test((x.textContent||'').trim()));
  if(!b) return '';
  const r=b.getBoundingClientRect();
  return JSON.stringify({
    on: b.getAttribute('aria-pressed')==='true',
    x: Math.round(r.x+r.width/2), y: Math.round(r.y+r.height/2)
  });
})()
'@
  $st = $null
  try { $v = Eval-JS $js $S; if ($v) { $st = ($v | ConvertFrom-Json) } } catch {}
  if (-not $st) { return '' }
  if ($st.on -eq $On) { return $(if ($st.on) { '开' } else { '关' }) }
  foreach ($t in @('mousePressed', 'mouseReleased')) {
    try { Invoke-WB "cdp" @{ method = 'Input.dispatchMouseEvent'; params = @{ type = $t; x = $st.x; y = $st.y; button = 'left'; clickCount = 1 } } $S | Out-Null } catch {}
  }
  Start-Sleep -Milliseconds 900
  $after = $null
  try { $v2 = Eval-JS $js $S; if ($v2) { $after = ($v2 | ConvertFrom-Json) } } catch {}
  if (-not $after) { return '' }
  return $(if ($after.on) { '开' } else { '关' })
}
