#!/usr/bin/env bash
# ============================================================
#  Miku_kernel_xiaomi_zijin (SM7325 / Linux 5.4.302) 一键编译
#  已集成 KernelSU（drivers/kernelsu -> KernelSU/kernel）
#  用法: ./build.sh --help
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

OUT=out
DIST=dist
JOBS=$(nproc)
LOG=/tmp/zijin-build.log
DO_CONFIG=0
DO_CLEAN=0
DO_MODULES=1
DO_MENUCONFIG=0
DO_CONFIG_ONLY=0
DO_LTO=0

TARGET_KERNEL_VERSION=5.4.302
TARGET_LOCALVERSION=-qgki

usage() {
cat <<'USAGE'
用法: ./build.sh [选项]

默认: 复用 out/.config 做增量编译；out/.config 不存在时自动按
      gki_defconfig + lahaina GKI/QGKI + zijin 片段重新生成。
产物: out/arch/arm64/boot/Image.gz，并复制到 dist/

选项:
  -j N              并行线程数 (默认为 CPU 核心数)
  -c, --config      强制按 gki_defconfig 重新生成配置 (会丢掉 menuconfig 手改)
  -C, --clean       先 make clean (保留 .config) 再全量重编
  -o, --config-only 只生成/校验配置，不编译
  -m, --menuconfig  打开 menuconfig
  -M, --no-modules  不编译 .ko 模块 (默认会编)
  -L, --lto         打开 LTO + CFI (默认关闭：LTO 链接单线程、吃内存，容易卡在 vmlinux.o)
  -h, --help        显示本帮助

编译环境:
  ARCH=arm64, LLVM=1 + LLVM_IAS=1 (clang 集成汇编器)
  工具链优先级: $ROOT/toolchain/bin/clang > clang13 r428724 > clang r416183b
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config)       DO_CONFIG=1; shift ;;
    -C|--clean)        DO_CLEAN=1; shift ;;
    -o|--config-only)  DO_CONFIG_ONLY=1; shift ;;
    -m|--menuconfig)   DO_MENUCONFIG=1; shift ;;
    -M|--no-modules)   DO_MODULES=0; shift ;;
    -L|--lto)          DO_LTO=1; shift ;;
    -j)                JOBS="$2"; shift 2 ;;
    -j*)               JOBS="${1#-j}"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "!! 未知参数: $1"; usage; exit 1 ;;
  esac
done

# ---------------- 工具链 ----------------
CLANG13=/home/juezhi/clang13/clang/host/linux-x86/clang-r428724
CLANG12=/home/juezhi/clang
HOST_GCC=/usr/bin
if [ -x "$SCRIPT_DIR/toolchain/bin/clang" ]; then
  TC="$SCRIPT_DIR/toolchain"
elif [ -x "$CLANG13/bin/clang" ]; then
  TC="$CLANG13"
elif [ -x "$CLANG12/bin/clang" ]; then
  TC="$CLANG12"
else
  echo "!! 找不到 clang 工具链"; exit 1
fi

export ARCH=arm64
export SUBARCH=arm64
export TARGET_PRODUCT=zijin
export LLVM=1
export LLVM_IAS=1
export CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm
export OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip READELF=llvm-readelf
export HOSTCC=$HOST_GCC/gcc HOSTCXX=$HOST_GCC/g++ HOSTLD=$HOST_GCC/ld HOSTAR=$HOST_GCC/ar
export PATH="$TC/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C TZ=UTC
# qcacld 在 clang13 下有一处 -Wunused-function，别让 -Werror 拦住 bring-up
export KCFLAGS="${KCFLAGS:--Wno-error}"
hash -r

MK=(make O="$OUT" ARCH=arm64 SUBARCH=arm64 TARGET_PRODUCT=zijin
    LLVM=1 LLVM_IAS=1 CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm
    OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip READELF=llvm-readelf
    HOSTCC="$HOSTCC" HOSTCXX="$HOSTCXX" HOSTLD="$HOSTLD" HOSTAR="$HOSTAR"
    KCFLAGS="$KCFLAGS" LOCALVERSION=)

regen_config() {
  echo ">> 用 gki_defconfig + lahaina GKI/QGKI + zijin 片段生成配置"
  mkdir -p "$OUT" "$DIST"
  "${MK[@]}" gki_defconfig || exit 1
  sed 's/=m$/=y/g' arch/arm64/configs/vendor/lahaina_GKI.config > "$OUT/lahaina_GKI_allyes.config"
  scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT/.config" \
    "$OUT/lahaina_GKI_allyes.config" \
    arch/arm64/configs/vendor/lahaina_QGKI.config \
    arch/arm64/configs/vendor/zijin_QGKI.config || exit 1

  # 版本字符串、模块 ABI、调试信息
  scripts/config --file "$OUT/.config" \
    --set-str LOCALVERSION "$TARGET_LOCALVERSION" \
    --disable LOCALVERSION_AUTO \
    --enable MODVERSIONS \
    --enable MODULE_UNLOAD \
    --enable PREEMPT \
    --enable IKCONFIG \
    --enable IKCONFIG_PROC \
    --enable CMDLINE_EXTEND \
    --set-str CMDLINE "ramoops_memreserve=4M" \
    --disable LEDS_QPNP_VIBRATOR_LDO

  # LTO：默认关闭（LTO+CFI 链接阶段单线程、吃内存，容易长时间卡在 vmlinux.o）。-L 可重新打开
  if [ "$DO_LTO" = 1 ]; then
    scripts/config --file "$OUT/.config" \
      --enable LTO_CLANG --enable LTO_CLANG_THIN \
      --enable CFI_CLANG --enable CFI_CLANG_SHADOW
  else
    scripts/config --file "$OUT/.config" \
      --disable LTO_CLANG --disable LTO_CLANG_THIN --disable LTO_CLANG_FULL \
      --disable CFI_CLANG --disable CFI_CLANG_SHADOW --disable SHADOW_CALL_STACK
  fi

  # 出厂 A14 的 vendor 模块 CRC 对不上，把关键驱动编进 Image 本体
  scripts/config --file "$OUT/.config" \
    --enable FINGERPRINT_GOODIX_FOD \
    --enable TOUCHSCREEN_GOODIX_BRL_9916 \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_CORE \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_DEVICE \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_DIAGNOSTIC \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_REFLASH \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_S3908P \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_SPI \
    --enable TOUCHSCREEN_SYNAPTICS_TCM_TESTING \
    --enable TOUCHSCREEN_XIAOMI_TOUCHFEATURE \
    --enable QTI_BATTERY_CHARGER_ODIN \
    --enable CNSS2 \
    --enable CNSS_QMI_SVC \
    --enable ICNSS2 \
    --enable QCA_CLD_WLAN \
    --enable MI_HARDWARE_ID \
    --enable LEDS_QTI_FLASH \
    --enable IR_SPI \
    --enable MSM_BT_POWER \
    --enable BTFM_SLIM \
    --enable SLIMBUS \
    --enable SLIMBUS_MSM_NGD

  # KernelSU（片段里已写，这里再兜一次，防止被上层片段覆盖）
  scripts/config --file "$OUT/.config" \
    --enable KSU \
    --enable KSU_LSM_SECURITY_HOOKS \
    --enable KSU_FEATURE_ADBROOT
}

check_config() {
  echo ">> 关键配置项:"
  for k in KSU KSU_LSM_SECURITY_HOOKS SECURITY_SELINUX SECCOMP KALLSYMS KALLSYMS_ALL MODULES LTO_CLANG CFI_CLANG PREEMPT IKCONFIG_PROC; do
    v=$(grep -m1 -E "^(CONFIG_$k=|# CONFIG_$k is not set)" "$OUT/.config" 2>/dev/null)
    [ -n "$v" ] && echo "   $v"
  done
  if ! grep -qx 'CONFIG_KSU=y' "$OUT/.config"; then
    echo "!! KernelSU 没有进 .config，请检查 arch/arm64/configs/vendor/zijin_QGKI.config"
    exit 1
  fi
  rel=$("${MK[@]}" -s kernelrelease)
  echo ">> kernelrelease: $rel"
  if [ "$rel" != "$TARGET_KERNEL_VERSION$TARGET_LOCALVERSION" ]; then
    echo "!! 版本字符串不符合预期: $rel"
    exit 1
  fi
}

if [ "$DO_MENUCONFIG" = 1 ]; then
  "${MK[@]}" menuconfig
  exit $?
fi

mkdir -p "$OUT" "$DIST"
if [ "$DO_CONFIG" = 1 ] || [ ! -f "$OUT/.config" ]; then
  regen_config
fi
echo ">> 同步配置: olddefconfig"
"${MK[@]}" olddefconfig || exit 1
check_config

if [ "$DO_CONFIG_ONLY" = 1 ]; then
  echo ">> --config-only: 退出（未编译）"
  exit 0
fi

if [ "$DO_CLEAN" = 1 ]; then
  echo ">> make clean (保留 .config)"
  "${MK[@]}" clean || exit 1
fi

echo ">> 编译 Image.gz  (-j$JOBS, 日志 $LOG)"
: > "$LOG"
"${MK[@]}" -j"$JOBS" Image.gz 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}

if [ "$rc" -eq 0 ] && [ "$DO_MODULES" = 1 ]; then
  echo ">> 编译模块 (-j$JOBS)"
  "${MK[@]}" -j"$JOBS" modules 2>&1 | tee -a "$LOG"
  rc=${PIPESTATUS[0]}
fi

echo
echo "================ 结果 ================"
if [ "$rc" -eq 0 ]; then
  cp -f "$OUT/arch/arm64/boot/Image.gz" "$DIST/" 2>/dev/null
  cp -f "$OUT/arch/arm64/boot/Image"    "$DIST/" 2>/dev/null
  cp -f "$OUT/System.map"               "$DIST/" 2>/dev/null
  cp -f "$OUT/.config"                  "$DIST/kernel.config" 2>/dev/null
  ls -lh "$DIST" | sed -n '1,20p'
  echo
  echo ">> KSU 编译进内核: $(grep -c 'kernelsu/ksu.o' "$LOG" 2>/dev/null) 次编译记录"
else
  echo "编译失败，错误统计（前 20 个文件）:"
  grep -E "error:|fatal error:" "$LOG" | sed 's|^\.\./||' | cut -d: -f1 | sort | uniq -c | sort -rn | head -n 20
  echo "-------- error 总数: $(grep -cE 'error:' "$LOG") --------"
  echo "完整日志: $LOG"
fi
exit "$rc"
