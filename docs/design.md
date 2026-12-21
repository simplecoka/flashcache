# flashcache + Proxmox VE 分层缓存自动化设计

## 1. 需求概述

在 Proxmox VE 环境中，实现 flashcache 分层缓存的自动化管理：

1. **关机/休眠时**：自动将分层数据下刷回低速层（flush dirty data）
2. **开机/恢复时**：自动加载缓存并预热，降低缓存预热时间
3. **缓存列表导出**：导出被缓存的数据列表，供其他主机复用（微服务部署场景）
4. **块号→文件翻译**：将块号翻译为文件路径+偏移量+长度，处理文件缺失/长度不足

## 2. 架构设计

```
┌─────────────────────────────────────────────────────────────┐
│                    Proxmox VE 节点                           │
│                                                              │
│  VM 生命周期 (hookscript)                                    │
│  ├─ pre-start  → 加载缓存 + 块→文件翻译 + 按文件预热（容错）  │
│  ├─ post-start → 记录状态                                    │
│  ├─ pre-stop   → 下刷脏数据到低速层                           │
│  └─ post-stop  → 导出块列表 + 块→文件翻译                     │
│                                                              │
│  flashcache 内核模块                                         │
│  ├─ /proc/flashcache/<dev>/flashcache_cached_blocks          │
│  │    → 导出缓存块列表（dbn + 状态）                          │
│  ├─ /proc/sys/dev/flashcache/<dev>/ → sysctl 调优接口        │
│  └─ dmsetup message do_sync → 下刷脏数据                     │
│                                                              │
│  用户态工具                                                  │
│  ├─ flashcache_export      → 导出缓存块列表（JSON）           │
│  ├─ flashcache_blockmap    → 块号→文件路径翻译（容错）        │
│  ├─ flashcache_warmup_files→ 按文件预热（容错）               │
│  ├─ flashcache_warmup      → 按块号预热（旧版，保留）         │
│  ├─ flashcache_flush       → 下刷脏数据                       │
│  └─ flashcache_hook.pl     → PVE hookscript                  │
└─────────────────────────────────────────────────────────────┘
```

## 3. 核心设计决策

### 3.1 缓存列表导出粒度

采用**块号列表**（dbn 扇区号）作为底层导出格式：

- flashcache 是块级缓存，天然只知道块号
- 块号列表跨主机通用，不依赖文件系统类型
- 在此基础上，通过块→文件翻译工具，提供文件级别的视图

### 3.2 块号 → 文件翻译（关键设计）

由于关机后文件可能被修改、远程主机文件可能不一致，必须在**用户态**实现块号→文件翻译，并在调用内核态预热前处理容错。

翻译流程：
1. flashcache_export 导出块号列表（dbn 扇区号）
2. flashcache_blockmap 用 filefrag 建立物理块→文件反向索引
3. 翻译为 (文件路径, 文件内偏移, 长度)
4. 容错：文件缺失跳过、长度不足截断、块不在任何文件标记未映射

### 3.3 容错处理

| 场景 | 处理方式 |
|------|---------|
| 文件已删除 | 跳过 + 警告 |
| 文件被截断 | 截断到实际大小 |
| 偏移超出文件大小 | 跳过 |
| 块不在任何文件（元数据块） | 标记未映射 |
| 远程主机文件不一致 | 预热前校验存在性和大小 |

### 3.4 预热机制

预热 = 按翻译后的文件偏移读取，触发 flashcache 缓存填充。

相比直接按块号预热，按文件预热的好处：
- 文件变化时自动容错（块号可能失效）
- 远程主机文件不一致时不会报错

## 4. 实现清单

### 4.1 内核模块新增接口

- `/proc/flashcache/<dev>/flashcache_cached_blocks`：导出 VALID/DIRTY 块的 dbn 列表
- `dmsetup message <dev> 0 do_sync`：下刷脏数据
- sysctl 接口（已修复）：`/proc/sys/dev/flashcache/<dev>/`

### 4.2 用户态工具

| 工具 | 功能 |
|------|------|
| flashcache_export | 导出缓存块列表到 JSON |
| flashcache_blockmap | 块号→文件路径翻译（容错） |
| flashcache_warmup_files | 按文件预热（容错） |
| flashcache_warmup | 按块号预热（旧版） |
| flashcache_flush | 下刷脏数据 |
| flashcache_hook.pl | PVE hookscript |

### 4.3 测试

- 功能测试：flashcache_test.sh（10 个测试用例）
- 边界测试：flashcache_boundary_test.py（18 个测试用例）

## 5. 微服务部署场景

```
主机 A（构建缓存）          主机 B（复用缓存）
     │                          │
     │ post-stop:               │
     │  1. export 块列表        │
     │  2. blockmap 翻译        │
     ├──> blockmap.json ────────┤
     │                          │ pre-start:
     │                          │  1. 校验文件存在/大小
     │                          │  2. warmup_files 预热
     │                          │
     └── 快速启动（低预热时间）  └── 快速启动
```

## 6. 关键修复记录

### 6.1 sysctl 接口修复

**问题**：FLASHCACHE_NUM_WRITEBACK_SYSCTLS=22，但 error_inject 被 #ifdef notdef 排除，实际 21 个元素，导致数组越界崩溃。

**修复**：宏定义改为实际元素数（22→21，11→10），用 register_sysctl_sz 显式传大小。

### 6.2 delalloc 延迟分配

**问题**：小文件/刚写入文件 filefrag 输出 delalloc，无物理块。

**处理**：测试中 fsync 强制分配；生产环境关机时已 flush。
