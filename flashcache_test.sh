#!/bin/bash
# =============================================================================
# flashcache 功能测试套件 (现代化测试)
# 目标: 验证 flashcache 在 Linux 7.0 内核上的移植正确性
# =============================================================================

set -u

# ---- 配置 ----
FLASHCACHE_DIR="/tmp/flashcache/src/utils"
CACHE_DEV="/dev/loop1"
BACKING_DEV="/dev/loop0"
DM_NAME="cachedev"
DM_PATH="/dev/mapper/${DM_NAME}"
PASS_COUNT=0
FAIL_COUNT=0
TOTAL_COUNT=0

# ---- 颜色 ----
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

test_header() {
    echo ""
    echo "=============================================================="
    echo "  $1"
    echo "=============================================================="
}

test_case() {
    TOTAL_COUNT=$((TOTAL_COUNT + 1))
    local name="$1"
    local result="$2"
    local detail="$3"
    if [ "$result" = "PASS" ]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        echo -e "${GREEN}[PASS]${NC} $name"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        echo -e "${RED}[FAIL]${NC} $name"
        if [ -n "$detail" ]; then
            echo -e "       ${RED}-> $detail${NC}"
        fi
    fi
}

# ---- 完整清理 ----
cleanup_flashcache() {
    sudo dmsetup remove ${DM_NAME} 2>/dev/null
    sleep 1
    sudo ${FLASHCACHE_DIR}/flashcache_destroy ${CACHE_DEV} 2>/dev/null
    sleep 1
    sudo dd if=/dev/zero of=${BACKING_DEV} bs=1M count=2048 status=none 2>/dev/null
    sleep 1
}

# =============================================================================
# 测试 1: 模块加载验证
# =============================================================================
test_header "测试 1: 模块加载验证"

if lsmod | grep -q flashcache; then
    test_case "flashcache 模块已加载" "PASS" ""
else
    test_case "flashcache 模块已加载" "FAIL" "模块未加载"
fi

# =============================================================================
# 测试 2: writeback 模式 - 数据完整性
# =============================================================================
test_header "测试 2: writeback 模式 - 数据完整性"

cleanup_flashcache
sudo ${FLASHCACHE_DIR}/flashcache_create -p back -b 4k -s 512m ${DM_NAME} ${CACHE_DEV} ${BACKING_DEV} > /dev/null 2>&1

if [ -b "${DM_PATH}" ]; then
    test_case "writeback 卷创建成功" "PASS" ""
else
    test_case "writeback 卷创建成功" "FAIL" "设备未创建"
fi

# 2.1 写入已知数据并读回
echo "test-pattern-$(date +%s)-$(hostname)" | sudo dd of=${DM_PATH} bs=512 count=1 conv=fsync 2>/dev/null
READBACK=$(sudo dd if=${DM_PATH} bs=512 count=1 2>/dev/null | tr -d '\0' | head -c 200)
if echo "$READBACK" | grep -q "test-pattern"; then
    test_case "写入数据读回一致" "PASS" ""
else
    test_case "写入数据读回一致" "FAIL" "读回数据: $READBACK"
fi

# 2.2 大块随机数据完整性 (md5 校验)
test_header "测试 2.2: 大块数据完整性 (md5 校验)"
sudo dd if=/dev/urandom of=/tmp/fc_test_random.bin bs=1M count=50 status=none
ORIG_MD5=$(md5sum /tmp/fc_test_random.bin | awk '{print $1}')
sudo dd if=/tmp/fc_test_random.bin of=${DM_PATH} bs=1M count=50 conv=fsync status=none 2>/dev/null
sudo dd if=${DM_PATH} of=/tmp/fc_test_readback.bin bs=1M count=50 status=none 2>/dev/null
READ_MD5=$(md5sum /tmp/fc_test_readback.bin | awk '{print $1}')
if [ "$ORIG_MD5" = "$READ_MD5" ]; then
    test_case "50MB 随机数据 md5 校验一致" "PASS" ""
else
    test_case "50MB 随机数据 md5 校验一致" "FAIL" "原: $ORIG_MD5 读: $READ_MD5"
fi

# =============================================================================
# 测试 3: 缓存命中率验证
# =============================================================================
test_header "测试 3: 缓存命中率验证"

sudo dmsetup message ${DM_NAME} 0 zero_stats 2>/dev/null

sudo dd if=${DM_PATH} of=/dev/null bs=1M count=50 status=none 2>/dev/null
STATS_COLD=$(sudo dmsetup status ${DM_NAME} 2>/dev/null)
COLD_HITS=$(echo "$STATS_COLD" | grep -oP 'read hits\(\K[0-9]+' | head -1)
COLD_HITS=${COLD_HITS:-0}

sudo dd if=${DM_PATH} of=/dev/null bs=1M count=50 status=none 2>/dev/null
STATS_HOT=$(sudo dmsetup status ${DM_NAME} 2>/dev/null)
HOT_HITS=$(echo "$STATS_HOT" | grep -oP 'read hits\(\K[0-9]+' | head -1)
HOT_HITS=${HOT_HITS:-0}

if [ "$HOT_HITS" -gt "$COLD_HITS" ]; then
    test_case "热缓存命中率提升 (冷:$COLD_HITS -> 热:$HOT_HITS)" "PASS" ""
else
    test_case "热缓存命中率提升" "FAIL" "冷:$COLD_HITS 热:$HOT_HITS"
fi

# =============================================================================
# 测试 4: 三种缓存模式对比
# =============================================================================
test_header "测试 4: 三种缓存模式功能验证"

for MODE in thru around back; do
    cleanup_flashcache
    case $MODE in
        thru) MODE_NAME="writethrough";;
        around) MODE_NAME="writearound";;
        back) MODE_NAME="writeback";;
    esac
    sudo ${FLASHCACHE_DIR}/flashcache_create -p $MODE -b 4k -s 512m ${DM_NAME} ${CACHE_DEV} ${BACKING_DEV} > /dev/null 2>&1
    if [ -b "${DM_PATH}" ]; then
        echo "mode-test-$MODE_NAME" | sudo dd of=${DM_PATH} bs=512 count=1 conv=fsync 2>/dev/null
        RB=$(sudo dd if=${DM_PATH} bs=512 count=1 2>/dev/null | tr -d '\0' | head -c 100)
        if echo "$RB" | grep -q "mode-test"; then
            test_case "$MODE_NAME 模式读写正常" "PASS" ""
        else
            test_case "$MODE_NAME 模式读写正常" "FAIL" "读回: $RB"
        fi
    else
        test_case "$MODE_NAME 模式卷创建" "FAIL" "设备未创建"
    fi
done

# =============================================================================
# 测试 5: writeback 持久化测试
# =============================================================================
test_header "测试 5: writeback 持久化测试"

cleanup_flashcache
sudo ${FLASHCACHE_DIR}/flashcache_create -p back -b 4k -s 512m ${DM_NAME} ${CACHE_DEV} ${BACKING_DEV} > /dev/null 2>&1
echo "persist-test-data-$(date +%s)" | sudo dd of=${DM_PATH} bs=512 count=1 conv=fsync 2>/dev/null
PERSIST_DATA=$(sudo dd if=${DM_PATH} bs=512 count=1 2>/dev/null | tr -d '\0' | head -c 100)

sudo dmsetup remove ${DM_NAME} 2>/dev/null
sleep 2

sudo ${FLASHCACHE_DIR}/flashcache_load ${CACHE_DEV} ${DM_NAME} > /dev/null 2>&1
if [ -b "${DM_PATH}" ]; then
    RELOAD_DATA=$(sudo dd if=${DM_PATH} bs=512 count=1 2>/dev/null | tr -d '\0' | head -c 100)
    if [ "$PERSIST_DATA" = "$RELOAD_DATA" ]; then
        test_case "writeback 卷重载后数据保留" "PASS" ""
    else
        test_case "writeback 卷重载后数据保留" "FAIL" "原: $PERSIST_DATA 重载: $RELOAD_DATA"
    fi
else
    test_case "writeback 卷重载" "FAIL" "flashcache_load 失败"
fi

# =============================================================================
# 测试 6: fio 性能基准
# =============================================================================
test_header "测试 6: fio 性能基准测试"

cleanup_flashcache
sudo ${FLASHCACHE_DIR}/flashcache_create -p back -b 4k -s 512m ${DM_NAME} ${CACHE_DEV} ${BACKING_DEV} > /dev/null 2>&1

# 用 fio 的 terse 输出格式（更易解析，避免 JSON 引号问题）
FIO_TERSE=$(sudo fio --name=randread --filename=${DM_PATH} --rw=randread --bs=4k --size=200m --numjobs=1 --iodepth=16 --runtime=10 --time_based --output-format=terse 2>/dev/null | tail -1)
# terse 格式: 用分号分隔，第 8 列是 read IOPS，第 7 列是 read bandwidth (KB/s)
if [ -n "$FIO_TERSE" ]; then
    IOPS=$(echo "$FIO_TERSE" | awk -F';' '{print $8}')
    BW_KB=$(echo "$FIO_TERSE" | awk -F';' '{print $7}')
    BW_MB=$((BW_KB / 1024))
    if [ -n "$IOPS" ] && [ "$IOPS" -gt 0 ] 2>/dev/null; then
        test_case "fio 随机读 IOPS=${IOPS}, 带宽=${BW_MB}MB/s" "PASS" ""
    else
        test_case "fio 随机读测试" "FAIL" "IOPS 解析失败: $FIO_TERSE"
    fi
else
    test_case "fio 随机读测试" "FAIL" "fio 无输出"
fi

# =============================================================================
# 测试总结
# =============================================================================
test_header "测试总结"
echo ""
echo "  总计: ${TOTAL_COUNT} 个测试"
echo -e "  ${GREEN}通过: ${PASS_COUNT}${NC}"
echo -e "  ${RED}失败: ${FAIL_COUNT}${NC}"
echo ""
if [ "$FAIL_COUNT" -eq 0 ]; then
    echo -e "${GREEN}✓ 所有测试通过${NC}"
    exit 0
else
    echo -e "${RED}✗ 有 ${FAIL_COUNT} 个测试失败${NC}"
    exit 1
fi
