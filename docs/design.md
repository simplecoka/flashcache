# flashcache + Proxmox VE 分层缓存自动化设计

## 1. 需求概述

在 Proxmox VE 环境中，实现 flashcache 分层缓存的自动化管理：

1. **关机/休眠时**：自动将分层数据下刷回低速层（flush dirty data）
2. **开机/恢复时**：自动加载缓存并预热，降低缓存预热时间
3. **缓存列表导出**：导出被缓存的数据列表，供其他主机复用（微服务部署场景）

## 2. 架构设计

```
┌─────────────────────────────────────────────────────────────┐
│                    Proxmox VE 节点                           │
│                                                              │
│  VM 生命周期 (hookscript)                                    │
│  ├─ pre-start  → flashcache_warmup（按列表预热缓存）          │
│  ├─ post-start → 记录状态                                    │
│  ├─ pre-stop   → flashcache_flush（下刷脏数据）               │
│  └─ post-stop  → flashcache_export（导出缓存块列表）          │
│                                                              │
│  flashcache 内核模块（新增接口）                              │
│  ├─ /proc/flashcache/<dev>/cached_blocks → 导出缓存块列表     │
│  └─ 预热：通过读取块触发缓存填充                              │
│                                                              │
│  用户态工具（新增）                                          │
│  ├─ flashcache_export  → 导出缓存块列表（dbn 列表）           │
│  ├─ flashcache_warmup  → 按列表预热缓存                       │
│  ├─ flashcache_flush   → 下刷脏数据到低速层                   │
│  └─ flashcache_hook    → PVE hookscript                      │
└─────────────────────────────────────────────────────────────┘
```

## 3. 核心设计决策

### 3.1 缓存列表导出粒度

采用**块号列表**（dbn list）而非文件名列表：

- flashcache 是块级缓存，天然只知道块号
- 块号列表跨主机通用，不依赖文件系统类型
- 预热时直接读这些块即可触发缓存填充
- 可选提供块→文件映射工具（依赖文件系统）

### 3.2 导出格式

```json
{
  "version": 1,
  "cache_dev": "/dev/loop1",
  "disk_dev": "/dev/loop0",
  "block_size": 4096,
  "exported_at": "2026-12-21T15:00:00Z",
  "cached_blocks": [
    {"dbn": 12345, "state": "VALID"},
    {"dbn": 12346, "state": "DIRTY"}
  ]
}
```

### 3.3 预热机制

预热 = 按导出的块号列表，顺序读取这些块，触发 flashcache 的缓存填充。

## 4. 实现清单

### 4.1 内核模块新增接口

- `/proc/flashcache/<dev>/cached_blocks`：导出所有 VALID/DIRTY 块的 dbn 列表

### 4.2 用户态工具

| 工具 | 功能 |
|------|------|
| flashcache_export | 导出缓存块列表到 JSON 文件 |
| flashcache_warmup | 按列表预热缓存 |
| flashcache_flush | 下刷脏数据（触发 do_sync） |
| flashcache_hook | PVE hookscript |

### 4.3 PVE 集成

- hookscript 配置：`qm set <vmid> --hookscript local:snippets/flashcache_hook.pl`
- 阶段映射：
  - pre-start → warmup
  - pre-stop → flush
  - post-stop → export

## 5. 微服务部署场景

```
主机 A（构建缓存）          主机 B（复用缓存）
     │                          │
     │ post-stop 导出列表        │
     ├──> cached_blocks.json ────┤
     │                          │ pre-start 预热
     │                          ├──> 读块列表 → 缓存填充
     │                          │
     └── 快速启动（低预热时间）  └── 快速启动
```
