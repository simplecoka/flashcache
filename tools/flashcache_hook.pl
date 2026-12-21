#!/usr/bin/perl
# flashcache_hook.pl - Proxmox VE hookscript for flashcache 分层缓存自动化
#
# 功能:
#   pre-start  → 加载缓存 + 块→文件翻译 + 按文件预热（容错）
#   post-start → 记录状态
#   pre-stop   → 下刷脏数据到低速层
#   post-stop  → 导出缓存块列表 + 块→文件翻译（供下次/其他主机预热）
#
# 配置:
#   qm set <vmid> --hookscript local:snippets/flashcache_hook.pl
#
# 环境变量（在脚本顶部配置）:
#   FLASHCACHE_DEV    - flashcache 缓存卷名（如 cachedev）
#   FLASHCACHE_PATH   - flashcache 工具目录
#   FLASHCACHE_MOUNT  - 缓存卷的挂载点（块→文件翻译需要）
#   CACHE_DEV         - 缓存设备（SSD/NVMe，用于 flashcache_load）
#   EXPORT_DIR        - 导出目录

use strict;
use warnings;

# ===== 配置区 =====
my $FLASHCACHE_DEV   = $ENV{FLASHCACHE_DEV}   || "cachedev";
my $FLASHCACHE_PATH  = $ENV{FLASHCACHE_PATH}  || "/usr/local/bin";
my $FLASHCACHE_MOUNT = $ENV{FLASHCACHE_MOUNT} || "/mnt/flashcache";
my $CACHE_DEV        = $ENV{CACHE_DEV}        || "/dev/loop1";
my $EXPORT_DIR       = $ENV{EXPORT_DIR}       || "/var/lib/flashcache";

# ===== 主逻辑 =====
my $vmid = shift;
my $phase = shift;

print "FLASHCACHE HOOK: vmid=$vmid phase=$phase\n";

mkdir $EXPORT_DIR unless -d $EXPORT_DIR;

if ($phase eq 'pre-start') {
    pre_start($vmid);
} elsif ($phase eq 'post-start') {
    post_start($vmid);
} elsif ($phase eq 'pre-stop') {
    pre_stop($vmid);
} elsif ($phase eq 'post-stop') {
    post_stop($vmid);
} else {
    die "unknown phase '$phase'\n";
}

exit(0);

# ===== 阶段处理函数 =====

sub pre_start {
    my ($vmid) = @_;
    print "  [pre-start] 准备加载缓存并预热\n";

    # 1. 检查缓存卷是否存在，不存在则加载
    my $cache_path = "/dev/mapper/$FLASHCACHE_DEV";
    if (! -b $cache_path) {
        print "  [pre-start] 缓存卷 $FLASHCACHE_DEV 不存在，尝试加载\n";
        my $rc = system("$FLASHCACHE_PATH/flashcache_load $CACHE_DEV $FLASHCACHE_DEV 2>/dev/null");
        if ($rc != 0) {
            print "  [pre-start] 警告: flashcache_load 失败 (rc=$rc)，跳过预热\n";
            return;
        }
    }

    # 2. 挂载缓存卷（如果未挂载）
    if (! -d $FLASHCACHE_MOUNT) {
        system("mkdir -p $FLASHCACHE_MOUNT");
    }
    my $mounted = `mount | grep -c "$FLASHCACHE_DEV on $FLASHCACHE_MOUNT"`;
    if ($mounted !~ /^\s*[1-9]/) {
        print "  [pre-start] 挂载缓存卷到 $FLASHCACHE_MOUNT\n";
        my $rc = system("mount $cache_path $FLASHCACHE_MOUNT 2>/dev/null");
        if ($rc != 0) {
            print "  [pre-start] 警告: 挂载失败 (rc=$rc)，跳过预热\n";
            return;
        }
    }

    # 3. 预热缓存（块→文件翻译 + 按文件预热，容错）
    my $blockmap_file = "$EXPORT_DIR/vm$vmid-blockmap.json";
    if (-f $blockmap_file) {
        print "  [pre-start] 使用块映射文件: $blockmap_file\n";
        system("$FLASHCACHE_PATH/flashcache_warmup_files $blockmap_file");
    } else {
        my $blocks_file = "$EXPORT_DIR/vm$vmid-cached-blocks.json";
        if (-f $blocks_file) {
            print "  [pre-start] 从块列表翻译: $blocks_file\n";
            system("$FLASHCACHE_PATH/flashcache_blockmap $blocks_file $FLASHCACHE_MOUNT $blockmap_file");
            if (-f $blockmap_file) {
                system("$FLASHCACHE_PATH/flashcache_warmup_files $blockmap_file");
            }
        } else {
            print "  [pre-start] 无预热列表，跳过预热\n";
        }
    }
}

sub post_start {
    my ($vmid) = @_;
    print "  [post-start] VM $vmid 已启动\n";
    system("date -u +%Y-%m-%dT%H:%M:%SZ > $EXPORT_DIR/vm$vmid.started");
}

sub pre_stop {
    my ($vmid) = @_;
    print "  [pre-stop] 下刷脏数据到低速层\n";
    system("$FLASHCACHE_PATH/flashcache_flush $FLASHCACHE_DEV");
}

sub post_stop {
    my ($vmid) = @_;
    print "  [post-stop] 导出缓存块列表并翻译\n";

    my $blocks_file = "$EXPORT_DIR/vm$vmid-cached-blocks.json";
    system("$FLASHCACHE_PATH/flashcache_export $FLASHCACHE_DEV $blocks_file");
    print "  [post-stop] 已导出块列表到 $blocks_file\n";

    my $blockmap_file = "$EXPORT_DIR/vm$vmid-blockmap.json";
    if (-d $FLASHCACHE_MOUNT) {
        system("$FLASHCACHE_PATH/flashcache_blockmap $blocks_file $FLASHCACHE_MOUNT $blockmap_file");
        print "  [post-stop] 已翻译块→文件到 $blockmap_file\n";
    } else {
        print "  [post-stop] 挂载点 $FLASHCACHE_MOUNT 不存在，跳过翻译\n";
    }
}
