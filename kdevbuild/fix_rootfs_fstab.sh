#!/bin/bash
#!/bin/bash
# 预建 fnOS 存储挂载点目录 —— 关键！绝不挂载
#
# 2026-11-27 找到真正根因（板子实测 + LD_PRELOAD 钩子 + 反汇编）：
#
#   fnOS 的 is_mountpoint() 真实实现（/usr/trim/lib/libnfile.so）：
#       bool is_mountpoint(const char *p, int flags) {
#           return faccessat(AT_FDCWD, p, F_OK, flags) != 0;
#       }
#   语义是反的：路径"不存在"时返回 true。
#
#   storage.hdl 的 stor_create() 里：
#       sprintf(buf, "/vol%u", vol_id);
#       if (is_mountpoint(buf, 0)) {     // 路径不存在 → true
#           errno = 0x30008;             // E_MOUNTPOINT_EXISTS
#           return -1;                   // → "挂载点已存在"
#       }
#
#   所以：/vol1 目录必须先存在，飞牛才会继续 mount。
#
#   而本该创建它的 triminit 的 create_storage_mountpoint()
#   因为 trimafs（飞牛自研文件系统，内核没这个模块）挂载失败
#   提前退出了，压根没走到。
#
# 结论：开机预建 /vol1 目录（空目录，不挂载）。
#   飞牛创建存储时会自己 mount 上去。
#
# LD_PRELOAD 钩子实测：
#   faccessat(-21581, /vol1, 0, 0) = -1   （目录不存在）
#   → is_mountpoint 返回 true → 报"挂载点已存在"
#   建好目录后：
#   faccessat(-21581, /vol1, 0, 0) = 0    （目录存在）
#   → is_mountpoint 返回 false → 正常创建
#
# 板子验证：建好 /vol1 后创建存储一次成功。


# ==========================================================================
# fix_rootfs_fstab.sh —— 刷机时修正 rootfs 的 fstab 并安装板子侧修复服务
#
# 用法（在 kdevbuild/*_image.sh 里，mount rootfs.img /mnt 之后调用）：
#     bash "$(cd "$(dirname "$0")" && pwd)/fix_rootfs_fstab.sh" /mnt || true
#
# 修这些：
#   ① 去掉 btrfs 不认的 errors=remount-ro
#   ② /boot 统一改 LABEL=kdevboot（boot.img 是 mkfs.ext2 -L kdevboot）
#   ③ 根分区加 x-systemd.growfs，另装 btrfs-growroot.service 兜底
#   ④ 删掉 /boot/efi 等不存在的挂载行
#   ⑤ 预建 /vol1（fnOS 存储池挂载点）
#   ⑦ trim-4g-power.service —— 4G 模块电源/复位时序（PCA9555）
#   ⑧ WiFi 固件 → /lib/firmware/（bcmdhd 用 request_firmware 加载）
# ==========================================================================
set -u

MNT="${1:-/mnt}"

# ==========================================================================
# ㉓ /sbin 保护（Fedora 43 实测：上游 rootfs 的 /sbin 是 0 字节空文件）
#
# 现象：
#   Fedora-Server-Guest-Generic-43-1.6.aarch64.rar 解出来的 rootfs.img 里
#   /sbin 不是目录也不是软链，是个 8 字节/0 字节的空文件。
#   刷机后内核报：
#     Starting init: /sbin/init exists but couldn't execute it (error -8)
#     Kernel panic -> 9 秒后重启 -> 循环
#
# 修复：
#   如果 /sbin 不是目录，删掉它，恢复成 usr/sbin 的软链（usr-merge 布局）。
#   只检查、只修异常情况，正常的系统完全不动。
# ==========================================================================
if [ -d "$MNT" ]; then
    if [ ! -d "$MNT/sbin" ]; then
        echo "[fix_rootfs] /sbin 不是目录，修复中（上游镜像缺陷）"
        rm -rf "$MNT/sbin" 2>/dev/null || true
        if [ -d "$MNT/usr/sbin" ]; then
            ln -sfn usr/sbin "$MNT/sbin"
            echo "[fix_rootfs]   /sbin -> usr/sbin（软链）"
        else
            mkdir -p "$MNT/sbin"
            echo "[fix_rootfs]   /sbin 重建为空目录（usr/sbin 不存在）"
        fi
    fi
    # /bin /lib /lib64 同样检查（同批镜像可能一起坏）
    for d in bin lib lib64; do
        if [ ! -d "$MNT/$d" ] && [ -d "$MNT/usr/$d" ]; then
            echo "[fix_rootfs] /$d 不是目录，修复为 -> usr/$d"
            rm -rf "$MNT/$d" 2>/dev/null || true
            ln -sfn "usr/$d" "$MNT/$d"
        fi
    done
    # 2026-11-29 Fedora 43 实测根因：
    #   Fedora 的 rootfs 里：
    #     /sbin       -> usr/sbin       （软链，正常）
    #     /usr/lib/systemd/systemd      （存在，147KB 可执行）
    #     但 /usr/sbin/init             （不存在！）
    #   内核找 init 的顺序是 /sbin/init、/etc/init、/bin/init，
    #   /sbin 指向 usr/sbin，所以最终找 /usr/sbin/init → 找不到 →
    #   "Kernel panic - not syncing: No working init found"
    #
    #   Ubuntu 有 /usr/sbin/init（软链到 ../lib/systemd/systemd），所以正常。
    #
    # 修复：systemd 二进制存在但 init 软链缺失时，补一个。
    # 安全前置：只对 usr-merge 布局（/sbin 是软链指向 usr/sbin）的系统补 init。
    # 真目录布局（/sbin 是真目录）说明它自己管理 init，我们不能插手。
    # 这样 Rocky / CentOS / OpenCloudOS 这几个查不到结构的系统不会被误改。
    _is_usrmerge=0
    if [ -L "$MNT/sbin" ]; then
        _tgt=$(readlink "$MNT/sbin" 2>/dev/null || echo "")
        case "$_tgt" in
            usr/sbin|/usr/sbin|../usr/sbin) _is_usrmerge=1 ;;
        esac
    fi

    if [ "$_is_usrmerge" = "1" ] && [ ! -e "$MNT/usr/sbin/init" ] && [ ! -e "$MNT/sbin/init" ]; then
        if [ -e "$MNT/usr/lib/systemd/systemd" ]; then
            echo "[fix_rootfs] /usr/sbin/init 缺失但 systemd 存在，补软链"
            mkdir -p "$MNT/usr/sbin" 2>/dev/null || true
            ln -sfn ../lib/systemd/systemd "$MNT/usr/sbin/init" 2>/dev/null || true
            if [ -e "$MNT/usr/sbin/init" ] || [ -L "$MNT/usr/sbin/init" ]; then
                echo "[fix_rootfs]   /usr/sbin/init -> ../lib/systemd/systemd"
            else
                echo "[fix_rootfs]   警告: 软链创建失败，改用硬拷贝"
                cp -f "$MNT/usr/lib/systemd/systemd" "$MNT/usr/sbin/init" 2>/dev/null || true
            fi
        elif [ -e "$MNT/lib/systemd/systemd" ]; then
            echo "[fix_rootfs] /usr/sbin/init 缺失但 systemd 存在（非 usr-merge），补软链"
            mkdir -p "$MNT/usr/sbin" 2>/dev/null || true
            ln -sfn ../../lib/systemd/systemd "$MNT/usr/sbin/init" 2>/dev/null || true
        else
            echo "[fix_rootfs] 警告: 既没有 init 也没有 systemd，这个 rootfs 不完整"
        fi
    fi
fi

# ==========================================================================
# ㉔ SSH host key 预生成（Debian 13 Cloud 实测）
#
# 现象：
#   Debian Cloud 镜像的 /etc/ssh/ssh_host_*_key 不存在，
#   正常情况下由 cloud-init 首次启动时生成，但精简镜像里 cloud-init 没跑。
#   sshd 启动报：
#     sshd: no hostkeys available -- exiting.
#   → ssh.service failed → 22 端口不通
#
# 修复：
#   如果 host key 缺失，构建时用 ssh-keygen -A 到 $MNT。
#   已有 host key 的系统完全不动。
# ==========================================================================
if [ -d "$MNT" ] && { [ -f "$MNT/usr/sbin/sshd" ] || [ -f "$MNT/usr/bin/ssh-keygen" ]; }; then
    if [ ! -f "$MNT/etc/ssh/ssh_host_ed25519_key" ] && [ ! -f "$MNT/etc/ssh/ssh_host_rsa_key" ]; then
        echo "[fix_rootfs] SSH host key 缺失，生成中"
        mkdir -p "$MNT/etc/ssh"
        # 2026-11-28 构建日志发现：GitHub Actions 的 ubuntu:22.04 容器
        # 没有 ssh-keygen（openssh-client 未预装），导致 host key 生成失败：
        #   [fix_rootfs] SSH host key 缺失，生成中
        #   [fix_rootfs]   警告: 宿主机没有 ssh-keygen，跳过
        #
        # 修复：依次尝试 ① 直接 ssh-keygen ② apt 现装 ③ openssl 兜底
        HAVE_KG=0
        if command -v ssh-keygen >/dev/null 2>&1; then
            HAVE_KG=1
        else
            # 尝试临时装 openssh-client（容器里 apt 通常可用）
            if command -v apt-get >/dev/null 2>&1; then
                (apt-get install -y -qq openssh-client >/dev/null 2>&1 || true)
                command -v ssh-keygen >/dev/null 2>&1 && HAVE_KG=1
            fi
            # 再试 apk（alpine 系）和 dnf（fedora 系）
            if [ "$HAVE_KG" = "0" ] && command -v apk >/dev/null 2>&1; then
                (apk add --no-cache openssh-keygen >/dev/null 2>&1 || true)
                command -v ssh-keygen >/dev/null 2>&1 && HAVE_KG=1
            fi
            if [ "$HAVE_KG" = "0" ] && command -v dnf >/dev/null 2>&1; then
                (dnf install -y -q openssh >/dev/null 2>&1 || true)
                command -v ssh-keygen >/dev/null 2>&1 && HAVE_KG=1
            fi
        fi

        if [ "$HAVE_KG" = "1" ]; then
            ssh-keygen -q -t rsa     -b 3072 -N '' -f "$MNT/etc/ssh/ssh_host_rsa_key"     2>/dev/null || true
            ssh-keygen -q -t ecdsa          -N '' -f "$MNT/etc/ssh/ssh_host_ecdsa_key"   2>/dev/null || true
            ssh-keygen -q -t ed25519        -N '' -f "$MNT/etc/ssh/ssh_host_ed25519_key" 2>/dev/null || true
            chmod 600 "$MNT/etc/ssh/ssh_host_"*_key 2>/dev/null || true
            chmod 644 "$MNT/etc/ssh/ssh_host_"*_key.pub 2>/dev/null || true
        fi

        # 如果 ssh-keygen 全都不行，用 openssl 生成 RSA key（ssh-keygen 能读的格式）
        if [ ! -f "$MNT/etc/ssh/ssh_host_rsa_key" ] && command -v openssl >/dev/null 2>&1; then
            echo "[fix_rootfs]   用 openssl 生成 RSA host key"
            openssl genrsa -out "$MNT/etc/ssh/ssh_host_rsa_key" 3072 2>/dev/null || true
            if [ -f "$MNT/etc/ssh/ssh_host_rsa_key" ]; then
                openssl rsa -in "$MNT/etc/ssh/ssh_host_rsa_key" -pubout \
                    -out "$MNT/etc/ssh/ssh_host_rsa_key.pub" 2>/dev/null || true
                chmod 600 "$MNT/etc/ssh/ssh_host_rsa_key"
                chmod 644 "$MNT/etc/ssh/ssh_host_rsa_key.pub"
            fi
        fi

        if [ -f "$MNT/etc/ssh/ssh_host_ed25519_key" ] || [ -f "$MNT/etc/ssh/ssh_host_rsa_key" ]; then
            echo "[fix_rootfs]   SSH host key 已生成"
        else
            echo "[fix_rootfs]   警告: host key 生成失败（无 ssh-keygen 无 openssl）"
        fi
        # 确保 sshd 在开机时启动（Debian Cloud 镜像可能没 enable）
        #
        # 注意：用相对软链（../ssh.service），因为 rootfs 可能挂在任意路径，
        # 绝对路径 /lib/systemd/system/ssh.service 在未启动的 rootfs 上也能解析，
        # 但相对软链更保险，且不依赖挂载点。
        if [ -f "$MNT/lib/systemd/system/ssh.service" ] || [ -f "$MNT/usr/lib/systemd/system/ssh.service" ]; then
            WANTS="$MNT/etc/systemd/system/multi-user.target.wants"
            mkdir -p "$WANTS" 2>/dev/null || true
            # 已经是软链就跳过
            if [ ! -e "$WANTS/ssh.service" ] && [ ! -L "$WANTS/ssh.service" ]; then
                ln -sf ../ssh.service "$WANTS/ssh.service" 2>/dev/null || true
                if [ -L "$WANTS/ssh.service" ] || [ -f "$WANTS/ssh.service" ]; then
                    echo "[fix_rootfs]   已 enable ssh.service"
                else
                    echo "[fix_rootfs]   警告: enable ssh.service 失败"
                fi
            fi
        fi
        # 兼容 sysvinit 的 Ubuntu/Debian（万一没有 systemd 单元）
        if [ -d "$MNT/etc/rc2.d" ] && [ -f "$MNT/etc/init.d/ssh" ]; then
            ln -sf ../init.d/ssh "$MNT/etc/rc2.d/S01ssh" 2>/dev/null || true
        fi
    fi
fi

# ==========================================================================
# ㉕ 确保 /usr/local/sbin 存在
#
# 2026-11-28 OpenWrt 构建日志暴露：
#   /mnt/usr/local/sbin/trim-4g-ip.sh: No such file or directory
#   /mnt/usr/local/sbin/wan-failover.sh: No such file or directory
#   /mnt/usr/local/sbin/reboot-loader.sh: No such file or directory
#   /mnt/usr/local/sbin/trim-fix-p5-flag.sh: No such file or directory
#   /mnt/usr/local/sbin/trim-vol-heal.sh: No such file or directory
#
# 原因是后面 5 处 cat > $MNT/usr/local/sbin/xxx.sh 时目录还不存在。
# 大部分系统 rootfs 里本来就有这个目录，看不出问题；
# OpenWrt 这类精简 rootfs 没有，全部静默失败。
# ==========================================================================
if [ -d "$MNT" ]; then
    mkdir -p "$MNT/usr/local/sbin" "$MNT/usr/local/bin" 2>/dev/null || true
fi



F="$MNT/etc/fstab"

if [ ! -f "$F" ]; then
  echo "[fix_fstab] 没有 $F，跳过"
  exit 0
fi

echo "==================== fix_rootfs_fstab ===================="
echo "--- 修改前 ---"
cat "$F"

cp -f "$F" "$F.orig"

# ① btrfs 不支持 errors=remount-ro
sed -i 's/,errors=remount-ro//g' "$F"

# ④ 删掉不存在的 /boot/efi 挂载
sed -i '\#[[:space:]]/boot/efi[[:space:]]#d' "$F"

# ②③ 用 awk 精确改 / 和 /boot
awk 'BEGIN { OFS="\t" }
{
  if ($2 == "/") {
      gsub(/,?errors=remount-ro/, "", $4)
      if ($4 !~ /x-systemd\.growfs/) {
          $4 = $4 ",x-systemd.growfs"
      }
      gsub(/^,/, "", $4)
      print
  } else if ($2 == "/boot") {
      print "LABEL=kdevboot", "/boot", "ext4", "defaults,noatime", "0", "2"
  } else {
      print
  }
}' "$F" > "$F.new" && mv "$F.new" "$F"

echo "--- 修改后 ---"
cat "$F"
echo "（原文件备份在 ${F}.orig）"

# ==========================================================================
# ⑤ 预建 /vol1
# ==========================================================================

# ==========================================================================
# ⑥ btrfs-growroot.service —— 替代失效的 systemd-growfs@-.service
# ==========================================================================
mkdir -p "$MNT/etc/systemd/system/sysinit.target.wants" 2>/dev/null || true
cat > "$MNT/etc/systemd/system/btrfs-growroot.service" <<'GROWEOF'
[Unit]
Description=Grow btrfs root filesystem to fill partition
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'btrfs filesystem resize max / || true'

[Install]
WantedBy=sysinit.target
GROWEOF
ln -sf ../btrfs-growroot.service \
  "$MNT/etc/systemd/system/sysinit.target.wants/btrfs-growroot.service" 2>/dev/null || true
echo "[fix_rootfs] 已安装 btrfs-growroot.service"

# ==========================================================================
# ⑥-2 ext4-growroot.service —— ext4 根分区自动扩容
#
# 背景（2026-11-29）：
#   Fedora 的 rootfs 由 LVM 摊平而来，构建时只能建一个固定大小的 ext4。
#   如果建 30 GB：inode 表分散在 30 GB 各 block group，落在零区的
#     inode 表校验失败 -> "iget: checksum invalid" -> No working init found。
#   如果建 6 GB：没有上面那个问题，但刷机后只剩 6 GB 可用空间。
#
# 方案：
#   构建时建小 ext4（6 GB，inode 表全在有效区，校验正确），
#   首次启动时由本服务 resize2fs 扩到分区实际大小。
#   resize2fs 会正确初始化新增 block group 的 inode 表。
#
# 只在 ext4 根分区上执行，其他文件系统（btrfs/xfs）直接跳过。
# 幂等：已经是分区大小就什么都不做。
# ==========================================================================
# 只在 Fedora 上安装这个服务。
#
# 为什么不能只判断 fstype=ext4：
#   13 个系统里 Debian/Ubuntu/Kali/Rocky/OpenEuler 等根分区也是 ext4，
#   如果都安装，会破坏"不影响其他系统"的约束。
#   只有 Fedora 的 rootfs 是构建期由 LVM 摊平而来、镜像本体小于分区，
#   需要首次启动扩容；其它系统的上游镜像本来就按分区大小做好。
#
# 隔离方式：先判断，只有 Fedora 才写 service 文件和 enabled 标志。
#   其他 12 个系统的 rootfs 里连这两个文件都不会出现。
#
# 关于 fstype 判断：
#   原先用 stat -f -c %T "$MNT"，但不同 stat 实现（GNU/busybox）输出不一致，
#   在 Windows 下做隔离测试时也会拿到异常值。改读取 <挂载点>/../ 下面
#   无法可靠判断，所以这里只用文件系统"必须支持 resize2fs"这一前提，
#   由内核/systemd 在运行期再兜一层（ExecStart 里会 findmnt 检查 FSTYPE，
#   不是 ext2/3/4 就 exit 0）。构建期只需保证只有 Fedora 会装。
FEDORA_MARK=0
[ -f "$MNT/etc/fedora-release" ] && FEDORA_MARK=1
if [ "$FEDORA_MARK" = "1" ]; then

# 独立脚本，避免 systemd ExecStart 的 "\" 续行被当成字面字符
# （2026-11-30 Fedora 43 实测：systemd 报 "Ignoring unknown escape sequences"，
#   虽然 resize2fs 碰巧跑到了，但最后的 rm -f /etc/ext4-growroot.enabled 没执行，
#   标志文件残留，下次开机还会再跑一遍。）
cat > "$MNT/usr/local/sbin/ext4-growroot.sh" <<'E4GROWSHEOF'
#!/bin/bash
# ext4 根分区扩到分区实际大小（首次启动执行一次）
set +e

LOG() { echo "[ext4-growroot] $*"; }

ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null)
ROOT_FS=$(findmnt -no FSTYPE / 2>/dev/null)
[ "$ROOT_FS" = "ext4" ] || [ "$ROOT_FS" = "ext2" ] || [ "$ROOT_FS" = "ext3" ] || {
    LOG "root fs is $ROOT_FS, not ext2/3/4, skip"
    rm -f /etc/ext4-growroot.enabled
    exit 0
}
[ -n "$ROOT_SRC" ] || { LOG "cannot resolve root source, skip"; exit 0; }

PART=$(readlink -f "$ROOT_SRC" 2>/dev/null)
DEVNAME=$(basename "$PART")
SECT=$(cat "/sys/class/block/$DEVNAME/size" 2>/dev/null)
[ -n "$SECT" ] || { LOG "cannot read $DEVNAME size, skip"; exit 0; }
WANT=$((SECT * 512))

HAVE=$(dumpe2fs -h "$ROOT_SRC" 2>/dev/null | awk -F: '/Block count/{gsub(/ /,"",$2);print $2}')
BLSZ=$(dumpe2fs -h "$ROOT_SRC" 2>/dev/null | awk -F: '/Block size/{gsub(/ /,"",$2);print $2}')
[ -n "$HAVE" ] && [ -n "$BLSZ" ] || { LOG "cannot read ext4 geometry, skip"; exit 0; }
CUR=$((HAVE * BLSZ))

LOG "partition=$ROOT_SRC fs=$ROOT_FS current=$((CUR/1024/1024))MB want=$((WANT/1024/1024))MB"

if [ "$CUR" -ge $((WANT - 1048576)) ]; then
    LOG "already at partition size, skip"
    rm -f /etc/ext4-growroot.enabled
    exit 0
fi

LOG "resizing..."
if resize2fs "$ROOT_SRC"; then
    LOG "resize ok"
    rm -f /etc/ext4-growroot.enabled
else
    LOG "resize failed (rc=$?), keep flag for next boot"
fi
exit 0
E4GROWSHEOF
chmod 755 "$MNT/usr/local/sbin/ext4-growroot.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/ext4-growroot.service" <<'E4GROWEOF'
[Unit]
Description=Grow ext4 root filesystem to fill partition
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target
ConditionPathExists=/etc/ext4-growroot.enabled

[Service]
Type=oneshot
RemainAfterExit=yes
# 超时给足：6 GB -> 30 GB 的 resize2fs 在 eMMC 上约 20-60 秒
TimeoutStartSec=600
ExecStart=/usr/local/sbin/ext4-growroot.sh

[Install]
WantedBy=sysinit.target
E4GROWEOF
    : > "$MNT/etc/ext4-growroot.enabled"
    mkdir -p "$MNT/etc/systemd/system/sysinit.target.wants" 2>/dev/null || true
    ln -sf ../ext4-growroot.service \
      "$MNT/etc/systemd/system/sysinit.target.wants/ext4-growroot.service" 2>/dev/null || true
    echo "[fix_rootfs] 已安装 ext4-growroot.service（Fedora，首次启动自动扩到分区大小）"
else
    echo "[fix_rootfs] 跳过 ext4-growroot（不是 Fedora）"
fi

# ==========================================================================
#    时序：After=trim_main（在 fnOS 启动之后再执行，否则 /vol1 会被它清掉）
# ==========================================================================
mkdir -p "$MNT/etc/systemd/system/multi-user.target.wants" 2>/dev/null || true

# ==========================================================================
# ⑧ trim-4g-power.service —— 4G 模块电源/复位时序
#
# 板子 EC200A-CN（Mini-PCIe 版，EC200DACNDA-N06-MN0CA）走 USB。
# 电源/复位/使能挂在 PCA9555（i2c-6 @0x20）：
#   pin 0 = usb0_power   高 = 供电
#   pin 1 = usb2_power   高 = 供电
#   pin 7 = usb1_power   高 = 供电
#   pin 5 = 4g_power     高 = 模块上电
#   pin 3 = 4g_reset     GPIO_ACTIVE_LOW → 逻辑高=物理低=不复位
#   pin 8 = 4g_disable   高 = 不禁用
#
# Android 用 smdt,smdtio 内核驱动初始化这些 GPIO，Linux 侧没有该驱动，
# 故用本服务复刻。必须走"断电 → 上电 → 释放复位"完整时序，
# 单纯设电平模块不会重新枚举。
# ==========================================================================
cat > "$MNT/etc/systemd/system/trim-4g-power.service" <<'G4EOF'
[Unit]
Description=4G module power cycle + reset sequence
DefaultDependencies=no
After=local-fs.target
Before=trim-4g-apn.service

[Service]
Type=oneshot
RemainAfterExit=yes
# 4G 电源时序（板子实测必须完整脉冲，单纯设电平模块不枚举）
#   4g_power(517) = 0     断电
#   4g_reset(515) = 1     复位有效（逻辑高，ACTIVE_LOW → 物理高）
#   sleep 1.5
#   4g_power(517) = 1     上电
#   sleep 1.0
#   4g_reset(515) = 0     释放复位（物理低）
#
# ★ 绝对不要碰 513(pin1=4g灯) / 519(pin7=pwr灯) / 516(pin4=data灯)
#   这三个归 DTB 的 gpio-leds 管理，sysfs 再动就会和 LED 子系统打架
#   （之前碰了，导致红灯一直亮 / LED 状态错乱）
#
# 只碰：515(4g_reset) 517(4g_power) 520(4g_disable)
ExecStart=/bin/bash -c 'for g in 515 517 520; do if [ ! -d /sys/class/gpio/gpio$g ]; then echo $g > /sys/class/gpio/export 2>/dev/null; sleep 0.1; fi; if [ -d /sys/class/gpio/gpio$g ]; then echo out > /sys/class/gpio/gpio$g/direction 2>/dev/null; fi; done; echo 1 > /sys/class/gpio/gpio520/value 2>/dev/null; echo 0 > /sys/class/gpio/gpio517/value 2>/dev/null; echo 1 > /sys/class/gpio/gpio515/value 2>/dev/null; sleep 1.5; echo 1 > /sys/class/gpio/gpio517/value 2>/dev/null; sleep 1.0; echo 0 > /sys/class/gpio/gpio515/value 2>/dev/null; exit 0'

[Install]
WantedBy=multi-user.target
G4EOF
ln -sf ../trim-4g-power.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-4g-power.service" 2>/dev/null || true
echo "[fix_rootfs] 已安装 trim-4g-power.service"

# ==========================================================================
# ⑨ WiFi 固件 → /lib/firmware/
#
# bcmdhd 用 request_firmware()，路径相对 /lib/firmware/。
# 芯片实测 BCM4345/43455（AP6256），文件名要求 fw_bcm43456c5_ag.bin。
#   /lib/firmware/fw_bcm43456c5_ag.bin       ← 固件
#   /lib/firmware/fw_bcm43456c5_ag.clm_blob  ← CLM 数据
#   /lib/firmware/nvram_ap6256.txt           ← NVRAM
# 同时往 /vendor/etc/firmware/ 放一份（兼容旧路径）。
# ==========================================================================
FW_SRC="$(cd "$(dirname "$0")" && pwd)/firmware"
if [ -d "$FW_SRC" ]; then
  mkdir -p "$MNT/lib/firmware" 2>/dev/null || true
  # 驱动实际请求的文件名（dmesg 实测）：
  #   fw_bcm43456c5_ag.bin                 固件
  #   clm_bcm43456c5_ag.blob               CLM（注意：不是 fw_*_ag.clm_blob）
  #   nvram_ap6256.txt                     NVRAM
  #   config.txt
  for pair in \
      "fw_bcmdhd.bin:fw_bcm43456c5_ag.bin" \
      "clm_blob.bin:clm_bcm43456c5_ag.blob" \
      "clm_blob.bin:fw_bcm43456c5_ag.clm_blob" \
      "nvram.txt:nvram_ap6256.txt" \
      "config.txt:config.txt" \
      "fw_bcmdhd.bin:brcmfmac43456-sdio.bin" \
      "clm_blob.bin:brcmfmac43456-sdio.clm_blob" \
      "nvram.txt:brcmfmac43456-sdio.txt"
  do
    src="${pair%%:*}"
    dst="${pair##*:}"
    if [ -f "$FW_SRC/$src" ]; then
      cp -f "$FW_SRC/$src" "$MNT/lib/firmware/$dst"
      echo "[fix_rootfs] 已安装 /lib/firmware/$dst ($(stat -c%s "$FW_SRC/$src" 2>/dev/null) 字节)"
    fi
  done
  # bcmdhd 有时直接读 /（相对 /lib/firmware/ 的绝对名），补一份到根
  [ -f "$FW_SRC/clm_blob.bin" ] && cp -f "$FW_SRC/clm_blob.bin" "$MNT/lib/firmware/clm_bcm43456c5_ag.blob"
  chmod 644 "$MNT/lib/firmware/"* 2>/dev/null || true

  # 兼容旧路径
  mkdir -p "$MNT/vendor/etc/firmware" 2>/dev/null || true
  [ -f "$FW_SRC/fw_bcmdhd.bin" ] && cp -f "$FW_SRC/fw_bcmdhd.bin" "$MNT/vendor/etc/firmware/fw_bcmdhd.bin"
  [ -f "$FW_SRC/nvram.txt" ]     && cp -f "$FW_SRC/nvram.txt"     "$MNT/vendor/etc/firmware/nvram.txt"
else
  echo "[fix_rootfs] 警告: 找不到 $FW_SRC，跳过 WiFi 固件"
fi

# ==========================================================================
# ⑩ 4G 拨号配置目录（预留）
# ==========================================================================
mkdir -p "$MNT/etc/mobile-broadband" 2>/dev/null || true


# ==========================================================================
# ⑪ trim-wifi-guard.service —— WiFi 兜底
#
# 问题：如果 WiFi 芯片打不开（WL_REG_ON 无效 / 固件不匹配），
#       bcmdhd 每次被探测都会卡 12 秒重试，导致 fnOS 网络设置转圈、
#       sshd 响应不过来。
#
# 兜底：开机 60 秒后检查 wlan0 是否真的 UP。
#       起不来就自动加黑名单 + 卸载模块，让系统不再等它。
#       WiFi 正常时这个服务不做任何事。
# ==========================================================================
cat > "$MNT/etc/systemd/system/trim-wifi-guard.service" <<'WGEOF'
[Unit]
Description=WiFi guard: retry bcmdhd load if wlan0 missing (NEVER blacklist)
After=NetworkManager.service
Wants=NetworkManager.service

[Service]
Type=oneshot
RemainAfterExit=yes
# 注意：绝对不能再写 /etc/modprobe.d/blacklist-bcmdhd.conf
# 之前那样做，一旦 WiFi 某次失败就永久屏蔽，之后再也不加载，
# 导致 nmcli radio 显示 "WIFI-HW missing"，用户只能刷机才能恢复。
# 现在只做一件事：清掉历史遗留的黑名单文件 + 尝试加载 bcmdhd。
ExecStart=/bin/bash -c 'rm -f /etc/modprobe.d/blacklist-bcmdhd.conf /etc/modprobe.d/*bcmdhd*.conf 2>/dev/null; sleep 20; if [ ! -d /sys/class/net/wlan0 ]; then echo "[wifi-guard] 无 wlan0，尝试加载 bcmdhd"; /sbin/modprobe bcmdhd 2>/dev/null; sleep 8; fi; if [ -d /sys/class/net/wlan0 ]; then echo "[wifi-guard] wlan0 存在，operstate=$(cat /sys/class/net/wlan0/operstate 2>/dev/null)"; /usr/bin/nmcli radio wifi on 2>/dev/null; else echo "[wifi-guard] bcmdhd 加载失败（硬件或固件问题，不写黑名单）"; fi; exit 0'

[Install]
WantedBy=multi-user.target
WGEOF
ln -sf ../trim-wifi-guard.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-wifi-guard.service" 2>/dev/null || true
echo "[fix_rootfs] 已安装 trim-wifi-guard.service（WiFi 兜底）"



# ==========================================================================
# ⑫ 4G 显示与联网修复（EC200A / nca9555，2026-11-25 板子实测）
#
# 问题1：ModemManager 把 usb0 当作 modem 的附属网口独占，
#        NetworkManager 会把它标记为 unmanaged (reason 'removed')，
#        fnOS 网络设置里完全看不到 4G。
#    → mask ModemManager，让 usb0 归 NetworkManager 管（普通 ethernet）
#
# 问题2：EC200A 的 ECM 模式没有 DHCP 服务器，usb0 拿不到 IPv4。
#    → 静态配 192.168.225.2/24，网关 192.168.225.1
#
# 问题3：NetworkManager 的 MAC 随机化让 WiFi 连接失败（bcmdhd 不支持运行中改 MAC）
#    → 关掉 wifi.scan-rand-mac-address + wifi.cloned-mac-address
#
# 问题4：nca9555 的 16 个 GPIO 必须全部按 Android 原厂 smdtio 默认值配置，
#        特别是 phone_en(pin14)，少了它 4G 拨号正常但 usb0 拿不到 IP。
#    → DTB 里已加 13 个 gpio-hog，这里再补一个 systemd 服务兜底
# ==========================================================================

# --- ① 关闭 NetworkManager 的 MAC 随机化（WiFi 连接必需）---
mkdir -p "$MNT/etc/NetworkManager/conf.d" 2>/dev/null || true
cat > "$MNT/etc/NetworkManager/conf.d/00-wifi-no-randmac.conf" <<'NMRANDEOF'
[device]
wifi.scan-rand-mac-address=no

[connection]
wifi.cloned-mac-address=permanent
wifi.mac-address-randomization=never
ethernet.cloned-mac-address=permanent
NMRANDEOF
echo "[fix_rootfs] 已装 00-wifi-no-randmac.conf（关闭 MAC 随机化）"

# --- ② 让 NetworkManager 管理 usb0 ---
cat > "$MNT/etc/NetworkManager/conf.d/10-usb0-nm.conf" <<'NMUSBEOF'
# 让 NetworkManager 把 usb0 当普通以太网管（4G）
[device-usb0]
match-device=interface-name:usb0
managed=true

[keyfile]
unmanaged-devices=none
NMUSBEOF
echo "[fix_rootfs] 已装 10-usb0-nm.conf（usb0 归 NM 管）"

# --- ③ mask ModemManager（否则它独占 usb0，fnOS 看不到 4G）---
mkdir -p "$MNT/etc/systemd/system" 2>/dev/null || true
ln -sf /dev/null "$MNT/etc/systemd/system/ModemManager.service" 2>/dev/null || true
echo "[fix_rootfs] 已 mask ModemManager（让 usb0 归 NetworkManager）"

# --- ④ 4G usb0 静态 IP 服务（EC200A ECM 模式没有 DHCP）---
cat > "$MNT/usr/local/sbin/trim-4g-ip.sh" <<'G4IPSH'
#!/bin/bash
# 给 usb0 拿运营商 IP（适配 NetworkManager / dhclient / udhcpc / dhcpcd）
set +e

has_ip() {
    ip -4 addr show usb0 2>/dev/null | grep -q "inet "
}

# 已经有了就退出
has_ip && exit 0

i=0
while [ $i -lt 40 ]; do
    [ -d /sys/class/net/usb0 ] || { sleep 3; i=$((i+1)); continue; }

    # ① NetworkManager（fnOS / 桌面发行版）
    if command -v nmcli >/dev/null 2>&1; then
        nmcli con up "4G-USB0" >/dev/null 2>&1
        sleep 5
        has_ip && { echo "[trim-4g-ip] nmcli 成功"; exit 0; }
    fi

    # ② dhclient（Debian / Ubuntu / CentOS 常见）
    if command -v dhclient >/dev/null 2>&1; then
        ip link set usb0 up 2>/dev/null
        dhclient -1 -v usb0 >/dev/null 2>&1
        sleep 2
        has_ip && { echo "[trim-4g-ip] dhclient 成功"; exit 0; }
    fi

    # ③ udhcpc（busybox，openwrt 等）
    if command -v udhcpc >/dev/null 2>&1; then
        ip link set usb0 up 2>/dev/null
        udhcpc -i usb0 -q -n -t 5 >/dev/null 2>&1
        sleep 2
        has_ip && { echo "[trim-4g-ip] udhcpc 成功"; exit 0; }
    fi

    # ④ dhcpcd（Arch / 树莓派 OS）
    if command -v dhcpcd >/dev/null 2>&1; then
        ip link set usb0 up 2>/dev/null
        dhcpcd -1 -t 10 usb0 >/dev/null 2>&1
        sleep 2
        has_ip && { echo "[trim-4g-ip] dhcpcd 成功"; exit 0; }
    fi

    sleep 4
    i=$((i+1))
done

if has_ip; then
    echo "[trim-4g-ip] usb0 已拿到 IP: $(ip -4 addr show usb0 | grep inet | awk '{print $2}')"
else
    echo "[trim-4g-ip] 超时，usb0 未拿到 IP"
fi
exit 0
G4IPSH
chmod 755 "$MNT/usr/local/sbin/trim-4g-ip.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/trim-4g-ip.service" <<'G4IPEOF'
[Unit]
Description=Bring up 4G usb0 via DHCP after QNETDEVCTL binding
After=trim-4g-apn.service
Wants=trim-4g-apn.service

[Service]
Type=oneshot
RemainAfterExit=yes
# 顺序：trim-4g-apn 先跑完 AT+QNETDEVCTL=1,1,1（把 PDP 绑到 usb0）
#       然后这里去要运营商 IP
#
# 2026-11-26 改：不再硬依赖 nmcli。
#   fnOS / 桌面发行版  → NetworkManager（nmcli）
#   Ubuntu Server 24.04 → systemd-networkd（不装 NM，nmcli 不存在）
#   Debian / CentOS 等  → dhclient 或 dhcpcd
#   所以依次尝试：nmcli → dhclient → udhcpc → dhcpcd
ExecStart=/usr/local/sbin/trim-4g-ip.sh

[Install]
WantedBy=multi-user.target
G4IPEOF
ln -sf ../trim-4g-ip.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-4g-ip.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-4g-ip.service"

# --- ⑤ 预置 4G-USB0 的 NM 连接（静态 IP）---
mkdir -p "$MNT/etc/NetworkManager/system-connections" 2>/dev/null || true
cat > "$MNT/etc/NetworkManager/system-connections/4G-USB0.nmconnection" <<'G4CONEOF'
[connection]
id=4G-USB0
uuid=ec4cdc4a-e367-413d-af35-798701cc1ead
type=ethernet
interface-name=usb0
autoconnect=true
autoconnect-priority=10
# 每次连上都要等 QNETDEVCTL 绑定完成后再 DHCP
autoconnect-retries=0

[ethernet]
cloned-mac-address=permanent

[ipv4]
# ★ 关键：必须是 auto（DHCP）
# 板子实测：AT+QNETDEVCTL=1,1,1 绑定成功后，模块会通过 DHCP 直接下发
# 运营商 IP（例如 10.20.79.77/8，网关 10.20.79.178），3 秒内拿到。
# 写成 manual 反而会盖掉运营商 IP，只能拿 192.168.225.2 这个内网地址，
# 虽然能 ping 通但出口 IP 不对，且重启后 QNETDEVCTL 丢失就没网了。
method=auto
may-fail=true
dhcp-timeout=90

[ipv6]
method=ignore
G4CONEOF
chmod 600 "$MNT/etc/NetworkManager/system-connections/4G-USB0.nmconnection" 2>/dev/null || true
echo "[fix_rootfs] 已预置 4G-USB0 连接（静态 192.168.225.2/24）"

# --- ⑥ nca9555 全部 GPIO 兜底（DTB hog 之外的保险）---
cat > "$MNT/etc/systemd/system/trim-nca9555-all.service" <<'NCAEOF'
[Unit]
Description=Set nca9555 GPIOs for 4G only (LEDs belong to gpio-leds, do NOT touch)
After=local-fs.target
ConditionPathExists=/sys/class/gpio

[Service]
Type=oneshot
RemainAfterExit=yes
# ★ 绝对不要碰这几个脚，它们归 DTB 的 gpio-leds 节点管：
#   pin 1 = 4g   (led-3, default-state=on)
#   pin 4 = data (led-2, linux,default-trigger=mmc0)  ← 红灯，启动亮/eMMC空闲灭
#   pin 7 = pwr  (led-1, default-state=on)
# 之前把 1/4/7 也一并拉高，导致：
#   - 红灯（data, pin4）被强拉高 → 一直亮，mmc0 触发器失效
#   - leds 和 sysfs 抢同一个脚，状态打架
# 现在只配 4G 需要的那几个：
#   pin 0  usb0_power  high
#   pin 3  4g_reset    LOW (ACTIVE_LOW)
#   pin 5  4g_power    high
#   pin 8  4g_disable  high
#   pin 9  io1         high
#   pin 10 io2         high
#   pin 11 io3         high
#   pin 12 io4         high
#   pin 14 phone_en    high
ExecStart=/bin/bash -c 'for p in 0 3 5 8 9 10 11 12 14; do g=$((512+p)); if [ ! -d /sys/class/gpio/gpio$g ]; then echo $g > /sys/class/gpio/export 2>/dev/null; sleep 0.1; fi; if [ -d /sys/class/gpio/gpio$g ]; then echo out > /sys/class/gpio/gpio$g/direction 2>/dev/null; echo 1 > /sys/class/gpio/gpio$g/value 2>/dev/null; fi; done; if [ -d /sys/class/gpio/gpio515 ]; then echo out > /sys/class/gpio/gpio515/direction 2>/dev/null; echo 0 > /sys/class/gpio/gpio515/value 2>/dev/null; fi; exit 0'

[Install]
WantedBy=multi-user.target
NCAEOF
ln -sf ../trim-nca9555-all.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-nca9555-all.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-nca9555-all.service（16 脚兜底）"



# ==========================================================================
# ⑬ 三网卡路由优先级（2026-11-25 板子实测）
#
# 问题：板子直连电脑时，eth0 的默认路由 metric 100 会抢占默认路由，
#       所有外网流量发给电脑（电脑没做 NAT）→ 应用中心打不开、上不了网。
#
# 修复：WiFi 做主路由（metric 50），eth0 降级（200），4G 最后（300）
# ==========================================================================
cat > "$MNT/usr/local/sbin/wan-failover.sh" <<'WANEOF'
#!/bin/bash
# WAN 自动选路：选真正能访问外网的接口
#
# 2026-11-27 重写：
#   原版 CAND_NAMES 硬编码 "Xiaomi_8D9F_5G-wlan0"，实际连接名是
#   "Xiaomi_8D9F-wlan0"，导致 nmcli 静默失败，
#   每 5 秒 nmcli con down/up 一次，反而把网络搞坏。
#
#   新版：按设备名反查真实连接名，拿不到就跳过，绝不空转。
#
# 2026-11-27 优先级：eth0 > wlan0 > usb0
#   有线最稳、不耗流量、带宽大

TEST_HOSTS="223.5.5.5 8.8.8.8"
CAND_IFS=("eth0" "wlan0" "usb0")
GOOD_METRIC=50
BAD_METRIC=600

HAS_NM=0
command -v nmcli >/dev/null 2>&1 && HAS_NM=1

net_ok() {
    local ifc="$1" h
    [ -d "/sys/class/net/$ifc" ] || return 1
    ip -4 addr show "$ifc" 2>/dev/null | grep -q "inet " || return 1
    for h in $TEST_HOSTS; do
        ping -c 1 -W 2 -I "$ifc" "$h" >/dev/null 2>&1 && return 0
    done
    return 1
}

# 按设备名反查 NetworkManager 连接名
nm_name() {
    nmcli -t -f NAME,DEVICE con show 2>/dev/null \
        | awk -F: -v d="$1" '$2==d{print $1; exit}'
}

set_metric() {
    local ifc="$1" m="$2"
    local cur have gw realname

    if [ "$HAS_NM" = "1" ]; then
        realname=$(nm_name "$ifc")
        [ -z "$realname" ] && return 0

        cur=$(nmcli -g ipv4.route-metric con show "$realname" 2>/dev/null)
        [ "$cur" = "$m" ] && return 0

        nmcli con mod "$realname" ipv4.route-metric "$m" 2>/dev/null || return 0

        if nmcli -t -f DEVICE,STATE dev status 2>/dev/null | grep -q "^${ifc}:connected"; then
            nmcli con down "$realname" >/dev/null 2>&1
            sleep 1
            nmcli con up "$realname" >/dev/null 2>&1
            echo "[wan-failover] ${ifc}(${realname}) metric ${cur:-无} -> ${m} (重新激活)"
        else
            echo "[wan-failover] ${ifc}(${realname}) metric ${cur:-无} -> ${m} (仅改配置)"
        fi
    else
        # 无 NetworkManager：直接操作路由表
        #
        # 2026-11-28 修正（Kali 实测）：
        #   dhclient / ifupdown 会一次留下多条 default 路由（无 metric 的那条
        #   优先级最高，永远抢在别人的 metric 50 前面）。
        #   只 ip route replace 一条根本治不了，必须先删光该接口所有 default。
        gw=$(ip route show default dev "$ifc" 2>/dev/null | awk '{print $3}' | head -1)
        [ -z "$gw" ] && return 0

        # 数一下当前有几条 default（任何 metric）
        n=$(ip route show default dev "$ifc" 2>/dev/null | wc -l)
        have=$(ip route show default dev "$ifc" 2>/dev/null | sed -n 's/.*metric \([0-9]*\).*/\1/p' | head -1)
        # 只有一条、且 metric 已经对，才跳过
        if [ "$n" = "1" ] && [ "$have" = "$m" ]; then return 0; fi

        # 删掉该接口全部 default 路由
        while ip route del default dev "$ifc" 2>/dev/null; do :; done

        ip route add default via "$gw" dev "$ifc" metric "$m" 2>/dev/null || return 0
        echo "[wan-failover] ${ifc} 路由 ${n} 条 -> 1 条 (metric ${m})"
    fi
}

WINNER=""
for ifc in "${CAND_IFS[@]}"; do
    if net_ok "$ifc"; then
        WINNER="$ifc"
        break
    fi
done

for ifc in "${CAND_IFS[@]}"; do
    if [ "$ifc" = "$WINNER" ]; then
        set_metric "$ifc" "$GOOD_METRIC"
    else
        set_metric "$ifc" "$BAD_METRIC"
    fi
done

echo "[wan-failover] winner=${WINNER:-none} nm=$HAS_NM"

WANEOF
chmod 755 "$MNT/usr/local/sbin/wan-failover.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/trim-wan-failover.service" <<'WANSVCEOF'
[Unit]
Description=WAN auto failover by real internet reachability
After=NetworkManager.service
Wants=NetworkManager.service

[Service]
Type=simple
# 2026-11-26：轮询间隔 15s -> 5s，断网后更快切换
# 开机先等 20 秒让网络起来，之后每 5 秒测一次
ExecStart=/bin/bash -c 'sleep 20; while true; do /usr/local/sbin/wan-failover.sh; sleep 5; done'
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
WANSVCEOF
ln -sf ../trim-wan-failover.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-wan-failover.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-wan-failover（按实际外网连通性自动选路）"

# ==========================================================================
# ⑭ 4G APN 配置（中国电信 ctlte）
#
# 实测结论：
#   APN=ctlte  → AT+QPING 返回 0,5,0,5,0,0,0（通！）
#   APN=ctnet  → AT+QPING 返回 559（不通）
# 所以必须用 ctlte。
# ==========================================================================
cat > "$MNT/etc/systemd/system/trim-4g-apn.service" <<'APNEOF'
[Unit]
Description=Configure 4G data call (APN=ctnet + QIACT + QNETDEVCTL bind to usb0)
After=local-fs.target trim-4g-power.service
Wants=trim-4g-power.service

[Service]
Type=oneshot
RemainAfterExit=yes
# 2026-11-25 板子实测：Android 的 libreference-ril-quectel.so 用这套流程
#   AT+QICSGP   设 APN（ctnet + 电信认证 ctnet@mycdma.cn）
#   AT+QIDEACT  去激活
#   AT+QIACT    激活 PDP（拿到运营商 IP，如 10.143.40.45）
#   AT+QNETDEVCTL=1,1,1   ★★★ 把 PDP 绑定到 usb0 网卡
#                         —— 少了这一步，usb0 有 IP 但完全不通！
ExecStart=/bin/bash -c 'D=/dev/ttyUSB2; i=0; while [ ! -e $D ] && [ $i -lt 40 ]; do sleep 2; i=$((i+1)); done; [ -e $D ] || exit 0; sleep 12; printf "AT+QICSGP=1,1,\"ctnet\",\"ctnet@mycdma.cn\",\"ctnet@mycdma.cn\",0\r" > $D; sleep 2; printf "AT+QIDEACT=1\r" > $D; sleep 3; printf "AT+QIACT=1\r" > $D; sleep 6; printf "AT+QNETDEVCTL=1,1,1\r" > $D; sleep 3; exit 0'

[Install]
WantedBy=multi-user.target
APNEOF
ln -sf ../trim-4g-apn.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-4g-apn.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-4g-apn.service（APN=ctlte）"


# ==========================================================================
# ⑲ reboot-loader：一键进入 Loader（USB 烧写模式）
#
# 背景（Android 固件分析结论）：
#   parameter.txt 里 bootdelay=0、preboot= 为空，
#   所以开机时 u-boot 根本不检查按键，物理按键进不了 Loader。
#   uboot.img-unpack/fdt.dts 里 adc-keys 虽然定义了 volumeup-key，
#   但 preboot 为空，这个驱动不会被调用来作为启动模式判断。
#
#   唯一可靠方式：写 reboot-mode 寄存器（syscon-reboot-mode）
#     syscon@fd588000, offset 0x80 → 0xfd588080
#     mode-loader = 0x5242c301
#   板子实测有效，重启后进入 LOADER 等待 USB 烧写。
# ==========================================================================
cat > "$MNT/usr/local/sbin/reboot-loader.sh" <<'REBOOTEOF'
#!/bin/bash
# 进入 Loader（USB 烧写）模式
# 用法：sudo reboot-loader
set -e

if [ "$(id -u)" != "0" ]; then
    echo "需要 root 权限：sudo reboot-loader"
    exit 1
fi

echo "写入 reboot-mode = loader ..."
python3 - <<'PYEOF'
import os, mmap, struct
ADDR = 0xfd588000
OFF  = 0x80
VAL  = 0x5242c301   # mode-loader

fd = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
try:
    m = mmap.mmap(fd, 4096, offset=ADDR)
    before = struct.unpack('<I', m[OFF:OFF+4])[0]
    m[OFF:OFF+4] = struct.pack('<I', VAL)
    after = struct.unpack('<I', m[OFF:OFF+4])[0]
    print('  0x%08x: 0x%08x -> 0x%08x' % (ADDR + OFF, before, after))
finally:
    os.close(fd)
PYEOF

sync
echo "重启进入 Loader 模式..."
echo "重启后请用 USB Type-C 连接电脑，打开 RKDevTool 烧写"
sleep 1
reboot -f
REBOOTEOF
chmod 755 "$MNT/usr/local/sbin/reboot-loader.sh" 2>/dev/null || true






# ==========================================================================
# ㉖ netplan 配置（Ubuntu / Debian 的 systemd-networkd 需要）
#
# 问题实证（Ubuntu 24.04 刷机后）：
#   [FAILED] systemd-networkd-wait-online - Wait for Network to be Configured
#   网口灯不亮，拿不到 IP
#
# 根因：
#   Ubuntu Server 用 netplan 管理网络，只配置 netplan 里列出的接口。
#   原厂镜像的 /etc/netplan/*.yaml 只有它自己板的接口名，
#   我们的 eth0 / wlan0 / usb0 不在里面，networkd 就不管它们。
#
# 只对 Ubuntu / Debian 系生效（有 netplan 才写），其他系统自动跳过。
# ==========================================================================
if [ -d "$MNT/etc/netplan" ]; then
cat > "$MNT/etc/netplan/99-kdev-network.yaml" <<'NETPLANEOF'
# kdev: 确保板子的三个网口都被 systemd-networkd 管理
network:
  version: 2
  renderer: networkd
  ethernets:
    eth0:
      dhcp4: true
      dhcp4-overrides:
        route-metric: 50
      optional: true
    usb0:
      dhcp4: true
      dhcp4-overrides:
        route-metric: 600
      optional: true
  wifis:
    wlan0:
      dhcp4: true
      dhcp4-overrides:
        route-metric: 100
      optional: true
      access-points: {}
NETPLANEOF
chmod 600 "$MNT/etc/netplan/99-kdev-network.yaml"
echo "[fix_rootfs] 已装 99-kdev-network.yaml（netplan 配置 eth0/usb0/wlan0）"

# 同时把原来的 netplan 配置备份并清空（防止它把接口设成静态/禁用）
for f in "$MNT"/etc/netplan/*.yaml; do
    case "$f" in
        *99-kdev-network.yaml) continue;;
    esac
    [ -f "$f" ] || continue
    if grep -qE 'dhcp4:\s*false|addresses:' "$f" 2>/dev/null; then
        mv "$f" "$f.kdevbak" 2>/dev/null || true
        echo "[fix_rootfs] 已禁用原 netplan 配置: $(basename $f)"
    fi
done
fi


# ==========================================================================
# ㉗ 其它网络栈适配（ifupdown / UCI）
#
# 已覆盖：
#   NetworkManager  → fnOS / CentOS / Fedora / Rocky / armbian / Kali 等
#   netplan         → Ubuntu（见 ㉖）
#
# 本段补：
#   ifupdown        → Debian（/etc/network/interfaces.d/）
#   UCI             → OpenWrt / iStoreOS（/etc/config/network）
#
# 判断方式：看系统用什么工具，不会互相干扰。
# ==========================================================================

# ① ifupdown（Debian 系非 netplan 模式）
if [ -d "$MNT/etc/network" ] && [ ! -d "$MNT/etc/netplan" ]; then
    mkdir -p "$MNT/etc/network/interfaces.d"
    cat > "$MNT/etc/network/interfaces.d/kdev-ifupdown" <<'IFEOF'
# kdev: 确保板子网口自动 DHCP
auto lo
iface lo inet loopback

allow-hotplug eth0
auto eth0
iface eth0 inet dhcp
    metric 600

allow-hotplug usb0
auto usb0
iface usb0 inet dhcp
    metric 100

allow-hotplug wlan0
auto wlan0
iface wlan0 inet dhcp
    metric 50
IFEOF
    chmod 644 "$MNT/etc/network/interfaces.d/kdev-ifupdown"
    # 确保主配置文件会读 interfaces.d
    if [ -f "$MNT/etc/network/interfaces" ]; then
        if ! grep -q 'interfaces.d' "$MNT/etc/network/interfaces" 2>/dev/null; then
            echo 'source /etc/network/interfaces.d/*' >> "$MNT/etc/network/interfaces"
            echo "[fix_rootfs] 已在 /etc/network/interfaces 加 source 行"
        fi
    fi
    echo "[fix_rootfs] 已装 ifupdown 配置（Debian）"
fi

# ② UCI（OpenWrt / iStoreOS）
#
# 2026-11-28：这段旧的 UCI 追加逻辑已删除。
# 原因：它会往 /etc/config/network 追加 config interface kdeth0/kdusb0，
#       但后面 ㉒ 段的 OpenWrt 分支会用 cat > 整份覆盖写，
#       追加的内容全部丢失，属于无效代码且容易误判。
#       UCI 配置现在统一由 ㉒ 段（IS_OPENWRT 分支）负责。


# ==========================================================================
# ㉘ eth0 重试（关键：GMAC DMA 第一次初始化会失败）
#
# 问题实证（board 串口日志，所有系统都一样）：
#   [15.78] rk_gmac-dwmac fe1c0000.ethernet: Failed to reset the dma
#   [15.78] rk_gmac-dwmac fe1c0000.ethernet eth0: stmmac_hw_setup: DMA engine initialization failed
#   [15.78] rk_gmac-dwmac fe1c0000.ethernet eth0: __stmmac_open: Hw setup failed
#
#   但 fnOS 上能看到后续日志：
#   [19.20] rk_gmac-dwmac fe1c0000.ethernet: configuring for phy/rgmii-rxid link mode
#   [19.83] rk_gmac-dwmac fe1c0000.ethernet eth0: Link is Up - 1Gbps/Full
#
#   原因：第一次 open 时 PHY/DMA 时序没就绪，失败；
#        NetworkManager 自动重试，第二次就成功。
#        Ubuntu 的 systemd-networkd 不重试，所以永远 DOWN。
#
# 方案：开机后自动把 eth0 down/up 若干次，直到 Link is Up。
#       对所有系统生效（纯 ip 命令，不依赖网络栈）。chmod 755 "$MNT/usr/local/sbin/trim-eth-retry.sh" 2>/dev/null || true

echo "[fix_rootfs] 已装（eth0 自动重试，修复 GMAC DMA 首次失败）"


# ==========================================================================
# ㉙ 无线工具探测（只读，不改 rootfs）
#
# 目的：确认各发行版 rootfs 里到底有没有 wpa_supplicant / iw / nmcli，
#       决定下一步要不要在固件里补装。
#
# 检查内容：
#   ① 二进制是否存在（多个常见路径）
#   ② 包管理器类型（dpkg / rpm / opkg）
#   ③ 网络管理栈（NetworkManager / netplan / ifupdown / UCI）
# ==========================================================================
echo "[probe-wifi] ================ 无线工具探测 ================"
echo "[probe-wifi] vendor=${set_vendor} rootfs=${set_rootfs}"

_wifi_probe() {
    local name="$1"; shift
    local found=""
    for p in "$@"; do
        if [ -e "$MNT$p" ]; then
            found="$found $p"
        fi
    done
    if [ -n "$found" ]; then
        echo "[probe-wifi]   HAVE  ${name}:${found}"
    else
        echo "[probe-wifi]   MISS  ${name}"
    fi
}

_wifi_probe wpa_supplicant /usr/sbin/wpa_supplicant /sbin/wpa_supplicant /usr/bin/wpa_supplicant
_wifi_probe wpa_cli        /usr/sbin/wpa_cli /sbin/wpa_cli /usr/bin/wpa_cli
_wifi_probe iw             /usr/sbin/iw /sbin/iw /usr/bin/iw
_wifi_probe iwlist         /usr/sbin/iwlist /sbin/iwlist /usr/bin/iwlist
_wifi_probe nmcli          /usr/bin/nmcli /usr/sbin/nmcli
_wifi_probe hostapd        /usr/sbin/hostapd /usr/bin/hostapd
_wifi_probe dnsmasq        /usr/sbin/dnsmasq /usr/bin/dnsmasq
_wifi_probe udhcpc         /usr/sbin/udhcpc /sbin/udhcpc /usr/bin/udhcpc
_wifi_probe dhclient       /usr/sbin/dhclient /sbin/dhclient /usr/bin/dhclient
_wifi_probe busybox        /bin/busybox /usr/bin/busybox

# 包管理器
if [ -x "$MNT/usr/bin/dpkg" ] || [ -x "$MNT/bin/dpkg" ]; then
    echo "[probe-wifi]   PKGMGR dpkg-deb"
fi
if [ -x "$MNT/usr/bin/rpm" ] || [ -x "$MNT/bin/rpm" ]; then
    echo "[probe-wifi]   PKGMGR rpm"
fi
if [ -x "$MNT/bin/opkg" ] || [ -x "$MNT/usr/bin/opkg" ]; then
    echo "[probe-wifi]   PKGMGR opkg"
fi

# 网络管理栈
[ -d "$MNT/etc/NetworkManager" ]   && echo "[probe-wifi]   NETMGR NetworkManager"
[ -d "$MNT/etc/netplan" ]          && echo "[probe-wifi]   NETMGR netplan"
[ -f "$MNT/etc/network/interfaces" ] && echo "[probe-wifi]   NETMGR ifupdown"
[ -f "$MNT/etc/config/network" ]   && echo "[probe-wifi]   NETMGR UCI(openwrt)"
[ -d "$MNT/etc/systemd" ]          && echo "[probe-wifi]   NETMGR systemd"

# bcmdhd 驱动
if [ -d "$MNT/lib/modules" ]; then
    _drv=$(find "$MNT/lib/modules" -maxdepth 3 -name 'bcmdhd.ko*' 2>/dev/null | head -1)
    if [ -n "$_drv" ]; then
        echo "[probe-wifi]   HAVE  bcmdhd.ko: ${_drv#$MNT}"
    else
        echo "[probe-wifi]   MISS  bcmdhd.ko（内核模块，非 http 目录）"
    fi
fi

echo "[probe-wifi] ================ 探测结束 ================"


# 同时处理 /usr/bin 下的软链（openzfs 通常 /usr/bin/zpool -> ../sbin/zpool）
if [ -L "$MNT/usr/bin/zpool" ] || [ -f "$MNT/usr/bin/zpool" ]; then
    :
fi



# ==========================================================================
# ⑳ 修正 data 分区（mmcblk0p5）的 GPT 标志
#
# 问题实证（板子实测）：
#   fnOS 创建存储空间时反复失败：
#     mdadm: Couldn't open /dev/mmcblk0p5 for write - not zeroing
#     wipefs: /dev/mmcblk0p5: probing initialization failed: Device or resource busy
#     [ERROR] erase superblock: /dev/mmcblk0p5
#
#   根因：mmcblk0p5 的 GPT 属性位带了 "raid" 标记，
#   内核把它当成 RAID 成员（linux_raid_member），
#   开机时 mdadm 自动组装成 md0/md1 抢占设备，
#   飞牛再想 --create / --zero-superblock 就拿不到独占写权限。
#
#   手动 parted /dev/mmcblk0 --script set 5 raid off 之后，
#   网页"创建存储空间"一次成功。
#
# 本服务：开机时把 p5 的 raid 标志去掉（只动标志位，不碰数据）。
#   若 md 已经把 p5 抢走，先 stop 掉再改标志，之后不重启它。
# ==========================================================================
cat > "$MNT/usr/local/sbin/trim-fix-p5-flag.sh" <<'P5FLAGEOF'
#!/bin/bash
# 去掉 data 分区（mmcblk0p5）的 GPT raid 标志
# 只动 GPT 属性位，不动分区内容
set -u

DEV=/dev/mmcblk0
PART=5

[ -b "${DEV}p${PART}" ] || exit 0

# 当前标志
cur=$(parted "$DEV" --script print 2>/dev/null | awk -v p="$PART" '$1==p {print $NF}')
case "$cur" in
    raid) ;;
    *) exit 0 ;;   # 已经没有 raid 标志，什么都不做
esac

# 先把可能被 md 抢走的设备放开
for m in /dev/md*; do
    [ -b "$m" ] || continue
    if mdadm --detail "$m" 2>/dev/null | grep -q "${DEV}p${PART}"; then
        mdadm --stop "$m" 2>/dev/null || true
    fi
done

# 去标志
parted "$DEV" --script set "$PART" raid off 2>/dev/null || true
echo "[trim-fix-p5-flag] 已去掉 ${DEV}p${PART} 的 raid 标志"
exit 0
P5FLAGEOF
chmod 755 "$MNT/usr/local/sbin/trim-fix-p5-flag.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/trim-fix-p5-flag.service" <<'P5SVCEOF'
[Unit]
Description=Clear raid GPT flag on data partition (mmcblk0p5)
DefaultDependencies=no
Before=local-fs.target trim_init.service
After=systemd-udevd.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/trim-fix-p5-flag.sh

[Install]
WantedBy=sysinit.target
P5SVCEOF
ln -sf ../trim-fix-p5-flag.service \
  "$MNT/etc/systemd/system/sysinit.target.wants/trim-fix-p5-flag.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-fix-p5-flag（去掉 data 分区的 raid GPT 标志）"



# ==========================================================================
# ㉑ /volN 挂载点管理 + 兜底挂载
#
# 板子实测完整结论（2026-11-27，两轮反汇编 + LD_PRELOAD 钩子）：
#
# ① fnOS 的 is_mountpoint(p) 实现（/usr/trim/lib/libnfile.so:0x3690）：
#       return faccessat(AT_FDCWD, p, F_OK, flags) != 0;
#    语义反了：路径"不存在"时返回 true。
#
# ② storage.hdl 的 stor_create()：
#       sprintf(buf, "/vol%u", vol_id);
#       if (is_mountpoint(buf, 0)) {        // 目录不存在 → true
#           errno = 0x30008;                // E_MOUNTPOINT_EXISTS
#           return -1;                      // 前端"挂载点已存在"
#       }
#       ... mount(...)                      ← 但这步飞牛实际不执行
#   所以 /volN 目录必须先存在，飞牛才肯创建。
#
# ③ 但飞牛 mkfs + INSERT INTO mount 之后，就不再 mount /volN 了
#    （因为 triminit 的 mount_storage() 在
#      `mount -t trimafs trimafs /fs` 失败后提前退出了，
#      而 trimafs 是飞牛自研文件系统，内核里没有这个模块）。
#
# ④ 手动 mount /volN 之后，飞牛会自己继续完成后续：
#    建子卷 1000、建 @appcenter 等、建 thumb。界面显示正常。
#
# 所以本服务做两件事：
#   A. 开机预建 /vol1 - /vol9 目录（绝不挂载）
#   B. 循环检测：数据库 mount 表里有 id=N 的记录 + 对应 LV 有 btrfs
#      + 飞牛没有存储操作进程 → mount /volN
#
# 绝不：mdadm / pvcreate / vgcreate / lvcreate / mkfs / umount
# ==========================================================================
cat > "$MNT/usr/local/sbin/trim-vol-heal.sh" <<'VOLHEALEOF'
#!/bin/bash
# /volN 目录预建 + 兜底挂载
set -u

_log() { echo "[trim-vol-heal] $*"; }

# ---------- A. 预建目录（只建目录，绝不挂载） ----------
for _i in 1 2 3 4 5 6 7 8 9; do
    [ -d "/vol$_i" ] || mkdir -p "/vol$_i" 2>/dev/null
done
_log "已预建 /vol1 - /vol9"

# ---------- 工具函数 ----------
_busy() {
    local n
    n=$(pgrep -af 'mdadm|vgcreate|lvcreate|mkfs\.btrfs|pvcreate|wipefs' 2>/dev/null \
        | grep -vE 'mdadm --monitor|pgrep|grep|trim-vol-heal' | wc -l)
    [ "$n" -gt 0 ] && return 0
    return 1
}

_has_btrfs() { blkid "$1" 2>/dev/null | grep -q 'TYPE="btrfs"'; }

# 数据库里该卷对应的 LV 设备路径（uuid 形如 trim_xxx-0）
_lv_of_vid() {
    local vid="$1" uuid base
    uuid=$(su - postgres -c "psql -d trim -tAc \"SELECT uuid FROM mount WHERE id=$vid\"" 2>/dev/null | tr -d ' \n')
    [ -z "$uuid" ] && return 1
    base="${uuid%-0}"
    [ -e "/dev/mapper/${base}" ] && { echo "/dev/mapper/${base}"; return 0; }
    [ -e "/dev/mapper/${uuid}" ] && { echo "/dev/mapper/${uuid}"; return 0; }
    return 1
}

_ensure_appdirs() {
    local mp="$1" d
    mountpoint -q "$mp" 2>/dev/null || return 0
    for d in @appcenter @appconf @appdata @apphome @appmeta @appshare @apptemp; do
        [ -d "$mp/$d" ] || mkdir -p "$mp/$d" 2>/dev/null
    done
}

_try_mount() {
    local vid="$1"
    local mp="/vol$vid"
    local lv
    mountpoint -q "$mp" 2>/dev/null && return 0
    lv=$(_lv_of_vid "$vid") || return 1
    [ -e "$lv" ] || return 1
    _has_btrfs "$lv" || return 1
    if mount "$lv" "$mp" 2>/dev/null; then
        _log "mounted $lv -> $mp"
        return 0
    fi
    return 1
}

# ---------- B. 主循环 ----------
# 开机先等 triminit / trim_main 起来
sleep 45
_log "开始循环（每 5 秒检查一次）"

_quiet=0
while true; do
    if _busy; then
        _quiet=0
    else
        _quiet=$((_quiet + 1))
        # 连续 3 轮（15 秒）飞牛没动作，才去挂
        if [ "$_quiet" -ge 3 ]; then
            for _v in 1 2 3 4 5 6 7 8 9; do
                if mountpoint -q "/vol$_v" 2>/dev/null; then
                    _ensure_appdirs "/vol$_v"
                else
                    _try_mount "$_v"
                fi
            done
            _quiet=0
        fi
    fi
    sleep 5
done
VOLHEALEOF
chmod 755 "$MNT/usr/local/sbin/trim-vol-heal.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/trim-vol-heal.service" <<'VOLSVCEOF'
[Unit]
Description=Pre-create /volN mountpoints and mount them if fnOS did not
After=postgresql.service trim_main.service
Wants=postgresql.service
ConditionPathExists=/usr/trim/bin/trim

[Service]
Type=simple
ExecStart=/usr/local/sbin/trim-vol-heal.sh
Restart=always
RestartSec=10
KillMode=process

[Install]
WantedBy=multi-user.target
VOLSVCEOF
ln -sf ../trim-vol-heal.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-vol-heal.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-vol-heal（预建 /volN + 兜底挂载）"

# ==========================================================================
# ㉑-2 音频路由守护（对齐 Android AudioPolicyManager 的输出优先级）
#
# 背景：
#   ES8388 和 HDMI OUT 是两个独立声卡，ALSA 不会自动切换。
#   Android 的 AudioPolicyManager 有优先级策略：
#     插耳机        -> 声音走耳机，HDMI 静音
#     拔耳机+有 HDMI -> 声音走 HDMI
#     拔耳机+无 HDMI -> 声音走扬声器
#   本脚本在 Linux 上复刻这套行为。
#
# 为什么需要顺手设音量：
#   rockchip,multicodecs-card 驱动 probe 后，ES8388 的 PCM Volume
#   默认可能是 0，用户刷完机不手动调就没声音。这里开机设成 192。
#
# 只在 systemd 系统上装（OpenWrt 分支在下面，不冲突）。
# ==========================================================================
cat > "$MNT/usr/local/sbin/audio-route.sh" <<'AUDIOROUTEEOF'
#!/bin/sh
# 耳机/HDMI/扬声器 输出自动切换（对齐 Android AudioPolicyManager）
set +e

CARD_ES8388=0
last_state=""

# 是否插了耳机
hp_plugged() {
    if command -v amixer >/dev/null 2>&1; then
        for nid in 37 36 41; do
            v=$(amixer -c $CARD_ES8388 cget numid=$nid 2>/dev/null \
                | grep -o 'values=[0-9]*' | head -1 | cut -d= -f2)
            [ -n "$v" ] && { [ "$v" != "0" ] && echo 1 || echo 0; return; }
        done
    fi
    grep -qi 'headset\|headphone' /sys/class/input/*/name 2>/dev/null \
        && echo 1 || echo 0
}

# HDMI 有没有接显示器
hdmi_connected() {
    for f in /sys/class/drm/card*-HDMI-A-*/status; do
        [ -f "$f" ] || continue
        [ "$(cat "$f" 2>/dev/null)" = "connected" ] && { echo 1; return; }
    done
    echo 0
}

# ES8388 输出开关
es8388_out() {
    command -v amixer >/dev/null 2>&1 || return 0
    for nid in 41 55 56; do
        amixer -c $CARD_ES8388 cset numid=$nid "$1" >/dev/null 2>&1
    done
}

# 开机先拉满音量
if command -v amixer >/dev/null 2>&1; then
    amixer -c $CARD_ES8388 cset numid=31 192,192 >/dev/null 2>&1
    amixer -c $CARD_ES8388 cset numid=34 '100%'    >/dev/null 2>&1
    amixer -c $CARD_ES8388 cset numid=35 '100%'    >/dev/null 2>&1
    echo "[audio-route] PCM 音量已设为 192"
fi

sleep 3

while true; do
    hp=$(hp_plugged)
    hdmi=$(hdmi_connected)

    if [ "$hp" = "1" ]; then
        want="headphone"
    elif [ "$hdmi" = "1" ]; then
        want="hdmi"
    else
        want="speaker"
    fi

    if [ "$want" != "$last_state" ]; then
        case "$want" in
            headphone)
                es8388_out on
                echo "[audio-route] 插耳机 -> ES8388 输出"
                ;;
            hdmi)
                es8388_out off
                echo "[audio-route] 拔耳机 + HDMI 已接 -> 走 HDMI"
                ;;
            speaker)
                es8388_out on
                echo "[audio-route] 拔耳机 + 无 HDMI -> 走扬声器"
                ;;
        esac
        last_state="$want"
    fi

    sleep 2
done
AUDIOROUTEEOF
chmod 755 "$MNT/usr/local/sbin/audio-route.sh" 2>/dev/null || true

cat > "$MNT/etc/systemd/system/trim-audio-route.service" <<'AUDIOSVCEOF'
[Unit]
Description=Audio output auto-switch (headphone > HDMI > speaker) + default volume
After=sound.target
Wants=sound.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/audio-route.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
AUDIOSVCEOF
ln -sf ../trim-audio-route.service \
  "$MNT/etc/systemd/system/multi-user.target.wants/trim-audio-route.service" 2>/dev/null || true
echo "[fix_rootfs] 已装 trim-audio-route（耳机/HDMI/扬声器 自动切换 + 默认音量 192）"



# ==========================================================================
# ㉒ OpenWrt / iStoreOS 适配（procd 服务 + UCI 网络）
#
# 背景：
#   OpenWrt 系用 procd 而非 systemd，我们的 9 个 .service 全部不生效。
#   实测 OpenWrt 24.10.5 刷完：
#     - eth0 link 不起来（默认路由器模式，br-lan 网桥 + 192.168.1.1 静态）
#     - 4G 模块不上电（trim-4g-power 没跑）
#     - 三网口自动选路没有
#
# 本段只在检测到 OpenWrt（存在 /etc/init.d 且无 systemd）时执行，
# 不影响其它 11 个 systemd 系统。
# ==========================================================================
# 判断是否 OpenWrt/iStoreOS：
#
# 2026-11-28 实测各发行版 rootfs.img（7z 解包确认）：
#
#   系统          /sbin/reload_config   /lib/config/uci.sh   /lib/systemd/systemd
#   OpenWrt            有                    有                   无
#   iStoreOS           有                    有                   无
#   Debian/Ubuntu      无                    无                   有
#   fnOS/CentOS        无                    无                   无
#
# 注意不能用 /etc/config/network 判断：那是运行时由 bin/config_generate
# 生成的，构建期挂载 rootfs 时还不存在。
#
# /sbin/reload_config 是 OpenWrt 的 UCI 重载脚本，其它发行版都没有，
# 是最可靠的判据。
IS_OPENWRT=0
if [ -f "$MNT/sbin/reload_config" ] || [ -f "$MNT/lib/config/uci.sh" ]; then
    IS_OPENWRT=1
fi
if [ "$IS_OPENWRT" = "1" ]; then
    echo "[fix_rootfs] 检测到 OpenWrt，安装 procd 服务"

    # ---------- 1. UCI 网络：eth0 直接 DHCP，不走 br-lan 网桥 ----------
    #
    # 2026-11-28 实测：构建期挂载 rootfs 时 /etc/config/network 还不存在！
    # 它是运行时由 /bin/config_generate 生成的（板子上才有）。
    # 所以这里不能只改，必须"不存在就创建"。
    UCI="$MNT/etc/config/network"
    mkdir -p "$MNT/etc/config" 2>/dev/null || true

    if [ -f "$UCI" ]; then
        # 已有（少数情况）：删 device 块 + 重写 lan 段
        cp -f "$UCI" "$UCI.bak" 2>/dev/null || true
        awk '
            BEGIN { skip=0 }
            /^config device$/ { skip=1; next }
            /^config / { skip=0 }
            !skip { print }
        ' "$UCI.bak" > "$UCI"
        awk '
            BEGIN { inlan=0 }
            /^config interface .lan.$/ { inlan=1; print; next }
            inlan && /^config / { inlan=0 }
            inlan { next }
            { print }
        ' "$UCI" > "$UCI.tmp" && mv -f "$UCI.tmp" "$UCI"
        cat >> "$UCI" <<'UCILAN'

config interface 'lan'
	option device 'eth0'
	option proto 'dhcp'
	option hostname 'kdev'
	option metric '50'

config interface 'wan4g'
	option device 'usb0'
	option proto 'dhcp'
	option metric '600'
	option peerdns '0'
UCILAN
        echo "[fix_rootfs] OpenWrt UCI: 已改（eth0 直接 DHCP）"
    else
        # 不存在：整个写一份
        # 注意：config_generate 生成时会检查已有 network 文件，
        #       有的话它就不会覆盖，所以这份会保留下来。
        cat > "$UCI" <<'UCINEW'
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'

config globals 'globals'
	option ula_prefix 'fd00::/48'

config interface 'lan'
	option device 'eth0'
	option proto 'dhcp'
	option hostname 'kdev'
	option metric '50'

config interface 'wan4g'
	option device 'usb0'
	option proto 'dhcp'
	option metric '600'
	option peerdns '0'
UCINEW
        echo "[fix_rootfs] OpenWrt UCI: 新建 /etc/config/network（eth0 DHCP）"
    fi

    # ---------- 1b. dnsmasq：关 rebind protection ----------
    #
    # 2026-11-28 实测：OpenWrt/iStoreOS 的 dnsmasq 开着 rebind_protection=1，
    # 上游 DNS 是 192.168.137.1（私网），dnsmasq 判定为 DNS-rebind 攻击，
    # 导致 nslookup 能拿到 IP 但同时报 NXDOMAIN，wget/curl 全失败：
    #   dnsmasq: possible DNS-rebind attack detected: xxx
    #   wget: Failed to send request: Operation not permitted
    #
    # 板子本来就是"上游是私网网关"的用法，必须关掉。
    DHCPCFG="$MNT/etc/config/dhcp"
    mkdir -p "$MNT/etc/config" 2>/dev/null || true
    if [ -f "$DHCPCFG" ]; then
        if grep -q "rebind_protection" "$DHCPCFG"; then
            sed -i "s/option rebind_protection '1'/option rebind_protection '0'/" "$DHCPCFG"
        else
            # 没有这一项，加到 dnsmasq 段末尾
            awk '
                /^config dnsmasq/ { ind=1 }
                ind && /^$/ { print "\toption rebind_protection \x270\x27"; ind=0 }
                { print }
            ' "$DHCPCFG" > "$DHCPCFG.tmp" && mv -f "$DHCPCFG.tmp" "$DHCPCFG"
        fi
    fi
    # 同时关掉 domainneeded（避免 .lan 域名被强制本地解析）
    if [ -f "$DHCPCFG" ]; then
        sed -i "s/option domainneeded '1'/option domainneeded '0'/" "$DHCPCFG" 2>/dev/null || true
    fi
    echo "[fix_rootfs] OpenWrt: 已关 dnsmasq rebind_protection / domainneeded"

    # 2026-11-28 实测：PC 的 ICS DNS（192.168.137.1）对 baidu.com 会
    # 先返回 A 记录、再追加一个 NXDOMAIN，dnsmasq 缓存后返回给客户端，
    # 导致 ping/wget 全部失败：
    #   nslookup baidu.com 192.168.137.1 → 有 IP，但末尾 ** can't find: NXDOMAIN
    #   nslookup baidu.com 223.5.5.5     → 干净
    #   resolv.conf 改成 223.5.5.5 → ping baidu.com 成功 30ms
    #
    # 修复：给 dnsmasq 显式指定公共 DNS，忽略 DHCP 分下来的上游。
    #   noresolv=1        不读 /tmp/resolv.conf.auto
    #   server=223.5.5.5  显式上游
    #   server=114.114.114.114
    uci_dns() {
        # 优先用 uci 命令写（构建期没有 uci 也能直接改文件）
        if command -v uci >/dev/null 2>&1; then
            uci -c "$MNT/etc/config" set dhcp.@dnsmasq[0].noresolv=1
            uci -c "$MNT/etc/config" -q delete dhcp.@dnsmasq[0].server 2>/dev/null || true
            uci -c "$MNT/etc/config" add_list dhcp.@dnsmasq[0].server='223.5.5.5'
            uci -c "$MNT/etc/config" add_list dhcp.@dnsmasq[0].server='114.114.114.114'
            uci -c "$MNT/etc/config" commit dhcp
        fi
    }
    uci_dns
    # 构建期没有 uci 时，直接改文件
    if [ -f "$DHCPCFG" ] && ! grep -q "noresolv" "$DHCPCFG"; then
        # 在第一个 config dnsmasq 段里追加三项
        awk '
            BEGIN { done=0 }
            /^config dnsmasq/ && !done {
                print
                print "\toption noresolv \x271\x27"
                print "\tlist server \x27223.5.5.5\x27"
                print "\tlist server \x27114.114.114.114\x27"
                done=1
                next
            }
            { print }
        ' "$DHCPCFG" > "$DHCPCFG.tmp" && mv -f "$DHCPCFG.tmp" "$DHCPCFG"
        echo "[fix_rootfs] OpenWrt: 直接写入 dnsmasq noresolv + 公共 DNS"
    fi
    echo "[fix_rootfs] OpenWrt: dnsmasq 上游 = 223.5.5.5 / 114.114.114.114"

    # （旧的 trim-4g-power 定义已删除，见下方 2c 段的完整版本）

    # ---------- 2b. procd：nca9555 全引脚初始化（8 个脚） ----------
    #
    # 2026-11-28 实测：OpenWrt 上只看到 gpio-512/513/516/519 四个脚，
    # 缺 pin1/2/4/6/7/8，4G 模块上不了电（ttyUSB 不出现）。
    # nca9555 @ I2C6 地址 0x20，base GPIO = 512。
    #
    # 引脚定义（参考 systemd 版 trim-nca9555-all）：
    #   pin0 = usb0_power     (512)  1=开
    #   pin1 = (未用)         (513)
    #   pin2 = (未用)         (514)
    #   pin3 = 4g_reset       (515)  低有效，正常=1
    #   pin4 = (未用)         (516)
    #   pin5 = 4g_power       (517)  1=开
    #   pin6 = (未用)         (518)
    #   pin7 = (未用)         (519)
    #   pin8 = 4g_disable     (520)  0=允许工作
    cat > "$MNT/etc/init.d/trim-nca9555" <<'PNCA'
#!/bin/sh /etc/rc.common
START=18
STOP=91
USE_PROCD=1

start_service() {
    # 2026-11-28 OpenWrt 实测教训：
    #   原来写 respawn 3600 5 0，脚本 exit 0 后 procd 认为进程退出，
    #   5 秒后重启，导致 GPIO 每 5 秒被重设一次，4G 模块永远无法完成
    #   bootloader(2ecc:3001) → 正常(2c7c:6005) 的 8 秒过渡。
    #   日志证据：trim-nca9555: GPIO 已设置（照抄 systemd 版）每 5 秒一条。
    #
    #   systemd 版是 Type=oneshot + RemainAfterExit=yes，只执行一次。
    #   procd 对应写法：respawn 0 0 0（不重启）。
    procd_open_instance
    procd_set_param command /bin/sh -c '
        # 完全照抄 systemd 版 trim-nca9555-all.service 的引脚设置。
        #   pin0 usb0_power = 1
        #   pin3 4g_reset   = 0（ACTIVE_LOW 保持低）
        #   pin5 4g_power   = 1
        #   pin8 4g_disable = 1
        #   pin9/10/11/12/14 = 1
        #   pin1/pin4/pin7 归 DTB 的 gpio-leds，绝不碰
        for p in 0 3 5 8 9 10 11 12 14; do
            g=$((512+p))
            if [ ! -d /sys/class/gpio/gpio$g ]; then
                echo $g > /sys/class/gpio/export 2>/dev/null
                sleep 1
            fi
            if [ -d /sys/class/gpio/gpio$g ]; then
                echo out > /sys/class/gpio/gpio$g/direction 2>/dev/null
                echo 1 > /sys/class/gpio/gpio$g/value 2>/dev/null
            fi
        done
        if [ -d /sys/class/gpio/gpio515 ]; then
            echo out > /sys/class/gpio/gpio515/direction 2>/dev/null
            echo 0 > /sys/class/gpio/gpio515/value 2>/dev/null
        fi
        logger -t trim-nca9555 "GPIO 已设置（一次性，不会重跑）"
        # 等 ttyUSB 出现（最多 90 秒），只记录不重启
        i=0
        while [ $i -lt 90 ] && [ ! -e /dev/ttyUSB2 ]; do sleep 1; i=$((i+1)); done
        if [ -e /dev/ttyUSB2 ]; then
            logger -t trim-nca9555 "ttyUSB2 就绪（${i} 秒）"
        else
            logger -t trim-nca9555 "警告: ${i} 秒后 ttyUSB2 仍未出现"
        fi
        # 关键：exec sleep infinity 而不是 exit 0，
        # procd 看到进程退出就会重启，导致 GPIO 反复重设。
        # 用 sleep infinity 占住进程，procd 就不会重启。
        exec sleep infinity
    '
    # 关键：respawn 0 0 0 = 只跑一次，不重启
    procd_set_param respawn 0 0 0
    procd_close_instance
}
PNCA
    chmod 755 "$MNT/etc/init.d/trim-nca9555" 2>/dev/null || true
    ln -sf "../init.d/trim-nca9555" "$MNT/etc/rc.d/S18trim-nca9555" 2>/dev/null || true

    # ---------- 2c. trim-4g-power 改成只做后续等待（电源交给 nca9555） ----------
    cat > "$MNT/etc/init.d/trim-4g-power" <<'P4GP2'
#!/bin/sh /etc/rc.common
START=22
STOP=88
USE_PROCD=1

start_service() {
    procd_open_instance
    procd_set_param command /bin/sh -c '
        # 电源由 trim-nca9555(START=18) 负责，这里只等 ttyUSB 就绪
        i=0
        while [ $i -lt 70 ] && [ ! -e /dev/ttyUSB2 ]; do sleep 1; i=$((i+1)); done
        if [ -e /dev/ttyUSB2 ]; then
            logger -t trim-4g-power "ttyUSB2 就绪（等了 ${i} 秒）"
        else
            logger -t trim-4g-power "警告: 等了 ${i} 秒 ttyUSB2 仍未出现"
        fi
        sleep 3
        # 关键：exec sleep infinity 而不是 exit 0，
        # procd 看到进程退出就会重启，导致 GPIO 反复重设。
        # 用 sleep infinity 占住进程，procd 就不会重启。
        exec sleep infinity
    '
    procd_set_param respawn 0 0 0   # oneshot，只跑一次
    procd_close_instance
}
P4GP2
    chmod 755 "$MNT/etc/init.d/trim-4g-power" 2>/dev/null || true

    # ---------- 3. procd 服务：4G 拨号 + IP ----------
    cat > "$MNT/etc/init.d/trim-4g-net" <<'P4GN'
#!/bin/sh /etc/rc.common
START=30
STOP=89
USE_PROCD=1

start_service() {
    procd_open_instance
    procd_set_param command /bin/sh -c '
        D=/dev/ttyUSB2
        i=0
        while [ ! -e $D ] && [ $i -lt 40 ]; do sleep 2; i=$((i+1)); done
        [ -e $D ] || exit 0
        sleep 12
        printf "AT+QICSGP=1,1,\"ctnet\",\"ctnet@mycdma.cn\",\"ctnet@mycdma.cn\",0\r" > $D
        sleep 2
        printf "AT+QIDEACT=1\r" > $D
        sleep 3
        printf "AT+QIACT=1\r" > $D
        sleep 6
        printf "AT+QNETDEVCTL=1,1,1\r" > $D
        sleep 3
        ip link set usb0 up 2>/dev/null
        i=0
        while [ $i -lt 20 ]; do
            if udhcpc -i usb0 -q -n -t 3 -T 3 >/dev/null 2>&1; then break; fi
            sleep 3
            i=$((i+1))
        done
        # 关键：exec sleep infinity 而不是 exit 0，
        # procd 看到进程退出就会重启，导致 GPIO 反复重设。
        # 用 sleep infinity 占住进程，procd 就不会重启。
        exec sleep infinity
    '
    procd_set_param respawn 0 0 0   # oneshot，只跑一次
    procd_close_instance
}
P4GN
    chmod 755 "$MNT/etc/init.d/trim-4g-net" 2>/dev/null || true

    # ---------- 4. procd 定时器：三网口自动选路 ----------
    cat > "$MNT/usr/bin/wan-failover.sh" <<'WFSH'
#!/bin/sh
# OpenWrt 版 wan-failover
#
# 2026-11-28 v3：
#   现在 /etc/config/network 里给 lan(eth0) 和 wan4g(usb0) 都配了 static metric
#   （lan=50, wan4g=600），netifd 会自动按 metric 安装默认路由。
#
#   所以这里不再"删路由重建"（那样会丢失 usb0 的动态网关），
#   只在需要切换优先级时，通过 uci 改 metric 并 reload。
#
#   逻辑：
#     ① 按 eth0 > wlan0 > usb0 找第一个能上网的（winner）
#     ② 如果当前 metric 配置和 winner 不一致，改 uci 并 reload
#     ③ 一致就什么都不做

TEST_HOSTS="223.5.5.5 8.8.8.8"
CAND_IFS="eth0 wlan0 usb0"
GOOD_METRIC=50
BAD_METRIC=600

# UCI 接口名映射（现在的配置）
uci_name() {
    case "$1" in
        eth0)  echo lan ;;
        wlan0) echo lan   ;;   # wlan0 还没独立接口，暂用 lan
        usb0)  echo wan4g ;;
        *)     echo "" ;;
    esac
}

# 判断接口能否上网
net_ok() {
    _i="$1"
    [ -d "/sys/class/net/$_i" ] || return 1
    ip -4 addr show "$_i" 2>/dev/null | grep -q "inet " || return 1
    for _h in $TEST_HOSTS; do
        ping -c 1 -W 2 -I "$_i" "$_h" >/dev/null 2>&1 && return 0
    done
    return 1
}

# 取接口当前 UCI metric
uci_metric() {
    _n=$(uci_name "$1")
    [ -z "$_n" ] && { echo ""; return; }
    uci -q get "network.$_n.metric" 2>/dev/null || echo ""
}

# 设置 UCI metric
uci_set_metric() {
    _i="$1"
    _m="$2"
    _n=$(uci_name "$_i")
    [ -z "$_n" ] && return 0
    uci -q get "network.$_n" >/dev/null 2>&1 || return 0
    _cur=$(uci -q get "network.$_n.metric" 2>/dev/null)
    [ "$_cur" = "$_m" ] && return 0
    uci set "network.$_n.metric=$_m" 2>/dev/null || return 0
    echo "changed"
}

# 找 winner
WINNER=""
for ifc in $CAND_IFS; do
    if net_ok "$ifc"; then
        WINNER="$ifc"
        break
    fi
done

CHANGED=""
for ifc in $CAND_IFS; do
    [ -d "/sys/class/net/$ifc" ] || continue
    ip -4 addr show "$ifc" 2>/dev/null | grep -q "inet " || continue
    if [ "$ifc" = "$WINNER" ]; then
        r=$(uci_set_metric "$ifc" "$GOOD_METRIC")
    else
        r=$(uci_set_metric "$ifc" "$BAD_METRIC")
    fi
    [ -n "$r" ] && CHANGED="yes"
done

if [ -n "$CHANGED" ]; then
    uci commit network 2>/dev/null
    ubus call network reload 2>/dev/null || /etc/init.d/network reload 2>/dev/null
    logger -t wan-failover "winner=${WINNER:-none} metric 已切换，network reload"
else
    logger -t wan-failover "winner=${WINNER:-none} 无需变更"
fi
WFSH
    chmod 755 "$MNT/usr/bin/wan-failover.sh" 2>/dev/null || true

    cat > "$MNT/etc/init.d/trim-wan-failover" <<'P4WF'
#!/bin/sh /etc/rc.common
START=99
STOP=10
USE_PROCD=1

start_service() {
    procd_open_instance
    procd_set_param command /bin/sh -c '
        sleep 20
        while true; do
            /usr/bin/wan-failover.sh
            sleep 10
        done
    '
    procd_set_param respawn 3600 5 0
    procd_close_instance
}
P4WF
    chmod 755 "$MNT/etc/init.d/trim-wan-failover" 2>/dev/null || true

    # ---------- 5. procd：WiFi 兜底 ----------
    cat > "$MNT/etc/init.d/trim-wifi-guard" <<'P4WG'
#!/bin/sh /etc/rc.common
START=95
STOP=15
USE_PROCD=1

start_service() {
    procd_open_instance
    procd_set_param command /bin/sh -c '
        sleep 30
        while true; do
            if [ ! -d /sys/class/net/wlan0 ]; then sleep 30; continue; fi
            # OpenWrt 里 wifi 用 ubus，这里只做兜底 up
            ip link set wlan0 up 2>/dev/null
            sleep 30
        done
    '
    procd_set_param respawn 3600 5 0
    procd_close_instance
}
P4WG
    chmod 755 "$MNT/etc/init.d/trim-wifi-guard" 2>/dev/null || true

    # ---------- 6. 启用 ----------
    for s in trim-4g-power trim-4g-net trim-wan-failover trim-wifi-guard; do
        ln -sf "../init.d/$s" "$MNT/etc/rc.d/S99$s" 2>/dev/null || true
    done
    # nca9555 要在最前面（START=18），用 S18 前缀
    ln -sf "../init.d/trim-nca9555" "$MNT/etc/rc.d/S18trim-nca9555" 2>/dev/null || true

    echo "[fix_rootfs] OpenWrt procd 服务已装（4g-power / 4g-net / wan-failover / wifi-guard）"
else
    echo "[fix_rootfs] 非 OpenWrt，跳过 procd 安装"
fi


echo "[fix_rootfs] 全部完成"

# ==========================================================================
# ㉖ preset 白名单 —— 保住构建期创建的软链（仅 Fedora）
#
# 2026-11-30 Fedora 43 实测根因：
#   构建期 ln -sf 到 multi-user.target.wants/ 全部成功，
#   但首次启动时 systemd 执行 "Applying preset policy" +
#   "Populated /etc with preset unit settings"，把软链全删了。
#
#   原因：Fedora 43 自带
#     /usr/lib/systemd/system-preset/99-default-disable.preset
#   内容等价于 "disable *"，所有不在其它 preset 白名单里的服务都会被禁用。
#   我们的 trim-*.service 是构建期新加的，不在白名单里，所以被 disable。
#
#   手动 systemctl enable trim-4g-power 能成功，就是因为绕过了 preset 阶段。
#
# 修复：在 /etc/systemd/system-preset/ 放一个数字更小的 preset 文件
#   （50- 比 99- 先处理，后处理的规则覆盖前面的），显式 enable 我们的服务。
#
# ★ 安装条件：同时满足两条，确保只对 Fedora 生效
#   ① /etc/fedora-release 存在（Fedora 独有）
#   ② 99-default-disable.preset 存在（确认会 preset-all 清空）
#
#   为什么不只判断 ②：
#     RHEL 系（CentOS/Rocky/OpenEuler/Anolis/OpenCloudOS）也从 Fedora 分支，
#     某些版本可能带 99-default-disable.preset，但它们的 preset 默认策略
#     和 Fedora 不同，加了白名单反而可能改变既有行为。
#     判断 /etc/fedora-release 最精确。
#
#   为什么不只判断 ①：
#     万一将来 Fedora 去掉 99-default-disable.preset，装了也是无害，
#     但会多一个无用文件。两个条件同时判断最干净。
# ==========================================================================
FEDORA_PRESET_MARK=0
[ -f "$MNT/etc/fedora-release" ] && FEDORA_PRESET_MARK=1

if [ "$FEDORA_PRESET_MARK" = "1" ] && \
   { [ -f "$MNT/usr/lib/systemd/system-preset/99-default-disable.preset" ] || \
     [ -f "$MNT/lib/systemd/system-preset/99-default-disable.preset" ]; }; then
    mkdir -p "$MNT/etc/systemd/system-preset" 2>/dev/null || true
    cat > "$MNT/etc/systemd/system-preset/50-trim.preset" <<'TRIMPRESETEOF'
# 保留 AIoT-3588A 固件预置的服务，避免 Fedora 的 99-default-disable.preset
# 在首次启动 preset-all 阶段把它们 disable 掉。
enable trim-4g-power.service
enable trim-4g-ip.service
enable trim-4g-apn.service
enable trim-wifi-guard.service
enable trim-nca9555-all.service
enable trim-wan-failover.service
enable trim-fix-p5-flag.service
enable trim-vol-heal.service
enable trim-audio-route.service
enable ext4-growroot.service
enable btrfs-growroot.service
TRIMPRESETEOF
    echo "[fix_rootfs] 已装 50-trim.preset（Fedora + 99-default-disable.preset）"
else
    echo "[fix_rootfs] 跳过 50-trim.preset（fedora=$FEDORA_PRESET_MARK）"
fi

exit 0
