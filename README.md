# flashcache

Facebook flashcache 的 **Linux 7.0 内核移植版** —— 一个基于 device-mapper 的块设备级 SSD 缓存模块。

**A Linux 7.0 kernel port of Facebook flashcache** — a block-level SSD caching module built on device-mapper.

原项目 [facebookarchive/flashcache](https://github.com/facebookarchive/flashcache) 已停止维护（最后提交 2017-08-29），仅支持到内核 2.6.38。本仓库将其移植到现代 Linux 内核（7.0），使其能够编译、加载并正常工作。

The original project [facebookarchive/flashcache](https://github.com/facebookarchive/flashcache) is no longer maintained (last commit 2017-08-29) and only supports kernels up to 2.6.38. This repository ports it to modern Linux kernels (7.0), enabling it to compile, load, and function correctly.

---

## 特性 / Features

- **三种缓存模式 / Three cache modes**：writeback（回写）、writethrough（直写）、writearound（绕写）
- **块级缓存 / Block-level caching**：基于 device-mapper，对上层文件系统透明 / Transparent to upper-layer filesystems
- **可配置块大小 / Configurable block size**：默认 4KB，支持任意 2 的幂次 / Default 4KB, power-of-two sizes
- **缓存持久化 / Cache persistence**：writeback 模式支持跨重启持久化 / Writeback mode persists across reboots
- **顺序 IO 检测 / Sequential IO detection**：自动跳过顺序 IO，避免污染缓存 / Automatically skips sequential IO to avoid cache pollution
- **按进程缓存控制 / Per-process cache control**：支持 PID/TGID 黑白名单 / PID/TGID whitelist/blacklist
- **运行时调优 / Runtime tuning**：通过 sysctl 动态调整缓存参数 / Dynamic tuning via sysctl

## 系统要求 / Requirements

- Linux 内核 7.0+（本移植针对 7.0 验证）/ Linux kernel 7.0+ (verified on 7.0)
- 内核头文件（编译需要）/ Kernel headers (required for building)
- 编译工具链：gcc、make / Build toolchain: gcc, make

## 安装 / Installation

### 1. 安装依赖 / Install dependencies

```bash
sudo apt-get install build-essential linux-headers-$(uname -r)
```

### 2. 编译 / Build

```bash
git clone https://github.com/simplecoka/flashcache.git
cd flashcache
make
```

编译产物 / Build artifacts：
- `src/flashcache.ko` — 内核模块 / Kernel module
- `src/utils/flashcache_create` — 创建缓存卷 / Create cache volume
- `src/utils/flashcache_load` — 加载已有缓存卷 / Load existing cache volume
- `src/utils/flashcache_destroy` — 销毁缓存卷 / Destroy cache volume

### 3. 加载模块 / Load the module

```bash
sudo insmod src/flashcache.ko
```

## 使用方法 / Usage

### 创建缓存卷 / Create a cache volume

```bash
# 基本用法 / Basic usage
sudo flashcache_create -p back -b 4k -s 512m cachedev /dev/ssd /dev/disk

# 参数说明 / Parameters
#   -p <mode>    缓存模式 / Cache mode: back(写回/writeback) / thru(写穿/writethrough) / around(写绕/writearound)
#   -b <size>    块大小，默认 4KB / Block size, default 4KB
#   -s <size>    缓存大小，默认使用整个 SSD / Cache size, default uses entire SSD
#   cachedev     缓存卷名称 / Cache volume name
#   /dev/ssd     缓存设备（SSD/NVMe）/ Cache device (SSD/NVMe)
#   /dev/disk    后端设备（HDD/慢速 SSD）/ Backing device (HDD/slower SSD)
```

### 使用缓存卷 / Use the cache volume

创建后，缓存卷出现在 `/dev/mapper/cachedev`，可像普通块设备一样使用 / After creation, the cache volume appears at `/dev/mapper/cachedev` and can be used like a normal block device:

```bash
# 格式化并挂载 / Format and mount
sudo mkfs.ext4 /dev/mapper/cachedev
sudo mount /dev/mapper/cachedev /mnt/cache
```

### 查看状态 / Check status

```bash
# 查看缓存统计 / View cache statistics
sudo dmsetup status cachedev

# 查看缓存命中率等详细信息 / View detailed info including hit rate
sudo dmsetup table cachedev
```

### 移除缓存卷 / Remove the cache volume

```bash
# writeback 模式会先清理脏数据 / Writeback mode flushes dirty data first
sudo dmsetup remove cachedev
```

## 缓存模式说明 / Cache Modes

| 模式 / Mode | 说明 / Description | 安全性 / Safety | 性能 / Performance |
|------|------|--------|------|
| writeback | 写先到 SSD，异步写回磁盘 / Writes go to SSD first, flushed to disk asynchronously | 较低（掉电可能丢数据）/ Lower (data loss on power failure) | 最高 / Highest |
| writethrough | 写同时到 SSD 和磁盘 / Writes go to both SSD and disk | 最高 / Highest | 中等 / Medium |
| writearound | 写绕过 SSD 直接到磁盘 / Writes bypass SSD directly to disk | 高 / High | 读加速 / Read acceleration |

## 运行时调优 / Runtime Tuning

通过 sysctl 动态调整（以 writeback 模式为例）/ Dynamic tuning via sysctl (writeback mode example):

```bash
# 查看所有可调参数 / List all tunable parameters
ls /proc/sys/dev/flashcache/

# 调整脏数据阈值（百分比）/ Adjust dirty data threshold (percentage)
echo 30 > /proc/sys/dev/flashcache/<dev>/dirty_thresh_pct

# 调整顺序 IO 跳过阈值（KB）/ Adjust sequential IO skip threshold (KB)
echo 1024 > /proc/sys/dev/flashcache/<dev>/skip_seq_thresh_kb
```

## 测试 / Testing

本仓库包含完整的现代化功能测试套件（10 个测试用例）/ This repository includes a complete modern functional test suite (10 test cases):

```bash
bash flashcache_test.sh
```

测试覆盖 / Test coverage：模块加载 / module loading、三种缓存模式 / three cache modes、数据完整性（md5 校验）/ data integrity (md5 checksum)、缓存命中率 / cache hit rate、持久化 / persistence、fio 性能基准 / fio performance benchmark。

详见 / See [flashcache_test_report.md](flashcache_test_report.md)。

## Proxmox VE 集成 / Proxmox VE Integration

本仓库提供与 Proxmox VE 的分层缓存自动化集成，实现 VM 生命周期内的缓存管理：

This repository provides automated tiered-cache integration with Proxmox VE, managing the cache across the VM lifecycle:

| 阶段 / Phase | 动作 / Action |
|------|------|
| pre-start | 加载缓存 + 块→文件翻译 + 按文件预热 / Load cache + block-to-file translation + file-based warmup |
| pre-stop | 下刷脏数据到低速层 / Flush dirty data to slow tier |
| post-stop | 导出缓存块列表 + 块→文件翻译 / Export cached blocks + block-to-file translation |

配置 / Configure：

```bash
qm set <vmid> --hookscript local:snippets/flashcache_hook.pl
```

详见 / See [docs/pve-integration.md](docs/pve-integration.md)。

## 块号→文件翻译 / Block-to-File Translation

flashcache 是块级缓存，只知道块号。本仓库提供用户态翻译工具，将块号翻译为文件路径+偏移量+长度，并处理文件缺失、长度不足等容错场景：

flashcache is a block-level cache that only knows block numbers. This repository provides a userspace translation tool that maps block numbers to file paths + offsets + lengths, with fault tolerance for missing files and insufficient lengths:

```bash
# 导出缓存块列表 / Export cached blocks
flashcache_export <cachedev> cached_blocks.json

# 块号→文件翻译 / Block-to-file translation
flashcache_blockmap cached_blocks.json /mnt/data blockmap.json

# 按文件预热（容错）/ File-based warmup (fault-tolerant)
flashcache_warmup_files blockmap.json
```

详见 / See [docs/boundary-test-report.md](docs/boundary-test-report.md)。

## 许可证 / License

[GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0)
