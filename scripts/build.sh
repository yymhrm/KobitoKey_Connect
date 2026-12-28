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
  if [[ "$name" == KobitoKey_left || "$name" == KobitoKey_right ]]; then
    grep -x CONFIG_ZMK_SLEEP=y "$build_dir/zephyr/.config"
    grep -x CONFIG_ZMK_IDLE_SLEEP_TIMEOUT=900000 "$build_dir/zephyr/.config"
    grep -q 'wakeup-source;' "$build_dir/zephyr/zephyr.dts"
    grep -x CONFIG_ZMK_BATTERY_REPORT_INTERVAL=60 "$build_dir/zephyr/.config"
    grep -x CONFIG_POWEROFF=y "$build_dir/zephyr/.config"
  fi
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
      ;;
    muji)  # 小人キー(無印): 左手が親機(コビトコネクトは左手の USB)
      (
      ball_src="$WS/config/src/kobitokey_ball.c"
      orig=$(mktemp)
      cp "$ball_src" "$orig"
      widget_src="$WS/zmk-rgbled-widget/src/widget.c"
      old_widget=$(mktemp)
      cp "$widget_src" "$old_widget"
      activity="$WS/zmk/app/src/activity.c"
      battery="$WS/zmk/app/src/battery.c"
      old_battery=$(mktemp)
      cp "$battery" "$old_battery"
      backup=$(mktemp)
      cp "$activity" "$backup"
      sleep_cfg=$(mktemp --suffix=.conf)
      printf '%s\n' CONFIG_ZMK_SLEEP=y CONFIG_KOBITOKEY_SLEEP=n CONFIG_ZMK_IDLE_SLEEP_TIMEOUT=900000 CONFIG_ZMK_BATTERY_REPORT_INTERVAL=60 > "$sleep_cfg"
      trap 'cp "$old_battery" "$battery"; rm -f "$old_battery"; cp "$backup" "$activity"; rm -f "$backup" "$sleep_cfg"; cp "$orig" "$ball_src"; cp "$old_widget" "$widget_src"; rm -f "$orig" "$old_widget"' EXIT
      python3 - "$ball_src" "$widget_src" "$activity" "$battery" <<'PY'
from pathlib import Path
import sys
ball = Path(sys.argv[1])
def change(s, key, repl):
    if s.count(key) != 1:
        raise RuntimeError("Check source before applying precision variant: " + key)
    return s.replace(key, repl)

s = ball.read_text()
# Keep the original settings fingerprint for compatibility. Apply the two
# initial cursor preferences in RAM only, unless Connect has saved this profile.
s = change(s,'    memcpy(saved, defaults, sizeof(saved));','''    live[0].cpi = 1140;
    live[0].accel = 1;
    live[0].slow_gain = 1000;
    live[0].fast_gain = 4000;
    live[0].slow_speed = 2400;
    live[0].fast_speed = 4800;
    live[0].exponent = 2;
    memcpy(saved, live, sizeof(saved));''')
s = change(s,'static bool loaded_fp_found;', '''static bool loaded_fp_found;
static uint8_t precision_saved;''')
s = change(s,'    if (settings_name_steq(name, "v", NULL) && len == sizeof(loaded)) {','''    if (settings_name_steq(name, "flick1", NULL) && len == 1) {
        uint8_t v;
        precision_saved = read_cb(cb_arg, &v, 1) == 1 && v == 1;
        return 0;
    }
    if (settings_name_steq(name, "v", NULL) && len == sizeof(loaded)) {''')
s = change(s,'        memcpy(live, loaded, sizeof(live));','''        memcpy(live, loaded, sizeof(live));
        if (!precision_saved) {
            live[0].cpi = 1140;
            live[0].accel = 1;
            live[0].slow_gain = 1000;
            live[0].fast_gain = 4000;
            live[0].slow_speed = 2400;
            live[0].fast_speed = 4800;
            live[0].exponent = 2;
        }''')
s = change(s,'        ret = settings_save_one("kcball/fp", &fp, sizeof(fp));','''        ret = settings_save_one("kcball/fp", &fp, sizeof(fp));
        if (!ret) {
            const uint8_t one = 1;
            ret = settings_save_one("kcball/flick1", &one, 1);
        }''')
s = change(s,'    settings_delete("kcball/fp");','''    settings_delete("kcball/fp");
    settings_delete("kcball/flick1");''')
# Normalize both 2200 CPI sensors to 760 CPI (19/55).
s = change(s,'scale(v, 10, div10,','scale(v, 19, 55 * div10,')
s = change(s,'scale(event->value, 1, KEYS_DIV,','scale(event->value, 19, 55 * KEYS_DIV,')
# Round to nearest, carry signed error (including on reversal). No changes to left.
s = change(s,'static int32_t cursor(','''static int32_t precision_scale(int32_t v, int32_t mul, int32_t div, int32_t *rem) {
    int64_t sum = (int64_t)v * mul + *rem;
    /* Exact half counts stay pending; a zero sample cannot emit alternating +/-1. */
    int32_t half = (div - 1) / 2;
    int32_t out = (sum + (sum < 0 ? -half : half)) / div;
    *rem = (int32_t)(sum - (int64_t)out * div);
    return out;
}

static int32_t cursor(''')
s = change(s,'v = scale(v, r->cpi, hw_cpi[side], &s->cpi_rem[axis]);',
           'v = (side == 0 ? precision_scale : scale)(v, r->cpi, hw_cpi[side], &s->cpi_rem[axis]);')
for axis in ['nx','ny']:
    s = change(s,'const int32_t '+axis+' = scale(1,','const int32_t '+axis+' = (side == 0 ? precision_scale : scale)(1,')
s = change(s, 'static int rotate(int side, struct input_event *event) {', '''/* Right cursor: derive one gain from both raw axes per synced sensor
 * report. No trailing average, no added movement after release. */
static uint32_t flick_length(int32_t x, int32_t y) {
    uint64_t v = (int64_t)x*x + (int64_t)y*y;
    uint32_t r = 0;
    for (uint32_t b = 1u << 30; b; b >>= 2) {
        if (v >= r + b) {
            v -= r + b;
            r = (r >> 1) + b;
        } else {
            r >>= 1;
        }
    }
    return r + (v > r);
}
static void flick_pair(int32_t x, int32_t y, int32_t *nx, int32_t *ny) {
    static int64_t prev;
    static int32_t err[2];
    struct resolved cfg;
    resolve(0, &cfg);
    if (cfg.mode != KOBITOKEY_BALL_CURSOR || !cfg.accel) {
        prev = 0;
        err[0] = err[1] = 0;
        return;
    }
    int64_t now = k_uptime_get();
    int64_t dt = now - prev;
    /* The first packet after rest should accelerate too. Treat it as
     * a nominal 10 ms packet. Never amplify sub-ms scheduling jitter. */
    if (!prev || dt > 24) {
        dt = 10;
        err[0] = err[1] = 0;
    }
    prev = now;
    if (dt < 10) dt = 10;
    uint32_t speed = (uint64_t)flick_length(x,y) * cfg.cpi * 1000 /
                     ((uint64_t)hw_cpi[0] * dt);
    uint32_t gain = gain_for(&live[0], speed);
    if (gain == 1000) {
        err[0] = err[1] = 0;
        return;
    }
    *nx = precision_scale(*nx, gain, 1000, &err[0]);
    *nx = CLAMP(*nx, -8000, 8000);
    *ny = precision_scale(*ny, gain, 1000, &err[1]);
    *ny = CLAMP(*ny, -8000, 8000);
}

static int rotate(int side, struct input_event *event) {''')
s = change(s, 'if (!ROT_DEVICES || (d == 0 && !r->held))', 'if (!ROT_DEVICES || (side != 0 && d == 0 && !r->held))')
for axis in ['nx','ny']:
    s = change(s,'const int32_t '+axis+' = (side == 0 ?', 'int32_t '+axis+' = (side == 0 ?')
s = change(s,'    input_report(rot_dev[side], INPUT_EV_REL, INPUT_REL_MISC, nx, false, K_NO_WAIT);','''    if (side == 0) flick_pair(x, y, &nx, &ny);
    input_report(rot_dev[side], INPUT_EV_REL, INPUT_REL_MISC, nx, false, K_NO_WAIT);''')
s = change(s, '    if (!r->accel) {', '    if (side == 0 || !r->accel) {')
ball.write_text(s)
# Only in the original XIAO build, integrate into the pinned widget's LED owner.
widget = Path(sys.argv[2])
w = widget.read_text()
marker = 'extern void led_process_thread('
w = '''#include <hal/nrf_gpio.h>
#include <hal/nrf_power.h>
''' + w
w = change(w, marker, '''

/* Original XIAO BLE: monitor the charger, never drive CHG or change charge current.
 * The onboard USB regulator senses VBUS even on the BLE-only half.
 * Reuse the widget thread so queued blinks and active layers retain priority. */
/* The existing ZMK activity tick signals VBUS edges on either half. */
void white_usb_refresh(void) {
    struct blink_item redraw = {0};
    k_msgq_put(&led_msgq, &redraw, K_NO_WAIT);
}
static bool white_plugged(void) {
    return (NRF_POWER->USBREGSTATUS & POWER_USBREGSTATUS_VBUSDETECT_Msk) != 0;
}
static uint8_t white_rest_color(void) {
    if (led_layer_color) {
        return led_layer_color;
    }
    if (!(NRF_POWER->USBREGSTATUS & POWER_USBREGSTATUS_VBUSDETECT_Msk)) {
        return 0;
    }
    const uint32_t pin = NRF_GPIO_PIN_MAP(0, 17);
    nrf_gpio_cfg_input(pin, NRF_GPIO_PIN_PULLUP);
    k_busy_wait(30);
    const bool charging = nrf_gpio_pin_read(pin) == 0;
    nrf_gpio_cfg_default(pin);
    return charging ? 3 : 2;
}
''' + marker)
w = change(w, '        k_msgq_get(&led_msgq, &blink, K_FOREVER);', '''        if (k_msgq_get(&led_msgq, &blink, white_plugged() ? K_SECONDS(2) : K_FOREVER) != 0) {
            set_rgb_leds(white_rest_color(), 0);
            continue;
        }''')
w = change(w, 'set_rgb_leds(led_layer_color,', 'set_rgb_leds(white_rest_color(),')
w = change(w, 'set_rgb_leds(blink.color, 0);', 'set_rgb_leds(white_rest_color(), 0);')
widget.write_text(w)

activity = Path(sys.argv[3])
a = activity.read_text()
start = a.index("bool is_usb_power_present(void) {")
end = a.index("}", start) + 1
a = a[:start] + '''#include <hal/nrf_power.h>
extern void white_usb_refresh(void);
extern void white_battery_power_changed(bool powered);
bool is_usb_power_present(void) {
    return (NRF_POWER->USBREGSTATUS & POWER_USBREGSTATUS_VBUSDETECT_Msk) != 0;
}''' + a[end:]
hook = "void activity_work_handler(struct k_work *work) {"
a = change(a, hook, hook + '''
    static bool was_powered;
    bool powered = is_usb_power_present();
    if (powered != was_powered) {
        was_powered = powered;
        activity_last_uptime = k_uptime_get();
        white_usb_refresh();
        white_battery_power_changed(powered);
    }''')
activity.write_text(a)

# Both halves: preserve the existing ZMK measurement timer in USB idle.
# Use the same VBUS signal as sleep and LEDs, even without USB HID.
battery = Path(sys.argv[4])
b = battery.read_text()
marker = 'static int zmk_battery_init(void) {'
b = change(b, marker, '''extern bool is_usb_power_present(void);
void white_battery_power_changed(bool powered) {
    if (powered || zmk_activity_get_state() == ZMK_ACTIVITY_ACTIVE) {
        zmk_battery_start_reporting();
    } else {
        k_timer_stop(&battery_timer);
    }
}

''' + marker)
b = change(b, '        case ZMK_ACTIVITY_IDLE:', '''        case ZMK_ACTIVITY_IDLE:
            if (is_usb_power_present()) {
                return 0;
            }
            k_timer_stop(&battery_timer);
            return 0;''')
battery.write_text(b)
PY
      build_one KobitoKey_left  "KobitoKey_left rgbled_adapter" kobitokey-connect-usb "$sleep_cfg"
      build_one KobitoKey_right "KobitoKey_right rgbled_adapter" "" "$sleep_cfg"
      )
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

