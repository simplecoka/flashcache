# flashcache + Proxmox VE 分层缓存自动化

## 概述

本功能将 flashcache 分层缓存与 Proxmox VE 的 VM 生命周期集成，实现：

1. **关机/休眠时**：自动下刷脏数据到低速层（flush）
2. **开机/恢复时**：自动加载缓存并预热，降低缓存预热时间
3. **缓存列表导出**：导出被缓存的数据块列表，供其他主机复用（微服务部署场景）
4. **块号→文件翻译**：将块号翻译为文件路径+偏移量+长度，处理文件缺失/长度不足

## 架构

```
┌─────────────────────────────────────────────────────────────┐
│                    Proxmox VE 节点                           │
│                                                              │
│  VM 生命周期 (hookscript)                                    │
│  ├─ pre-start  → flashcache_warmup_files（按文件预热）        │
│  ├─ post-start → 记录状态                                    │
│  ├─ pre-stop   → flashcache_flush（下刷脏数据）               │
│  └─ post-stop  → flashcache_export + blockmap（导出+翻译）    │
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
│  ├─ flashcache_flush       → 下刷脏数据                       │
│  └─ flashcache_hook.pl     → PVE hookscript                  │
└─────────────────────────────────────────────────────────────┘
```

## 核心设计：块号 → 文件翻译

### 为什么需要翻译

flashcache 是**块级缓存**，只知道"哪些磁盘块被缓存了"（dbn 扇区号），不知道这些块对应哪些文件。

关机后，文件可能被修改（块信息失效）；远程主机文件可能不一致（文件缺失、长度不足）。

因此需要**用户态翻译工具**，在调用内核态预热之前，把块号翻译为文件路径+偏移量+长度，并处理容错。

### 翻译流程

```
1. flashcache_export 导出缓存块列表（dbn 扇区号）
        ↓
2. flashcache_blockmap 遍历挂载点文件，用 filefrag 建立
   物理块号 → (文件路径, 偏移量) 反向索引
        ↓
3. 对每个缓存块，翻译为 (文件路径, 文件内偏移, 长度)
        ↓
4. 容错处理:
   - 文件缺失 → 跳过，记录警告
   - 长度不足 → 截断到文件实际大小
   - 块不在任何文件 → 标记为未映射
        ↓
5. flashcache_warmup_files 按文件偏移读取，触发缓存填充
```

### 容错处理

| 场景 | 处理方式 |
|------|---------|
| 文件已删除 | 跳过该块，记录警告 |
| 文件被截断（长度不足） | 截断到实际大小，只预热存在的部分 |
| 偏移超出文件大小 | 跳过该块 |
| 块不在任何文件（元数据块） | 标记为未映射 |
| 远程主机文件不一致 | 预热前校验文件存在性和大小 |

## 工具说明

### flashcache_export

导出缓存块列表为 JSON：

```bash
flashcache_export <cachedev> [output.json]
```

### flashcache_blockmap

块号 → 文件翻译（核心工具）：

```bash
flashcache_blockmap <cached_blocks.json> <mount_point> [output.json]
```

输出 JSON 包含每个文件的路径、大小、以及对应的块（偏移量+长度）。

### flashcache_warmup_files

按文件预热（容错）：

```bash
flashcache_warmup_files <blockmap.json> [--dry-run]
```

### flashcache_flush

下刷脏数据：

```bash
flashcache_flush <cachedev>
```

## sysctl 接口

已修复 sysctl 接口，可通过以下方式调优：

```bash
# 查看所有参数
ls /proc/sys/dev/flashcache/<dev>/

# 调整脏数据阈值
echo 30 > /proc/sys/dev/flashcache/<dev>/dirty_thresh_pct

# 触发下刷
echo 1 > /proc/sys/dev/flashcache/<dev>/do_sync
```

## 微服务部署场景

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

## 边界测试

完整的边界测试套件（18 个测试用例）覆盖：空块列表、文件缺失、长度不足、偏移越界、元数据块、特殊字符文件名、空文件、dry-run、无效 JSON、不存在的挂载点等。

运行方式：

```bash
sudo python3 tools/flashcache_boundary_test.py
```

详见 [docs/boundary-test-report.md](docs/boundary-test-report.md)。

## 设计文档

详见 [docs/design.md](docs/design.md)
