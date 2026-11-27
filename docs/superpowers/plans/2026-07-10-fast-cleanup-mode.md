# 快速清理模式 Implementation Plan

> 历史实施计划：复选框保留当时记录，不代表当前待办或验证状态。当前功能、运行方法和安全边界见仓库根目录 README；后续安全修复由 `tests/安全清理.tests.ps1` 验证。

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让清理脚本以一次模式选择执行日常或常规清理，并按需提供带最终确认的高级自定义选择。

**Architecture:** 用按类别名称声明的策略元数据（`Risk`、`Quick`、`Preset`、`CleanupType`、`RequiresServiceStop`）构建日常和常规预设，绝不以菜单编号范围推导。日常选择强制筛除管理员、非低风险和需要服务操作的项目；运行中的应用缓存会自动跳过。高级选择才显示编号并要求最终确认。删除操作返回结构化结果，服务操作通过可注入动作实现无副作用测试。

**Tech Stack:** Windows PowerShell 5.1、批处理启动器、无外部测试框架的 PowerShell 脚本。

## Global Constraints

- 不删除文档、下载、桌面、Cookie、密码或浏览历史。
- 快速模式只能选择设计文档列出的低风险、无需服务操作的可重建缓存。
- 高级自定义模式仍必须执行最终确认。
- 测试使用 `powershell.exe -NoProfile -ExecutionPolicy Bypass`，不改变系统执行策略。

---

### Task 1: 为选择规则建立回归自测

**Files:**
- Create: `D:\CodexProject\ClearnWindows\tests\快速清理模式.tests.ps1`
- Modify: `D:\CodexProject\ClearnWindows\清理系统垃圾_安全版.ps1`

**Interfaces:**
- Consumes: 环境变量 `CLEANER_SELF_TEST=1`。
- Produces: 成功时输出 `Quick cleanup v3 self test OK`，失败时以非零退出。

- [ ] **Step 1: 写出失败测试**

```powershell
$output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$env:CLEANER_SELF_TEST='1'; & '$scriptPath'"
if ($LASTEXITCODE -ne 0 -or $output -notcontains 'Quick cleanup v3 self test OK') { throw '...' }
```

- [ ] **Step 2: 运行测试确认失败**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1`
Expected: FAIL，因为旧脚本仅输出 `Self test OK`。

- [ ] **Step 3: 实现最小测试钩子与选择函数**

```powershell
function Get-SelectedItemsFromInput { param([string]$Input, [object[]]$Items) }
if ($env:CLEANER_SELF_TEST -eq '1') { ...; Write-Host 'Quick cleanup v3 self test OK'; return }
```

- [ ] **Step 4: 重跑测试确认通过**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1`
Expected: PASS。

### Task 2: 实现快速模式与自定义菜单

**Files:**
- Modify: `D:\CodexProject\ClearnWindows\清理系统垃圾_安全版.ps1`

**Interfaces:**
- Consumes: 每个类别对象的 `Quick` / `Preset` 属性和菜单输入 `1`、`2`、`3`、空输入。
- Produces: `$selected`，供现有汇总、最终确认和清理循环复用。

- [x] **Step 1: 给类别标记快速清理范围**

```powershell
$categoryPolicies['Chrome 缓存'] = @{ Risk = 'Low'; Quick = $true; Type = 'RebuildableCache'; RequiresServiceStop = $false }
# 用户/Windows 临时目录、诊断数据、回收站、WebView2/UWP、开发工具和服务缓存均为 Quick = $false。
```

- [x] **Step 2: 用快速菜单替换逐项确认循环**

```powershell
$quickItems = @(Get-QuickItems -Items $results -IsAdmin $isAdmin)
$mode = Read-Host '输入 1 日常清理；输入 2 常规清理；输入 3 高级自定义；直接回车退出'
if ($mode -eq '1') { $selected = $quickItems }
elseif ($mode -eq '2') { $selected = $regularItems }
elseif ($mode -eq '3') { $selected = @(Get-SelectedItemsFromInput -Input (Read-Host '输入编号') -Items $availableItems) }
else { return }
```

- [x] **Step 3: 运行自测与脚本语法检查**

Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\快速清理模式.tests.ps1; [scriptblock]::Create((Get-Content -Raw .\清理系统垃圾_安全版.ps1))`
Expected: PASS，且语法检查不报错。
