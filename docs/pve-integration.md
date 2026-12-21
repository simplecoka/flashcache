# flashcache + Proxmox VE 分层缓存自动化

## 概述

本功能将 flashcache 分层缓存与 Proxmox VE 的 VM 生命周期集成，实现：

1. **关机/休眠时**：自动下刷脏数据到低速层（flush）
2. **开机/恢复时**：自动加载缓存并预热，降低缓存预热时间
3. **缓存列表导出**：导出被缓存的数据块列表，供其他主机复用（微服务部署场景）

## 架构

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
│  ├─ /proc/flashcache/<dev>/flashcache_cached_blocks          │
│  │    → 导出缓存块列表（dbn + 状态）                          │
│  └─ dmsetup message do_sync → 下刷脏数据                     │
│                                                              │
│  用户态工具                                                  │
│  ├─ flashcache_export  → 导出缓存块列表（JSON）               │
│  ├─ flashcache_warmup  → 按列表预热缓存                       │
│  ├─ flashcache_flush   → 下刷脏数据                           │
│  └─ flashcache_hook.pl → PVE hookscript                      │
└─────────────────────────────────────────────────────────────┘
```

## 新增功能说明

### 1. 内核模块新增接口

#### cached_blocks 导出接口

`/proc/flashcache/<cache_dev>+<disk_dev>/flashcache_cached_blocks`

导出所有被缓存块的 dbn（磁盘块号）和状态：

```
# flashcache cached blocks export
# block_size=8
# total_blocks=16256
4088 DIRTY
4080 DIRTY
4072 DIRTY
...
# cached_blocks=7679
```

#### do_sync 下刷命令

```bash
dmsetup message <cachedev> 0 do_sync
```

触发所有脏数据写回低速层。

### 2. 用户态工具

| 工具 | 功能 | 用法 |
|------|------|------|
| flashcache_export | 导出缓存块列表 | `flashcache_export <cachedev> [output.json]` |
| flashcache_warmup | 按列表预热 | `flashcache_warmup <cachedev_path> <blocks.json>` |
| flashcache_flush | 下刷脏数据 | `flashcache_flush <cachedev>` |
| flashcache_hook.pl | PVE hookscript | 见下文 |

### 3. PVE hookscript 集成

#### 安装

```bash
# 1. 复制工具到系统路径
sudo cp tools/flashcache_* /usr/local/bin/
sudo cp tools/flashcache_hook.pl /var/lib/vz/snippets/

# 2. 配置 VM 使用 hookscript
qm set <vmid> --hookscript local:snippets/flashcache_hook.pl
```

#### 阶段映射

| 阶段 | 动作 |
|------|------|
| pre-start | 加载缓存 + 预热（降低预热时间） |
| post-start | 记录启动状态 |
| pre-stop | 下刷脏数据到低速层 |
| post-stop | 导出缓存块列表 |

#### 环境变量配置

在 hookscript 顶部或通过环境变量配置：

```bash
FLASHCACHE_DEV=cachedev        # 缓存卷名
FLASHCACHE_PATH=/usr/local/bin # 工具路径
EXPORT_DIR=/var/lib/flashcache # 导出目录
WARMUP_LIST=                   # 预热列表（可选，默认自动查找最新）
```

## 微服务部署场景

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

### 使用步骤

1. **主机 A**：VM 关机时，hookscript 自动导出缓存块列表到 `/var/lib/flashcache/vm<vmid>-cached-blocks.json`
2. **传输列表**：把 JSON 文件复制到主机 B
3. **主机 B**：VM 开机时，hookscript 自动按列表预热缓存

## 测试

```bash
# 端到端测试
flashcache_export loop1 cached_blocks.json   # 导出
flashcache_warmup /dev/mapper/cachedev cached_blocks.json  # 预热
flashcache_flush cachedev                     # 下刷
```

## 设计文档

详见 [docs/design.md](docs/design.md)
