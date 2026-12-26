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

d = '#include <zephyr/sys/atomic.h>\natomic_t kai_id_ok, kai_irq_seen;\n' + driver.read_text()
d = inject(d, 'break; // Device is ready', 'atomic_set(&kai_id_ok, 1); break; // Device is ready')
d = inject(d, '// Disable interrupts while timer is active',
           'atomic_set(&kai_irq_seen, 1); // Disable interrupts while timer is active')
driver.write_text(d)

h = motor.read_text()
h = inject(h, 'static void kobitokey_haptic_local_input_cb(',
           'static atomic_t kai_xy_seen;\nstatic void kobitokey_haptic_local_input_cb(')
h = inject(h, '!atomic_get(&local_ball_on)', 'event->dev != DEVICE_DT_GET(DT_NODELABEL(tb_left))')
h = inject(h, 'kobitokey_haptic_pulse_rel(event->value);', 'atomic_set(&kai_xy_seen, 1);')
motor.write_text(h)
PY
        cat >> "$motor" <<'DIAG'

/* PAW3222, Kai left only. No configuration writes. Ignore motion during
 * the pattern and for one second after the motor stops. */
extern atomic_t kai_id_ok, kai_irq_seen;
static unsigned kai_remaining;
static void kai_arm(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(kai_clear, kai_arm);
static void kai_report(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(kai_work, kai_report);

static void kai_report(struct k_work *work)
{
    ARG_UNUSED(work);
    if (!kai_remaining) {
        if (!atomic_get(&kai_id_ok)) {
            kai_remaining = 1; /* ID not confirmed */
        } else if (!device_is_ready(DEVICE_DT_GET(DT_NODELABEL(tb_left)))) {
            kai_remaining = 2; /* ID matched, driver failed */
        } else if (atomic_get(&kai_xy_seen)) {
            kai_remaining = 5; /* nonzero input */
        } else if (atomic_get(&kai_irq_seen)) {
            kai_remaining = 4; /* motion IRQ only */
        } else {
            kai_remaining = 3; /* ready, no motion IRQ */
        }
    }
    kobitokey_haptic_effect(CONFIG_KOBITOKEY_HAPTIC_BOOT_EFFECT_LONG);
    kai_remaining--;
    if (!kai_remaining) {
        k_work_reschedule(&kai_clear, K_MSEC(1300));
    }
    k_work_reschedule(&kai_work, K_MSEC(kai_remaining ? 700 : 8000));
}

static void kai_arm(struct k_work *work)
{
    ARG_UNUSED(work);
    atomic_clear(&kai_irq_seen);
    atomic_clear(&kai_xy_seen);
}

static int kai_diag_start(void)
{
    k_work_schedule(&kai_clear, K_SECONDS(3));
    k_work_schedule(&kai_work, K_SECONDS(10));
    return 0;
}
SYS_INIT(kai_diag_start, APPLICATION, 99);
DIAG
        build_one KobitoKeyKai_left_DIAG "KobitoKeyChoKai_left rgbled_adapter" kobitokey-kai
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
