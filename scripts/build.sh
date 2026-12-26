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

# Stop before sensor traffic and IRQ enable, after normal bus setup.
driver.write_text(inject(driver.read_text(), '    ret = paw32xx_configure(dev);',
    '    ret = -ENODEV; /* METER6 takes ownership at application level */'))
h = motor.read_text()
h = inject(h, 'kobitokey_haptic_pulse_rel(event->value);',
           'return; /* Keep the diagnostic pulse count unambiguous. */')
motor.write_text(h)
PY
        cat >> "$motor" <<'DIAG'


#include <hal/nrf_gpio.h>
enum { M6_DATA=4, M6_CLK=5, M6_CS=9 };
static unsigned m6_phase, m6_extra;
static void m6_step(struct k_work *work);
static void m6_buzz(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(m6_timer, m6_step);
static K_WORK_DELAYABLE_DEFINE(m6_pulse, m6_buzz);
static void m6_buzz(struct k_work *work)
{
    ARG_UNUSED(work);
    kobitokey_haptic_effect(CONFIG_KOBITOKEY_HAPTIC_BOOT_EFFECT_LONG);
    if (m6_extra) {
        m6_extra--;
        k_work_reschedule(&m6_pulse, K_MSEC(700));
    }
}
static void m6_step(struct k_work *work)
{
    ARG_UNUSED(work);
    /* SENSOR UNPLUGGED. Start without probes. Never drive a line
     * that fails the weak bias checks. Leave SPI clock/select idle. */
    static unsigned fault;
    static bool armed;
    unsigned high = !m6_phase;
    if (!armed && !fault) {
        NRF_SPIM0->ENABLE = 0;
        nrf_gpio_pin_set(M6_CS);
        nrf_gpio_cfg_output(M6_CS);
        nrf_gpio_pin_set(M6_CLK);
        nrf_gpio_cfg_output(M6_CLK);
        for (int i=0; i<4 && !fault; ++i) {
            nrf_gpio_cfg_input(M6_DATA,NRF_GPIO_PIN_PULLDOWN);
            k_busy_wait(200);
            if (nrf_gpio_pin_read(M6_DATA)) { fault=3; break; }
            nrf_gpio_cfg_input(M6_DATA,NRF_GPIO_PIN_PULLUP);
            k_busy_wait(200);
            if (!nrf_gpio_pin_read(M6_DATA)) { fault=3; break; }
        }
        armed = !fault;
    }
    else if (!fault && !!nrf_gpio_pin_read(M6_DATA) != !high) {
        fault=4; /* previous output did not hold */
    }
    if (!fault) {
        nrf_gpio_pin_write(M6_DATA,high);
        nrf_gpio_cfg(M6_DATA,NRF_GPIO_PIN_DIR_OUTPUT,NRF_GPIO_PIN_INPUT_CONNECT,
                     NRF_GPIO_PIN_NOPULL,NRF_GPIO_PIN_S0S1,NRF_GPIO_PIN_NOSENSE);
        k_busy_wait(80);
        if (!!nrf_gpio_pin_read(M6_DATA) != high) fault=4;
    }
    if (fault) nrf_gpio_cfg_input(M6_DATA,NRF_GPIO_PIN_NOPULL);
    unsigned pulses = fault ? fault : (high ? 1 : 2);
    LOG_INF("METER6 D4 target=%u pulses=%u",high,pulses);
    m6_extra = pulses - 1;
    k_work_reschedule(&m6_pulse, K_MSEC(10));
    m6_phase ^= 1;
    k_work_reschedule(&m6_timer, K_SECONDS(6));
}
static int m6_start(void)
{
    k_work_schedule(&m6_timer, K_SECONDS(8));
    return 0;
}
SYS_INIT(m6_start, APPLICATION, 99);
DIAG
        build_one KobitoKeyKai_left_METER6 "KobitoKeyChoKai_left rgbled_adapter" "kobitokey-kai;zmk-usb-logging"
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
