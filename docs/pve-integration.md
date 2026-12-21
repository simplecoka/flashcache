# flashcache + Proxmox VE 分层缓存自动化使用手册

## 1. 概述

本功能将 flashcache 分层缓存与 Proxmox VE 的 VM 生命周期集成，实现：

1. **关机/休眠时**：自动下刷脏数据到低速层（flush）
2. **开机/恢复时**：自动加载缓存并预热，降低缓存预热时间
3. **缓存列表导出**：导出被缓存的数据块列表，供其他主机复用
4. **块号→文件翻译**：将块号翻译为文件路径+偏移量+长度，处理文件缺失/长度不足

## 2. 架构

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
│  ├─ /proc/sys/dev/flashcache/<dev>/ → sysctl 调优            │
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

## 3. 安装

### 3.1 编译内核模块

```bash
sudo apt-get install build-essential linux-headers-$(uname -r)
make
sudo insmod src/flashcache.ko
```

### 3.2 安装用户态工具

```bash
sudo cp tools/flashcache_export /usr/local/bin/
sudo cp tools/flashcache_blockmap /usr/local/bin/
sudo cp tools/flashcache_warmup_files /usr/local/bin/
sudo cp tools/flashcache_flush /usr/local/bin/
sudo chmod +x /usr/local/bin/flashcache_*
```

### 3.3 安装 hookscript

```bash
sudo cp tools/flashcache_hook.pl /var/lib/vz/snippets/
sudo chmod +x /var/lib/vz/snippets/flashcache_hook.pl
```

## 4. 配置

### 4.1 创建缓存卷

```bash
# 创建 writeback 缓存卷
flashcache_create -p back -b 4k -s 512m cachedev /dev/nvme0n1 /dev/sda

# 格式化并挂载
mkfs.ext4 /dev/mapper/cachedev
mkdir -p /mnt/flashcache
mount /dev/mapper/cachedev /mnt/flashcache
```

### 4.2 配置 VM hookscript

```bash
qm set <vmid> --hookscript local:snippets/flashcache_hook.pl
```

### 4.3 环境变量配置

在 hookscript 顶部或通过环境变量配置：

| 变量 | 默认值 | 说明 |
|------|--------|------|
| FLASHCACHE_DEV | cachedev | 缓存卷名 |
| FLASHCACHE_PATH | /usr/local/bin | 工具目录 |
| FLASHCACHE_MOUNT | /mnt/flashcache | 缓存卷挂载点 |
| CACHE_DEV | /dev/loop1 | 缓存设备（SSD/NVMe） |
| EXPORT_DIR | /var/lib/flashcache | 导出目录 |

## 5. 工作流程

### 5.1 关机流程（pre-stop + post-stop）

```
1. pre-stop: flashcache_flush 下刷脏数据到低速层
2. post-stop:
   a. flashcache_export 导出缓存块列表
   b. flashcache_blockmap 块→文件翻译（容错）
   c. 保存 blockmap.json 供下次/其他主机使用
```

### 5.2 开机流程（pre-start）

```
1. 检查缓存卷，不存在则 flashcache_load 加载
2. 挂载缓存卷
3. 预热：
   a. 若有 blockmap.json，直接 warmup_files 按文件预热
   b. 若有 cached-blocks.json，先 blockmap 翻译再预热
   c. 都没有，跳过预热
```

## 6. 块号→文件翻译

### 6.1 为什么需要翻译

flashcache 是块级缓存，只知道块号。关机后文件可能被修改（块信息失效），远程主机文件可能不一致（文件缺失、长度不足）。

### 6.2 翻译流程

```bash
# 1. 导出缓存块列表
flashcache_export cachedev cached_blocks.json

# 2. 块号→文件翻译
flashcache_blockmap cached_blocks.json /mnt/flashcache blockmap.json

# 3. 按文件预热（容错）
flashcache_warmup_files blockmap.json
```

### 6.3 容错处理

| 场景 | 处理方式 |
|------|---------|
| 文件已删除 | 跳过 + 警告 |
| 文件被截断 | 截断到实际大小 |
| 偏移超出文件大小 | 跳过 |
| 块不在任何文件 | 标记未映射 |
| 远程主机文件不一致 | 预热前校验存在性和大小 |

## 7. sysctl 调优

```bash
# 查看所有参数
ls /proc/sys/dev/flashcache/<dev>/

# 调整脏数据阈值
echo 30 > /proc/sys/dev/flashcache/<dev>/dirty_thresh_pct

# 触发下刷
echo 1 > /proc/sys/dev/flashcache/<dev>/do_sync
```

## 8. 微服务部署场景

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

## 9. 测试

### 9.1 功能测试（10 个用例）

```bash
bash flashcache_test.sh
```

### 9.2 边界测试（18 个用例）

```bash
sudo python3 tools/flashcache_boundary_test.py
```

详见 [boundary-test-report.md](boundary-test-report.md)。

## 10. 设计文档

详见 [design.md](design.md)。
