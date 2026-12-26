#!/usr/bin/env bash
# 小人キー 公開版のビルド手順(1本)。zmkfirmware/zmk-build-arm:3.5 のコンテナの中で動かす。
#   手元:   scripts/local-build.sh が docker でこれを呼ぶ
#   GitHub: .github/workflows/build.yml がこれを呼ぶ
#
# 使い方: build.sh <対象>...   対象 = cho | kai | muji | reset | all | log
#   WS  … west のワークスペース(この中に config/ がある)。既定 /workspace
#   OUT … できた .uf2 を置く所。既定 /output
#
# ZMK の決まりの GitHub ビルド(build-user-config)を使わないのは、
#   1. ZMK に小さいパッチ(patches/zmk-hold-tap-runtime-term.patch)を当てる。当てないと、
#      コビトコネクトで変えた長押しの判定時間がキーボードで効かない
#   2. 小人キー改の右手は snippet を2つ使う(決まりのビルドは1つしか渡せない)
# ため。
set -euo pipefail

WS="${WS:-/workspace}"
OUT="${OUT:-/output}"
[ $# -gt 0 ] || set -- all
targets=()
for t in "$@"; do [ "$t" = all ] && targets+=(cho kai muji reset) || targets+=("$t"); done
mkdir -p "$OUT"

cd "$WS"
if [ ! -d "$WS/.west" ]; then
  west init -l "$WS/config"
fi

# 前の試しで書き換えたファイルが残っていると west update が止まるので、先に戻す
for repo in "$WS/zmk" "$WS/zmk-driver-paw3222"; do
  if [ -d "$repo/.git" ]; then
    git -C "$repo" checkout -- .
    git -C "$repo" clean -fd >/dev/null
  fi
done

west update --fetch-opt=--filter=tree:0

# 長押しの判定時間・連打の判定時間を、コビトコネクトから変えられるようにする
# (kobitokey_hold_tap_term_ms / kobitokey_hold_tap_quick_ms を ZMK の hold-tap が読む)
ht_patch="$WS/config/patches/zmk-hold-tap-runtime-term.patch"
if git -C "$WS/zmk" apply --check "$ht_patch" 2>/dev/null; then
  git -C "$WS/zmk" apply "$ht_patch"
elif ! git -C "$WS/zmk" apply --reverse --check "$ht_patch" 2>/dev/null; then
  echo "ZMK hold-tap term patch does not apply cleanly" >&2
  exit 1
fi

west zephyr-export

build_one() {
  local name="$1" shield="$2" snippet="${3:-}" extra_conf="${4:-}"
  local build_dir="$WS/build/$name"
  local cmake_args=("-DZMK_CONFIG=$WS/config" "-DSHIELD=$shield")
  [ -n "$snippet" ] && cmake_args+=("-DSNIPPET=$snippet")
  [ -n "$extra_conf" ] && cmake_args+=("-DEXTRA_CONF_FILE=$extra_conf")
  west build -p always -s "$WS/zmk/app" -d "$build_dir" -b seeeduino_xiao_ble -- "${cmake_args[@]}"
  cp "$build_dir/zephyr/zmk.uf2" "$OUT/$name.uf2"
  echo "built: $OUT/$name.uf2"
}

for target in "${targets[@]}"; do
  case "$target" in
    cho)   # 超小人キー: 右手が親機(コビトコネクトは右手の USB)
      build_one ChoKobitoKey_right "KobitoKeyChoKai_right rgbled_adapter" kobitokey-connect-usb
      build_one ChoKobitoKey_left  "KobitoKeyChoKai_left rgbled_adapter"
      ;;
    kai)   # 小人キー改: 超と同じで、ジェスチャーパッドだけ止める(snippet kobitokey-kai)
      build_one KobitoKeyKai_right "KobitoKeyChoKai_right rgbled_adapter" "kobitokey-connect-usb;kobitokey-kai"
      build_one KobitoKeyKai_left  "KobitoKeyChoKai_left rgbled_adapter" kobitokey-kai
      # Build a separate diagnostic image after the unmodified pair.
      # Keep the generated instrumentation out of subsequent targets.
      (
        set -e
        driver="$WS/zmk-driver-paw3222/src/paw3222.c"
        motor="$WS/config/src/kobitokey_haptic.c"
        backup=$(mktemp -d)
        cp "$driver" "$backup/driver"
        cp "$motor" "$backup/motor"
        trap 'cp "$backup/driver" "$driver"; cp "$backup/motor" "$motor"; rm -f "$backup/driver" "$backup/motor"; rmdir "$backup"' EXIT
        python3 - "$driver" "$motor" <<'PY'
from pathlib import Path
import sys

driver, motor = map(Path, sys.argv[1:])
def inject(s, anchor, replacement):
    if s.count(anchor) != 1:
        raise RuntimeError("Check driver version: " + anchor)
    return s.replace(anchor, replacement)

anchor = 'static int paw32xx_init(const struct device *dev) {'
d = inject(driver.read_text(), anchor, r'''
#include <hal/nrf_gpio.h>
/* Left Kai only. Take over the dedicated SPI0 bus only after failed init.
 * No sensor register writes. SDIO stays input, weak down supplies address 0.
 * P0.04 data, P0.05 clock, P0.09 active-low select per left overlay. */
enum { KDATA=4, KCLK=5, KCS=9 };
unsigned kai_result = 6, kai_cs, kai_idle, kai_clk;
unsigned kai_bytes[4] = {256,256,256,256};

static unsigned kai_level(unsigned pin, unsigned high)
{
    nrf_gpio_pin_write(pin,high);
    k_busy_wait(10);
    return !!nrf_gpio_pin_read(pin);
}
static unsigned kai_bias(nrf_gpio_pin_pull_t pull)
{
    nrf_gpio_cfg_input(KDATA,pull);
    k_busy_wait(30);
    return !!nrf_gpio_pin_read(KDATA);
}
static unsigned kai_id(nrf_gpio_pin_pull_t pull)
{
    unsigned v = 0;
    kai_bias(NRF_GPIO_PIN_PULLDOWN);
    if (kai_level(KCS,0)) return 256;
    for (int i=0;i<8;i++) {
        kai_level(KCLK,0);
        kai_level(KCLK,1);
    }
    kai_bias(pull);
    for (int i=0;i<8;i++) {
        kai_level(KCLK,0);
        v = (v<<1) | !!nrf_gpio_pin_read(KDATA);
        kai_level(KCLK,1);
    }
    if (!kai_level(KCS,1)) return 256;
    k_busy_wait(100);
    return v;
}
static void kai_line_test(void)
{
    NRF_SPIM0->ENABLE = 0;
    nrf_gpio_cfg_input(KDATA,NRF_GPIO_PIN_NOPULL);
    nrf_gpio_pin_set(KCS);
    nrf_gpio_cfg(KCS,NRF_GPIO_PIN_DIR_OUTPUT,NRF_GPIO_PIN_INPUT_CONNECT,
                 NRF_GPIO_PIN_NOPULL,NRF_GPIO_PIN_S0S1,NRF_GPIO_PIN_NOSENSE);
    nrf_gpio_pin_set(KCLK);
    nrf_gpio_cfg(KCLK,NRF_GPIO_PIN_DIR_OUTPUT,NRF_GPIO_PIN_INPUT_CONNECT,
                 NRF_GPIO_PIN_NOPULL,NRF_GPIO_PIN_S0S1,NRF_GPIO_PIN_NOSENSE);
    k_busy_wait(100);
    kai_cs = kai_level(KCS,1);
    if (!kai_cs) { kai_result=1; goto done; }
    kai_cs = (kai_cs<<1) | kai_level(KCS,0);
    kai_cs = (kai_cs<<1) | kai_level(KCS,1);
    if (kai_cs!=5) { kai_result=1; goto done; }
    kai_clk = kai_level(KCLK,0);
    kai_clk = (kai_clk<<1) | kai_level(KCLK,1);
    if (kai_clk!=1) goto done;
    kai_idle = kai_bias(NRF_GPIO_PIN_PULLDOWN);
    kai_idle = (kai_idle<<1) | kai_bias(NRF_GPIO_PIN_PULLUP);
    if (kai_idle==3) { kai_result=2; goto done; }
    if (!kai_idle) { kai_result=3; goto done; }
    if (kai_idle!=1) goto done;
    for (int i=0;i<4;i++) {
        kai_bytes[i]=kai_id((i&1)?NRF_GPIO_PIN_PULLUP:NRF_GPIO_PIN_PULLDOWN);
        if (kai_bytes[i]>255) { kai_result=1; goto done; }
        if (kai_bytes[i]==0x30) kai_result=5;
    }
    if (kai_result!=5 && !kai_bytes[0] && kai_bytes[1]==255 &&
        !kai_bytes[2] && kai_bytes[3]==255) kai_result=4;
done:
    nrf_gpio_pin_set(KCS);
    nrf_gpio_pin_set(KCLK);
    nrf_gpio_cfg_input(KDATA,NRF_GPIO_PIN_NOPULL);
}

''' + anchor)
d = inject(d, '    ret = paw32xx_configure(dev);', '''
    ret = paw32xx_configure(dev);
    if (ret == 0) {
        kai_result = 5;
    } else {
        kai_line_test();
    }''')
driver.write_text(d)
h = motor.read_text()
h = inject(h, 'kobitokey_haptic_pulse_rel(event->value);',
           'return; /* Keep the diagnostic pulse count unambiguous. */')
motor.write_text(h)
PY
        cat >> "$motor" <<'DIAG'

extern unsigned kai_result, kai_cs, kai_idle, kai_clk, kai_bytes[4];
static unsigned kai_remaining;
static void kai_report(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(kai_work, kai_report);
static void kai_report(struct k_work *work)
{
    ARG_UNUSED(work);
    if (!kai_remaining) {
        kai_remaining = kai_result;
        LOG_INF("KAI_LINE3 result=%u cs=%u idle=%u clk=%u",
                kai_result,kai_cs,kai_idle,kai_clk);
        LOG_INF("KAI_LINE3 down/up=%x/%x %x/%x (100=untested)",
                kai_bytes[0],kai_bytes[1],kai_bytes[2],kai_bytes[3]);
    }
    kobitokey_haptic_effect(CONFIG_KOBITOKEY_HAPTIC_BOOT_EFFECT_LONG);
    --kai_remaining;
    k_work_reschedule(&kai_work, K_MSEC(kai_remaining ? 700 : 8000));
}

static int kai_diag_start(void)
{
    k_work_schedule(&kai_work, K_SECONDS(8));
    return 0;
}
SYS_INIT(kai_diag_start, APPLICATION, 99);
DIAG
        build_one KobitoKeyKai_left_LINE3 "KobitoKeyChoKai_left rgbled_adapter" "kobitokey-kai;zmk-usb-logging"
      )
      ;;
    muji)  # 小人キー(無印): 左手が親機(コビトコネクトは左手の USB)
      build_one KobitoKey_left  "KobitoKey_left rgbled_adapter" kobitokey-connect-usb
      build_one KobitoKey_right "KobitoKey_right rgbled_adapter"
      ;;
    reset) # 設定を消す(左右どちらにも)
      build_one settings_reset settings_reset
      ;;
    log)   # 調べもの用: USB にログを出す超の左右(コビトコネクトの USB とは同時に使えない)
      build_one ChoKobitoKey_right-logging "KobitoKeyChoKai_right rgbled_adapter" zmk-usb-logging "$WS/config/logging.conf"
      build_one ChoKobitoKey_left-logging  "KobitoKeyChoKai_left rgbled_adapter" zmk-usb-logging "$WS/config/logging.conf"
      ;;
    *)
      echo "Usage: $0 [cho|kai|muji|reset|all|log]..." >&2
      exit 2
      ;;
  esac
done
