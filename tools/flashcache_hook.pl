#!/usr/bin/perl
# flashcache_hook.pl - Proxmox VE hookscript for flashcache 分层缓存自动化
#
# 功能:
#   pre-start  → 加载缓存 + 预热（降低缓存预热时间）
#   post-start → 记录状态
#   pre-stop   → 下刷脏数据到低速层
#   post-stop  → 导出缓存块列表（供下次/其他主机预热）
#
# 配置:
#   qm set <vmid> --hookscript local:snippets/flashcache_hook.pl
#
# 环境变量（在脚本顶部配置）:
#   FLASHCACHE_DEV   - flashcache 缓存卷名（如 cachedev）
#   FLASHCACHE_PATH  - flashcache 工具目录
#   WARMUP_LIST      - 预热列表文件路径（可选，默认自动查找）

use strict;
use warnings;

# ===== 配置区 =====
my $FLASHCACHE_DEV = $ENV{FLASHCACHE_DEV} || "cachedev";
my $FLASHCACHE_PATH = $ENV{FLASHCACHE_PATH} || "/usr/local/bin";
my $EXPORT_DIR = $ENV{EXPORT_DIR} || "/var/lib/flashcache";
my $WARMUP_LIST = $ENV{WARMUP_LIST} || "";

# ===== 主逻辑 =====
my $vmid = shift;
my $phase = shift;

print "FLASHCACHE HOOK: vmid=$vmid phase=$phase\n";

# 确保导出目录存在
mkdir $EXPORT_DIR unless -d $EXPORT_DIR;

if ($phase eq 'pre-start') {
    # 开机前：加载缓存 + 预热
    pre_start($vmid);
} elsif ($phase eq 'post-start') {
    # 开机后：记录状态
    post_start($vmid);
} elsif ($phase eq 'pre-stop') {
    # 关机前：下刷脏数据
    pre_stop($vmid);
} elsif ($phase eq 'post-stop') {
    # 关机后：导出缓存块列表
    post_stop($vmid);
} else {
    die "unknown phase '$phase'\n";
}

exit(0);

# ===== 阶段处理函数 =====

sub pre_start {
    my ($vmid) = @_;
    print "  [pre-start] 准备加载缓存并预热\n";

    # 1. 检查缓存卷是否存在
    my $cache_path = "/dev/mapper/$FLASHCACHE_DEV";
    if (! -b $cache_path) {
        print "  [pre-start] 缓存卷 $FLASHCACHE_DEV 不存在，尝试加载\n";
        # 尝试用 flashcache_load 加载（需要知道缓存设备）
        # 这里需要根据实际配置调整
        system("$FLASHCACHE_PATH/flashcache_load /dev/loop1 $FLASHCACHE_DEV 2>/dev/null");
    }

    # 2. 预热缓存
    my $warmup_file = $WARMUP_LIST;
    if (!$warmup_file) {
        # 自动查找最新的导出列表
        my @files = sort { -M $a <=> -M $b } glob("$EXPORT_DIR/*.json");
        $warmup_file = $files[0] if @files;
    }

    if ($warmup_file && -f $warmup_file) {
        print "  [pre-start] 使用预热列表: $warmup_file\n";
        system("$FLASHCACHE_PATH/flashcache_warmup $cache_path $warmup_file");
    } else {
        print "  [pre-start] 无预热列表，跳过预热\n";
    }
}

sub post_start {
    my ($vmid) = @_;
    print "  [post-start] VM $vmid 已启动\n";
    # 记录启动时间
    system("date -u +%Y-%m-%dT%H:%M:%SZ > $EXPORT_DIR/vm$vmid.started");
}

sub pre_stop {
    my ($vmid) = @_;
    print "  [pre-stop] 下刷脏数据到低速层\n";
    system("$FLASHCACHE_PATH/flashcache_flush $FLASHCACHE_DEV");
}

sub post_stop {
    my ($vmid) = @_;
    print "  [post-stop] 导出缓存块列表\n";
    my $export_file = "$EXPORT_DIR/vm$vmid-cached-blocks.json";
    system("$FLASHCACHE_PATH/flashcache_export $FLASHCACHE_DEV $export_file");
    print "  [post-stop] 已导出到 $export_file\n";
}
