# 快速清理模式 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让清理脚本默认以一次确认执行低风险快速清理，并按需提供编号式自定义选择。

**Architecture:** 在现有类别对象中增加 `Quick` 标记，扫描结束后由菜单根据该标记构建默认选择。抽取编号解析函数，使菜单输入可由无副作用自测直接验证。

**Tech Stack:** Windows PowerShell 5.1、批处理启动器、无外部测试框架的 PowerShell 脚本。

## Global Constraints

- 不删除文档、下载、桌面、Cookie、密码或浏览历史。
- 快速模式只能选择设计文档列出的低风险类别。
- 自定义模式仍必须执行最终确认。
- 测试使用 `powershell.exe -NoProfile -ExecutionPolicy Bypass`，不改变系统执行策略。

---

### Task 1: 为选择规则建立回归自测

**Files:**
- Create: `D:\CodexProject\ClearnWindows\tests\快速清理模式.tests.ps1`
- Modify: `D:\CodexProject\ClearnWindows\清理系统垃圾_安全版.ps1`

**Interfaces:**
- Consumes: 环境变量 `CLEANER_SELF_TEST=1`。
- Produces: 成功时输出 `Quick cleanup self test OK`，失败时以非零退出。

- [ ] **Step 1: 写出失败测试**

```powershell
$output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$env:CLEANER_SELF_TEST='1'; & '$scriptPath'"
if ($LASTEXITCODE -ne 0 -or $output -notcontains 'Quick cleanup self test OK') { throw '...' }
```

- [ ] **Step 2: 运行测试确认失败**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1`
Expected: FAIL，因为旧脚本仅输出 `Self test OK`。

- [ ] **Step 3: 实现最小测试钩子与选择函数**

```powershell
function Get-SelectedItemsFromInput { param([string]$Input, [object[]]$Items) }
if ($env:CLEANER_SELF_TEST -eq '1') { ...; Write-Host 'Quick cleanup self test OK'; return }
```

- [ ] **Step 4: 重跑测试确认通过**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1`
Expected: PASS。

### Task 2: 实现快速模式与自定义菜单

**Files:**
- Modify: `D:\CodexProject\ClearnWindows\清理系统垃圾_安全版.ps1`

**Interfaces:**
- Consumes: 每个类别对象的 `Quick` 布尔属性和菜单输入 `y`、`m`、空输入。
- Produces: `$selected`，供现有汇总、最终确认和清理循环复用。

- [ ] **Step 1: 给类别标记快速清理范围**

```powershell
[pscustomobject]@{
    Name = '用户临时目录'
    Admin = $false
    Quick = $true
    # 其他既有属性不变
}
```

- [ ] **Step 2: 用快速菜单替换逐项确认循环**

```powershell
$quickItems = @($results | Where-Object { $_.Category.Quick })
$mode = Read-Host '输入 y 开始快速清理；输入 m 进入自定义模式；直接回车退出'
if ($mode -match '^(y|Y|yes|YES|是|1)$') { $selected = $quickItems }
elseif ($mode -match '^(m|M)$') { $selected = @(Get-SelectedItemsFromInput -Input (Read-Host '输入编号') -Items $availableItems) }
else { return }
```

- [ ] **Step 3: 运行自测与脚本语法检查**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1; [scriptblock]::Create((Get-Content -Raw .\清理系统垃圾_安全版.ps1))`
Expected: PASS，且语法检查不报错。
