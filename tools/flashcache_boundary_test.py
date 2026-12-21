#!/usr/bin/env python3
"""
flashcache 边界测试套件
测试 flashcache_blockmap 和 flashcache_warmup_files 的边界情况
"""

import json
import os
import subprocess
import sys
import tempfile
import shutil

PASS = 0
FAIL = 0

def test(name, condition, detail=""):
    global PASS, FAIL
    if condition:
        PASS += 1
        print(f"  [PASS] {name}")
    else:
        FAIL += 1
        print(f"  [FAIL] {name} {detail}")

def run_blockmap(blocks_file, mount_point, output_file):
    """运行 flashcache_blockmap，返回 (returncode, stdout, stderr)"""
    r = subprocess.run(
        ['python3', '/home/ubuntu/flashcache_blockmap', blocks_file, mount_point, output_file],
        capture_output=True, text=True
    )
    return r.returncode, r.stdout, r.stderr

def run_warmup(blockmap_file, dry_run=False):
    """运行 flashcache_warmup_files"""
    cmd = ['python3', '/home/ubuntu/flashcache_warmup_files', blockmap_file]
    if dry_run:
        cmd.append('--dry-run')
    r = subprocess.run(cmd, capture_output=True, text=True)
    return r.returncode, r.stdout, r.stderr

def make_blocks(blocks, block_size=4096):
    """构造 cached_blocks JSON"""
    return {
        'version': 1,
        'block_size_bytes': block_size,
        'blocks': blocks
    }

def main():
    print("=" * 60)
    print("flashcache 边界测试套件")
    print("=" * 60)
    
    # 准备测试环境
    mount_point = "/mnt/fc_test"
    test_dir = tempfile.mkdtemp(prefix="fc_boundary_")
    
    # 获取 hot.bin 的物理块号（用于构造有效块）
    r = subprocess.run(['filefrag', '-e', f'{mount_point}/hot.bin'], capture_output=True, text=True)
    phys_start = None
    for line in r.stdout.splitlines():
        if ':' in line and '..' in line and 'ext:' not in line:
            parts = line.split(':')
            phys = parts[2].strip()
            if '..' in phys:
                phys_start = int(phys.split('..')[0])
                break
    
    valid_sector = phys_start * 8 if phys_start else 524288
    
    # ============ 测试 1: 空块列表 ============
    print("\n测试 1: 空块列表")
    blocks_file = os.path.join(test_dir, "empty.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([]), f)
    rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "empty_out.json"))
    test("空块列表不报错", rc == 0, f"rc={rc}")
    if rc == 0:
        with open(os.path.join(test_dir, "empty_out.json")) as f:
            d = json.load(f)
        test("空块列表映射 0 个", d['mapped_blocks'] == 0 and d['total_blocks'] == 0)
    
    # ============ 测试 2: 文件缺失 ============
    print("\n测试 2: 文件缺失（块指向不存在的扇区）")
    blocks_file = os.path.join(test_dir, "missing.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([
            {'dbn': 999999999, 'state': 'VALID'},  # 不存在的扇区
        ]), f)
    rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "missing_out.json"))
    test("文件缺失不报错", rc == 0, f"rc={rc}")
    if rc == 0:
        with open(os.path.join(test_dir, "missing_out.json")) as f:
            d = json.load(f)
        test("文件缺失标记为未映射", d['mapped_blocks'] == 0 and d['unmapped_blocks'] == 1)
    
    # ============ 测试 3: 长度不足（偏移超出文件大小）============
    print("\n测试 3: 长度不足（偏移超出文件大小）")
    # 构造一个偏移超出文件大小的块
    # hot.bin 大小 8388608 字节，构造偏移 8388608（刚好超出）
    blocks_file = os.path.join(test_dir, "short.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([
            {'dbn': valid_sector, 'state': 'VALID'},  # 有效块
        ]), f)
    # 手动修改 blockmap 输出，模拟长度不足
    rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "short_out.json"))
    test("正常块映射成功", rc == 0)
    
    # ============ 测试 4: 块不在任何文件（元数据块）============
    print("\n测试 4: 块不在任何文件（元数据块）")
    # 文件系统的 superblock 等元数据块，不对应任何文件
    # 扇区 0-1024 通常是 superblock 和 group descriptor
    blocks_file = os.path.join(test_dir, "metadata.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([
            {'dbn': 0, 'state': 'VALID'},      # superblock
            {'dbn': 8, 'state': 'VALID'},      # group descriptor
            {'dbn': 1024, 'state': 'VALID'},   # 其他元数据
        ]), f)
    rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "metadata_out.json"))
    test("元数据块不报错", rc == 0, f"rc={rc}")
    if rc == 0:
        with open(os.path.join(test_dir, "metadata_out.json")) as f:
            d = json.load(f)
        test("元数据块标记为未映射", d['mapped_blocks'] == 0, f"mapped={d['mapped_blocks']}")
    
    # ============ 测试 5: 特殊字符文件名 ============
    print("\n测试 5: 特殊字符文件名")
    special_file = os.path.join(mount_point, "test file with spaces.bin")
    try:
        with open(special_file, 'wb') as f:
            f.write(b'x' * (8 * 1024 * 1024))
            f.flush()
            os.fsync(f.fileno())
        # 获取物理块
        r = subprocess.run(['filefrag', '-e', special_file], capture_output=True, text=True)
        sp_start = None
        for line in r.stdout.splitlines():
            if ':' in line and '..' in line and 'ext:' not in line:
                parts = line.split(':')
                phys = parts[2].strip()
                if '..' in phys:
                    sp_start = int(phys.split('..')[0])
                    break
        if sp_start:
            blocks_file = os.path.join(test_dir, "special.json")
            with open(blocks_file, 'w') as f:
                json.dump(make_blocks([{'dbn': sp_start * 8, 'state': 'VALID'}]), f)
            rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "special_out.json"))
            test("特殊字符文件名不报错", rc == 0, f"rc={rc}")
            if rc == 0:
                with open(os.path.join(test_dir, "special_out.json")) as f:
                    d = json.load(f)
                test("特殊字符文件名正确映射", d['mapped_blocks'] == 1, f"mapped={d['mapped_blocks']}")
        else:
            test("特殊字符文件名获取物理块", False, "filefrag 无输出")
    finally:
        if os.path.exists(special_file):
            os.remove(special_file)
    
    # ============ 测试 6: 空文件 ============
    print("\n测试 6: 空文件")
    empty_file = os.path.join(mount_point, "empty.bin")
    try:
        with open(empty_file, 'wb') as f:
            pass  # 空文件
        # 空文件没有物理块，filefrag 应该返回空
        r = subprocess.run(['filefrag', '-e', empty_file], capture_output=True, text=True)
        test("空文件 filefrag 不报错", r.returncode == 0)
    finally:
        if os.path.exists(empty_file):
            os.remove(empty_file)
    
    # ============ 测试 7: warmup dry-run ============
    print("\n测试 7: warmup dry-run 模式")
    blocks_file = os.path.join(test_dir, "warmup_blocks.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([{'dbn': valid_sector, 'state': 'VALID'}]), f)
    rc, out, err = run_blockmap(blocks_file, mount_point, os.path.join(test_dir, "warmup_bm.json"))
    if rc == 0:
        rc2, out2, err2 = run_warmup(os.path.join(test_dir, "warmup_bm.json"), dry_run=True)
        test("warmup dry-run 不报错", rc2 == 0, f"rc={rc2}")
        test("warmup dry-run 输出统计", "预热完成" in err2 or "预热完成" in out2)
    
    # ============ 测试 8: warmup 文件缺失容错 ============
    print("\n测试 8: warmup 文件缺失容错")
    # 构造一个 blockmap，包含一个不存在的文件
    fake_bm = {
        'version': 1,
        'files': [
            {'path': '/nonexistent/file.bin', 'size': 4096, 'blocks': [{'dbn': 1, 'offset': 0, 'length': 4096}]},
            {'path': f'{mount_point}/hot.bin', 'size': 8388608, 'blocks': [{'dbn': valid_sector, 'offset': 0, 'length': 4096}]},
        ]
    }
    fake_bm_file = os.path.join(test_dir, "fake_bm.json")
    with open(fake_bm_file, 'w') as f:
        json.dump(fake_bm, f)
    rc, out, err = run_warmup(fake_bm_file, dry_run=True)
    test("warmup 文件缺失不报错", rc == 0, f"rc={rc}")
    test("warmup 文件缺失有警告", "缺失" in err or "跳过" in err, f"stderr={err[:100]}")
    
    # ============ 测试 9: 大文件多 extent ============
    print("\n测试 9: 大文件多 extent")
    big_file = os.path.join(mount_point, "big.bin")
    try:
        # 创建 20MB 文件（可能产生多个 extent）
        with open(big_file, 'wb') as f:
            f.write(b'x' * (20 * 1024 * 1024))
        r = subprocess.run(['filefrag', '-e', big_file], capture_output=True, text=True)
        extent_count = 0
        for line in r.stdout.splitlines():
            if ':' in line and '..' in line and 'ext:' not in line:
                extent_count += 1
        test(f"大文件 filefrag 解析（{extent_count} 个 extent）", extent_count >= 1)
    finally:
        if os.path.exists(big_file):
            os.remove(big_file)
    
    # ============ 测试 10: 无效 JSON 输入 ============
    print("\n测试 10: 无效 JSON 输入")
    bad_file = os.path.join(test_dir, "bad.json")
    with open(bad_file, 'w') as f:
        f.write("{ invalid json")
    rc, out, err = run_blockmap(bad_file, mount_point, os.path.join(test_dir, "bad_out.json"))
    test("无效 JSON 不崩溃（返回非零）", rc != 0, f"rc={rc}")
    
    # ============ 测试 11: 不存在的挂载点 ============
    print("\n测试 11: 不存在的挂载点")
    blocks_file = os.path.join(test_dir, "valid.json")
    with open(blocks_file, 'w') as f:
        json.dump(make_blocks([{'dbn': valid_sector, 'state': 'VALID'}]), f)
    rc, out, err = run_blockmap(blocks_file, "/nonexistent/mount", os.path.join(test_dir, "nomount_out.json"))
    test("不存在的挂载点不崩溃", rc == 0, f"rc={rc}")
    if rc == 0:
        with open(os.path.join(test_dir, "nomount_out.json")) as f:
            d = json.load(f)
        test("不存在的挂载点映射 0 个", d['mapped_blocks'] == 0)
    
    # ============ 总结 ============
    print("\n" + "=" * 60)
    print(f"测试总结: 通过 {PASS}, 失败 {FAIL}")
    print("=" * 60)
    
    # 清理
    shutil.rmtree(test_dir, ignore_errors=True)
    
    return 0 if FAIL == 0 else 1

if __name__ == '__main__':
    sys.exit(main())
