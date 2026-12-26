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
        backup=$(mktemp -d)
        cp "$driver" "$backup/driver"
        trap 'cp "$backup/driver" "$driver"; rm -f "$backup/driver"; rmdir "$backup"' EXIT
        python3 - "$driver" <<'PY'
from pathlib import Path
import sys

driver = Path(sys.argv[1])
def inject(s, anchor, replacement):
    if s.count(anchor) != 1:
        raise RuntimeError("Check driver version: " + anchor)
    return s.replace(anchor, replacement)

anchor = 'static int paw32xx_init(const struct device *dev) {'
d = inject(driver.read_text(), anchor, r'''
#include <hal/nrf_gpio.h>
/* METER4: no normal sensor transactions or motion IRQ. Dedicated left SPI0.
 * Keep data input-only. Change clock only when select is deasserted.
 * One low slot per line, then an idle reference. */
enum { KDATA=4, KCLK=5, KCS=9 };
static unsigned meter_phase;
static void meter_tick(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(meter_timer, meter_tick);

static void meter_tick(struct k_work *work)
{
    ARG_UNUSED(work);
    unsigned p = meter_phase;
    if (p != 0) {
        nrf_gpio_pin_set(KCS);
        k_busy_wait(20);
    }
    nrf_gpio_pin_write(KCLK, p != 1);
    nrf_gpio_cfg_input(KDATA, p == 2 ? NRF_GPIO_PIN_PULLDOWN : NRF_GPIO_PIN_PULLUP);
    if (p == 0) {
        k_busy_wait(20);
        nrf_gpio_pin_clear(KCS);
    }
    meter_phase = (p + 1) % 4;
    k_work_reschedule(&meter_timer, K_SECONDS(5));
}

static int meter_init(void)
{
    NRF_SPIM0->ENABLE = 0;
    nrf_gpio_pin_set(KCS);
    nrf_gpio_cfg_output(KCS);
    nrf_gpio_cfg_input(KDATA, NRF_GPIO_PIN_PULLUP);
    nrf_gpio_pin_set(KCLK);
    nrf_gpio_cfg_output(KCLK);
    k_work_schedule(&meter_timer, K_SECONDS(5));
    return -ENODEV; /* intentionally unavailable to normal ZMK sensor users */
}

''' + anchor + '\n    return meter_init();\n')
driver.write_text(d)
PY
        build_one KobitoKeyKai_left_METER4 "KobitoKeyChoKai_left rgbled_adapter" "kobitokey-kai;zmk-usb-logging"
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
