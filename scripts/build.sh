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
      # Extra image only: restore both sources before any subsequent target.
      (
        set -eu
        ov="$WS/config/boards/shields/KobitoKeyChoKai/KobitoKeyChoKai_right.overlay"
        ball="$WS/config/src/kobitokey_ball.c"
        bak=$(mktemp -d)
        cp "$ov" "$bak/overlay"
        cp "$ball" "$bak/ball"
        trap 'cp "$bak/overlay" "$ov"; cp "$bak/ball" "$ball"; rm -f "$bak/overlay" "$bak/ball"; rmdir "$bak"' EXIT
        python3 - "$ov" "$ball" <<'PY'
from pathlib import Path
import sys
ov, ball = map(Path, sys.argv[1:])
def change(s, key, repl):
    if s.count(key) != 1:
        raise RuntimeError("Check source before applying precision variant: " + key)
    return s.replace(key, repl)

# No rounding in paw32xx_rotate_xy: do the entire configured rotation
# in kc_ball, which carries fractional counts across reports.
o = ov.read_text()
for a,b in [('res-cpi = <760>;', 'res-cpi = <1520>;'),
            ('hw-cpi = <760 760>;', 'hw-cpi = <1520 760>;'),
            ('rotation-angle = <25>;', 'rotation-angle = <0>;'),
            ('hw-rotation = <25 (-25)>;', 'hw-rotation = <0 (-25)>;')]:
    o = change(o,a,b)
ov.write_text(o)
s = ball.read_text()
# Keep the original settings fingerprint for compatibility. Apply the two
# initial cursor preferences in RAM only, unless Connect has saved this profile.
s = change(s,'    memcpy(saved, defaults, sizeof(saved));','''    live[0].cpi = 1140;
    live[0].accel = 0;
    memcpy(saved, live, sizeof(saved));''')
s = change(s,'static bool loaded_fp_found;', '''static bool loaded_fp_found;
static uint8_t precision_saved;''')
s = change(s,'    if (settings_name_steq(name, "v", NULL) && len == sizeof(loaded)) {','''    if (settings_name_steq(name, "precision1", NULL) && len == 1) {
        uint8_t v;
        precision_saved = read_cb(cb_arg, &v, 1) == 1 && v == 1;
        return 0;
    }
    if (settings_name_steq(name, "v", NULL) && len == sizeof(loaded)) {''')
s = change(s,'        memcpy(live, loaded, sizeof(live));','''        memcpy(live, loaded, sizeof(live));
        if (!precision_saved) {
            live[0].cpi = 1140;
            live[0].accel = 0;
        }''')
s = change(s,'        ret = settings_save_one("kcball/fp", &fp, sizeof(fp));','''        ret = settings_save_one("kcball/fp", &fp, sizeof(fp));
        if (!ret) {
            const uint8_t one = 1;
            ret = settings_save_one("kcball/precision1", &one, 1);
        }''')
s = change(s,'    settings_delete("kcball/fp");','''    settings_delete("kcball/fp");
    settings_delete("kcball/precision1");''')
# Preserve physical distances for right-hand non-cursor roles.
s = change(s,'scale(v, 10, div10,','scale(v, 10, side == 0 ? 2 * div10 : div10,')
s = change(s,'scale(event->value, 1, KEYS_DIV,','scale(event->value, 1, side == 0 ? 2 * KEYS_DIV : KEYS_DIV,')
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
ball.write_text(s)
PY
        build_one KobitoKeyKai_right_Precision "KobitoKeyChoKai_right rgbled_adapter" "kobitokey-connect-usb;kobitokey-kai"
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
