#!/bin/bash
# Orin NX/Nano, Tegra234, L4T R35.4.x, extlinux + explicit FDT.
# Pure Bash + standard Linux tools + device-tree-compiler. No Python.+# No automatic reboot. Run 'check', then 'apply', reboot, then 'verify'.
set -Eeuo pipefail
export LC_ALL=C
umask 077

CONFIG=/boot/extlinux/extlinux.conf
BOOTROOT=/boot
DTROOT=/sys/firmware/devicetree/base
USBROOT=/sys/bus/usb/devices
RELEASE=/etc/nv_tegra_release
CMDLINE=/proc/cmdline
STATE=/var/lib/pico-usb2
LOCKFILE=/run/lock/pico-usb2.lock
PAD=/xusb_padctl@3520000
HOST=/xhci@3610000
LABEL_NEW=pico-usb2
ACTION=check
PORT_ARG=
WORK=
WRITE_TMP=

say() { printf '%s\n' "$*"; }
die() { say "STOP: $*" >&2; exit 1; }
cleanup() {
    [[ -z "$WORK" ]] || rm -rf -- "$WORK"
    [[ -z "$WRITE_TMP" ]] || rm -f -- "$WRITE_TMP"
}
sha() { sha256sum -- "$1" | awk '{print $1}'; }
get() { fdtget -t "${4:-s}" "$1" "$2" "$3"; }
status() {
    local value
    if value=$(get "$1" "$2" status 2>/dev/null); then printf '%s' "$value";
    else printf '%s' absent; fi
}
enabled() { [[ "$1" == okay || "$1" == ok || "$1" == absent ]]; }

need_tools() {
    local tool
    for tool in bash awk sed tr cat cp mv mkdir mktemp date dirname basename \
                readlink sha256sum stat chmod sync cmp diff dtc fdtget fdtput; do
        command -v "$tool" >/dev/null || die "缺少 $tool；dtc/fdtget/fdtput 由 device-tree-compiler 提供。"
    done
}

check_platform() {
    [[ $(id -u) == 0 ]] || die '请使用 root 或 sudo 执行。'
    [[ -r "$DTROOT/compatible" && -r "$RELEASE" ]] || die '未找到 Jetson 平台信息。'
    tr '\000' '\n' < "$DTROOT/compatible" | awk '
        $0=="nvidia,tegra234" {t=1}
        $0 ~ /^nvidia,p3767-/ {p=1}
        END {exit !(t && p)}' || die '当前自动方案仅支持 Tegra234 / P3767 Orin NX、Nano。'
    awk '/^# R35 / && /REVISION: 4\./ {ok=1} END {exit !ok}' "$RELEASE" ||
        die '当前版本仅适配 L4T R35.4.x；其他 BSP 请先单独适配。'
    case $(uname -r) in 5.10.*tegra*) ;; *) die '预期使用 5.10.*-tegra 内核。';; esac
    [[ -f "$CONFIG" && ! -L "$CONFIG" ]] || die 'extlinux.conf 缺失或为符号链接，请检查启动配置。'
    if [[ -r "$CMDLINE" ]]; then
        awk '{for(i=1;i<=NF;i++) if($i ~ /^root=\/dev\/(sd|ubd)/) exit 1}' "$CMDLINE" ||
            die '检测到可能位于 USB 磁盘的根文件系统；本脚本不自动调整其 USB 上游。'
    fi
}

read_boot() {
    local count label_count
    count=$(awk 'toupper($1)=="DEFAULT" {n++} END {print n+0}' "$CONFIG")
    [[ "$count" == 1 ]] || die '需要恰好一个 DEFAULT，不能猜测启动项。'
    BOOT_LABEL=$(awk 'toupper($1)=="DEFAULT" {print $2}' "$CONFIG")
    [[ "$BOOT_LABEL" =~ ^[A-Za-z0-9_.-]+$ ]] || die 'DEFAULT 名称格式不支持。'
    label_count=$(awk -v wanted="$BOOT_LABEL" 'toupper($1)=="LABEL" && $2==wanted {n++} END {print n+0}' "$CONFIG")
    [[ "$label_count" == 1 ]] || die 'DEFAULT 对应 LABEL 缺失或重复。'
    awk -v wanted="$BOOT_LABEL" '
        toupper($1)=="LABEL" {inside=($2==wanted)}
        inside {print}' "$CONFIG" > "$WORK/stanza"
    if awk 'toupper($1)=="FDTOVERLAYS" || toupper($1)=="FDTOVERLAY" {found=1} END {exit !found}' "$WORK/stanza"; then
        die '当前启动项含设备树 overlay，请先核对它是否覆盖 USB 配置。'
    fi
    count=$(awk 'toupper($1)=="FDT" {n++} END {print n+0}' "$WORK/stanza")
    [[ "$count" == 1 ]] || die '当前 DEFAULT 启动项必须显式指定一个 FDT，不能从文件名猜 DTB。'
    SOURCE=$(awk 'toupper($1)=="FDT" {if(NF!=2) exit 1; print $2}' "$WORK/stanza") || die 'FDT 格式不支持。'
    case "$SOURCE" in "$BOOTROOT"/*.dtb) ;; *) die '仅支持 /boot 内的绝对 FDT 路径。';; esac
    [[ "$SOURCE" != *'..'* && "$SOURCE" != *[[:space:]]* && -f "$SOURCE" ]] || die 'FDT 路径无效或文件不存在。'
    case $(readlink -f "$SOURCE") in "$BOOTROOT"/*) ;; *) die 'FDT 最终路径不在 /boot 内。';; esac
    for count in LINUX APPEND; do
        [[ $(awk -v key="$count" 'toupper($1)==key {n++} END {print n+0}' "$WORK/stanza") == 1 ]] ||
            die "启动项需要一个 $count，当前格式请单独检查。"
    done
    DEST="${SOURCE%.dtb}-pico-usb2-${PORT}.dtb"
}

discover_port() {
    local dev product vendor pid base parent real root_port chosen via count=0 pico_count=0 pico_dev= pico_parent
    local candidates=() picos=()
    for dev in "$USBROOT"/*; do
        [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
        vendor=$(cat "$dev/idVendor"); pid=$(cat "$dev/idProduct")
        product=$(cat "$dev/product" 2>/dev/null || true)
        if [[ "$product" == *PICO* || "$product" == *Pico* ]]; then
            picos+=("$dev")
        fi
        if [[ "$vendor:$pid" == 2109:0210 ]]; then
            candidates+=("$dev")
        fi
    done
    if [[ -n "$PORT_ARG" ]]; then
        [[ "$PORT_ARG" =~ ^usb3-[0-3]$ ]] || die '--port 只能使用 usb3-0 至 usb3-3。'
        PORT=$PORT_ARG
        say "目标端口：$PORT（由 --port 显式指定，影响该上游分支的所有下游设备）"
        return
    fi
    [[ ${#picos[@]} == 1 ]] || die '自动识别需要恰好一台已枚举的 PICO；连接 PICO 后重试，或已确认映射时显式使用 --port。'
    [[ ${#candidates[@]} == 1 ]] || die '未发现唯一的 VIA 2109:0210 USB3 Hub，不能自动确定分支；已确认映射时可用 --port。'
    pico_dev=${picos[0]}; chosen=${candidates[0]}; base=$(basename "$chosen")
    [[ "$base" =~ ^[0-9]+-([1-4])$ ]] || die 'VIA USB3 Hub 不在根端口直下，此拓扑不自动调整。'
    root_port=${BASH_REMATCH[1]}
    real=$(readlink -f "$chosen")
    [[ "$real" == */3610000.xhci/* || "$real" == */3610000.usb/* ]] || die 'VIA Hub 不属于预期 Tegra xHCI 控制器。'
    pico_parent=$(dirname "$(readlink -f "$pico_dev")")
    if [[ "$(readlink -f "$pico_dev")" == "$real/"* ]]; then
        say '已确认 PICO 当前位于该 VIA USB3 Hub 下。'
    else
        # USB2 and USB3 hub halves enumerate separately. Under the supported
        # single-cable topology require the USB2 PICO parent to be VIA 2210.
        [[ -r "$pico_parent/idVendor" && -r "$pico_parent/idProduct" ]] || die '无法确认 PICO 的上一级 Hub。'
        via="$(cat "$pico_parent/idVendor"):$(cat "$pico_parent/idProduct")"
        [[ "$via" == 2109:2210 ]] || die 'PICO 的 USB2 父级不是本方案已适配的 VIA 2109:2210。'
        [[ "$(cat "$pico_dev/speed")" == 480 ]] || die 'PICO 不在预期的 USB2/VIA 分支。'
        say 'PICO 当前在 VIA 2210 的 USB2 分支；按唯一 VIA 0210 USB3 分支确定目标。'
        say '此自动关联仅适用于当前这种单条 VIA 特殊线拓扑；多个相同 Hub 不自动猜测。'
    fi
    PORT="usb3-$((root_port - 1))"
    say "目标端口：$PORT（VIA USB 路径 $base，USB3 根 Hub Port $root_port）"
}

validate_tree() {
    local file=$1 name handle type lane cells phandle seen=' ' i
    local names=() refs=()
    get "$file" / compatible | tr ' ' '\n' | awk '$0=="nvidia,tegra234" {ok=1} END {exit !ok}' || die 'DTB 不是 Tegra234。'
    enabled "$(status "$file" "$HOST")" || die 'DTB 中 xHCI 未启用。'
    # Read both required nodes explicitly; absence must not be mistaken for
    # an enabled node whose optional status property is absent.
    fdtget -p "$file" "$PAD/ports/$PORT" >/dev/null || die 'DTB 中目标 USB3 port 不存在。'
    fdtget -p "$file" "$PAD/pads/usb3/lanes/$PORT" >/dev/null || die 'DTB 中目标 USB3 lane 不存在。'
    enabled "$(status "$file" "$PAD/ports/$PORT")" || die "DTB 中 $PORT port 已禁用，请检查是否已有 USB2 配置。"
    enabled "$(status "$file" "$PAD/pads/usb3/lanes/$PORT")" || die "DTB 中 $PORT lane 已禁用。"
    read -r -a names <<< "$(get "$file" "$HOST" phy-names)"
    read -r -a refs <<< "$(get "$file" "$HOST" phys x)"
    [[ ${#names[@]} -gt 0 && ${#names[@]} == ${#refs[@]} ]] || die 'PHY 列表长度不一致，或使用了带参数 PHY。'
    local found=0 usb2=0
    for ((i=0; i<${#names[@]}; i++)); do
        name=${names[i]}; handle=${refs[i]}
        [[ "$name" =~ ^usb[23]-[0-3]$ && "$handle" =~ ^[0-9a-fA-F]+$ ]] || die '不支持当前 PHY 命名或引用格式。'
        [[ "$seen" != *" $name "* ]] || die 'phy-names 有重复项。'
        seen="$seen$name "
        type=${name%-*}; lane="$PAD/pads/$type/lanes/$name"
        cells=$(get "$file" "$lane" '#phy-cells' x)
        [[ "$cells" == 0 ]] || die '当前 PHY 使用额外参数，不能按单引用修改。'
        phandle=$(get "$file" "$lane" phandle x)
        [[ $((16#$handle)) == $((16#$phandle)) ]] || die "PHY 名称与引用不匹配：$name。"
        [[ "$name" != "$PORT" ]] || found=1
        if [[ "$name" == usb2-* ]]; then
            enabled "$(status "$file" "$PAD/ports/$name")" || die "USB2 port $name 未启用。"
            enabled "$(status "$file" "$lane")" || die "USB2 lane $name 未启用。"
            usb2=$((usb2 + 1))
        fi
    done
    [[ "$found" == 1 && "$usb2" -gt 0 ]] || die '没有找到目标 USB3 PHY 或可保留的 USB2 PHY。'
    # Do not disable a PHY that an enabled device-mode controller may use.
    local udc
    for udc in /xudc@3550000 /usb@3550000; do
        if fdtget -p "$file" "$udc" >/dev/null 2>&1; then
            if enabled "$(status "$file" "$udc")" &&
               [[ " $(get "$file" "$udc" phy-names 2>/dev/null || true) " == *" $PORT "* ]]; then
                die "启用的 USB device controller $udc 也引用 $PORT，需单独核对。"
            fi
        fi
    done
}

patch_tree() {
    local source=$1 dest=$2 i
    local names=() refs=() kept_names=() kept_refs=()
    validate_tree "$source"
    read -r -a names <<< "$(get "$source" "$HOST" phy-names)"
    read -r -a refs <<< "$(get "$source" "$HOST" phys x)"
    for ((i=0; i<${#names[@]}; i++)); do
        if [[ ${names[i]} != "$PORT" ]]; then
            kept_names+=("${names[i]}"); kept_refs+=("${refs[i]}")
        fi
    done
    cp -- "$source" "$dest"
    fdtput -t s "$dest" "$PAD/ports/$PORT" status disabled
    fdtput -t s "$dest" "$PAD/pads/usb3/lanes/$PORT" status disabled
    fdtput -t s "$dest" "$HOST" phy-names "${kept_names[@]}"
    fdtput -t x "$dest" "$HOST" phys "${kept_refs[@]}"
    [[ $(get "$dest" "$HOST" phy-names) == "${kept_names[*]}" ]] || die '修改后 PHY 名称核对失败。'
    [[ $(get "$dest" "$HOST" phys x) == "${kept_refs[*]}" ]] || die '修改后 PHY 引用核对失败。'
    [[ $(status "$dest" "$PAD/ports/$PORT") == disabled &&
       $(status "$dest" "$PAD/pads/usb3/lanes/$PORT") == disabled ]] || die '目标 port/lane 禁用验证失败。'
}

build_config() {
    local original=$1 stanza=$2 output=$3
    awk -v wanted="$LABEL_NEW" 'toupper($1)=="LABEL" && $2==wanted {found=1} END {exit found}' "$original" ||
        die '已有同名 pico-usb2 启动项但缺少本脚本的状态记录，请先核对。'
    awk -v label="$LABEL_NEW" '
        toupper($1)=="DEFAULT" {print "DEFAULT " label; next}
        {print}' "$original" > "$output"
    printf '\n' >> "$output"
    awk -v label="$LABEL_NEW" -v dest="$DEST" -v port="$PORT" '
        toupper($1)=="LABEL" {print "LABEL " label; next}
        toupper($1)=="MENU" && toupper($2)=="LABEL" {
            print "      MENU LABEL PICO USB2 only - " port " disabled"; menu=1; next}
        toupper($1)=="FDT" {print "      FDT " dest; next}
        {print}' "$stanza" >> "$output"
    # Ensure kernel/initrd/APPEND and any other stanza lines were cloned.
    awk 'toupper($1)!="LABEL" && toupper($1)!="FDT" && !(toupper($1)=="MENU" && toupper($2)=="LABEL") {print}' "$stanza" > "$WORK/stanza.keep.before"
    awk -v label="$LABEL_NEW" '
        toupper($1)=="LABEL" {inside=($2==label)}
        inside && toupper($1)!="LABEL" && toupper($1)!="FDT" && !(toupper($1)=="MENU" && toupper($2)=="LABEL") {print}' "$output" > "$WORK/stanza.keep.after"
    cmp -s "$WORK/stanza.keep.before" "$WORK/stanza.keep.after" || die '新启动项未完整保留原内核参数。'
}

diff_save() {
    local rc=0
    diff -u "$1" "$2" > "$3" || rc=$?
    [[ "$rc" -le 1 ]] || die '生成差异失败。'
}

preflight() {
    say "主机：$(hostname)"
    say "内核：$(uname -r)"
    say "系统：$(head -n 1 "$RELEASE")"
    discover_port
    read_boot
    say "当前默认启动项：$BOOT_LABEL"
    say "源 DTB：$SOURCE"
    say "新 DTB：$DEST"
    say "影响范围：$PORT 的 USB3 上游分支；该分支下所有设备的 SuperSpeed 都会被禁用。"
    [[ ! -e "$DEST" ]] || die '目标 DTB 已存在且没有可复用状态，停止覆盖。'
    dtc -q -I fs -O dtb -o "$WORK/live.dtb" "$DTROOT"
    validate_tree "$WORK/live.dtb"
    validate_tree "$SOURCE"
    # Bootloader may renumber phandles. Compare semantic names, not numeric IDs.
    [[ $(get "$SOURCE" "$HOST" phy-names) == $(get "$WORK/live.dtb" "$HOST" phy-names) ]] ||
        die '默认启动 DTB 与运行中设备树的 PHY 配置不同，请确认实际启动项。'
    [[ $(get "$SOURCE" "$PAD/ports/$PORT" nvidia,usb2-companion x) == \
       $(get "$WORK/live.dtb" "$PAD/ports/$PORT" nvidia,usb2-companion x) ]] ||
        die '默认 DTB 与运行中 USB2 companion 配置不同。'
    cp -p -- "$CONFIG" "$WORK/config.before"
    cp -p -- "$SOURCE" "$WORK/source.dtb"
    patch_tree "$WORK/source.dtb" "$WORK/target.dtb"
    build_config "$WORK/config.before" "$WORK/stanza" "$WORK/config.after"
    dtc -q -I dtb -O dts -o "$WORK/source.dts" "$WORK/source.dtb"
    dtc -q -I dtb -O dts -o "$WORK/target.dts" "$WORK/target.dtb"
    diff_save "$WORK/source.dts" "$WORK/target.dts" "$WORK/device-tree.diff"
    diff_save "$WORK/config.before" "$WORK/config.after" "$WORK/extlinux.diff"
    say '设备树修改差异：'; cat "$WORK/device-tree.diff"
    say '启动项修改差异：'; cat "$WORK/extlinux.diff"
    say 'CHECK PASS：可以生成独立 USB2 启动项。尚未验证真实硬件重启效果。'
}

atomic_install() {
    local input=$1 output=$2 mode=$3
    WRITE_TMP=$(mktemp "$(dirname "$output")/.pico-usb2.XXXXXX")
    cat "$input" > "$WRITE_TMP"
    chmod "$mode" "$WRITE_TMP"
    sync
    mv -f -- "$WRITE_TMP" "$output"
    WRITE_TMP=
    sync
}

read_state() {
    local validation=${1:-all}
    [[ -f "$STATE/ready" && $(cat "$STATE/ready") == 1 ]] || die "状态记录不完整：$STATE；不要删除备份，先检查。"
    PORT=$(cat "$STATE/port")
    SOURCE=$(cat "$STATE/source-path")
    DEST=$(cat "$STATE/dest-path")
    [[ "$PORT" =~ ^usb3-[0-3]$ && "$SOURCE" == "$BOOTROOT"/*.dtb && "$DEST" == "$BOOTROOT"/*.dtb ]] || die '状态记录格式异常。'
    [[ -z "$PORT_ARG" || "$PORT_ARG" == "$PORT" ]] || die '已有状态的目标端口与 --port 不一致。'
    [[ $(sha "$STATE/config.before") == $(cat "$STATE/config-before.sha256") ]] || die '原始启动配置备份校验失败。'
    # Restoring a valid original configuration must remain possible even
    # when a candidate DTB is damaged. Other actions validate every artifact.
    if [[ "$validation" != rollback ]]; then
        [[ $(sha "$STATE/config.after") == $(cat "$STATE/config-after.sha256") &&
           $(sha "$STATE/source.dtb") == $(cat "$STATE/source.sha256") &&
           $(sha "$STATE/target.dtb") == $(cat "$STATE/target.sha256") ]] || die '备份/候选文件的校验值不一致。'
    fi
}

apply_saved() {
    read_state
    [[ -f "$SOURCE" && $(sha "$SOURCE") == $(cat "$STATE/source.sha256") ]] || die '源 DTB 在准备后发生变化。'
    local conf_sha
    conf_sha=$(sha "$CONFIG")
    if [[ "$conf_sha" == $(cat "$STATE/config-after.sha256") ]]; then
        [[ -f "$DEST" && $(sha "$DEST") == $(cat "$STATE/target.sha256") ]] || die '已设置新启动项，但目标 DTB 校验失败。'
        say '配置已启用，无需重复修改。重启后运行 verify。'
        return
    fi
    [[ "$conf_sha" == $(cat "$STATE/config-before.sha256") ]] || die 'extlinux.conf 已被其他操作修改，停止覆盖。'
    if [[ -e "$DEST" ]]; then
        [[ $(sha "$DEST") == $(cat "$STATE/target.sha256") ]] || die '目标 DTB 存在但内容不同。'
    else
        atomic_install "$STATE/target.dtb" "$DEST" 644
    fi
    atomic_install "$STATE/config.after" "$CONFIG" "$(cat "$STATE/config-mode")"
    say 'APPLY OK：新默认启动项为 pico-usb2，原启动项和源 DTB 均保留。'
    say "备份与差异：$STATE"
    say '尚未重启；请执行 sync 和 reboot。重启后执行本脚本 verify。'
}

apply_new() {
    if [[ -d "$STATE" ]]; then apply_saved; return; fi
    preflight
    [[ $(sha "$CONFIG") == $(sha "$WORK/config.before") &&
       $(sha "$SOURCE") == $(sha "$WORK/source.dtb") ]] || die '检查过程中启动配置或源 DTB 被修改。'
    mkdir -m 700 "$STATE"
    local file
    for file in config.before config.after source.dtb target.dtb device-tree.diff extlinux.diff; do
        cp -p -- "$WORK/$file" "$STATE/$file"
    done
    printf '%s\n' "$PORT" > "$STATE/port"
    printf '%s\n' "$SOURCE" > "$STATE/source-path"
    printf '%s\n' "$DEST" > "$STATE/dest-path"
    stat -c '%a' "$CONFIG" > "$STATE/config-mode"
    sha "$STATE/config.before" > "$STATE/config-before.sha256"
    sha "$STATE/config.after" > "$STATE/config-after.sha256"
    sha "$STATE/source.dtb" > "$STATE/source.sha256"
    sha "$STATE/target.dtb" > "$STATE/target.sha256"
    printf '1\n' > "$STATE/ready"
    sync
    apply_saved
}

rollback() {
    read_state rollback
    local current
    current=$(sha "$CONFIG")
    [[ "$current" == $(cat "$STATE/config-after.sha256") ||
       "$current" == $(cat "$STATE/config-before.sha256") ]] || die '启动配置已有其他修改，不能直接覆盖回滚。'
    atomic_install "$STATE/config.before" "$CONFIG" "$(cat "$STATE/config-mode")"
    say 'ROLLBACK OK：原始 extlinux.conf 已恢复。执行 sync 和 reboot 后生效。'
    say '备份和候选 DTB 保留，可再次运行 apply。'
}

verify() {
    [[ -d "$STATE" ]] || die '没有本脚本的状态记录，无法核验修改目标。'
    read_state
    local ok=1 file name dev product speed real pico_count=0
    for file in "$DTROOT$PAD/ports/$PORT/status" "$DTROOT$PAD/pads/usb3/lanes/$PORT/status"; do
        if [[ -r "$file" && $(tr -d '\000' < "$file") == disabled ]]; then
            say "PASS：运行中节点已禁用 ${file#"$DTROOT"}"
        else say "FAIL：运行中节点未禁用 ${file#"$DTROOT"}"; ok=0; fi
    done
    file="$DTROOT$HOST/phy-names"
    if [[ -r "$file" ]] && ! tr '\000' '\n' < "$file" | awk -v target="$PORT" '$0==target {found=1} END {exit !found}'; then
        say "PASS：运行中的 xHCI 已移除 $PORT PHY"
    else say "FAIL：运行中 xHCI 仍引用 $PORT，或无法读取 PHY 列表"; ok=0; fi
    for dev in "$USBROOT"/*; do
        [[ -r "$dev/idVendor" && -r "$dev/product" && -r "$dev/speed" ]] || continue
        product=$(cat "$dev/product")
        [[ "$product" == *PICO* || "$product" == *Pico* ]] || continue
        pico_count=$((pico_count + 1)); speed=$(cat "$dev/speed"); real=$(readlink -f "$dev")
        say "PICO：$product；路径 $(basename "$dev")；速率 $speed Mbit/s"
        if [[ "$speed" == 480 && ( "$real" == */3610000.xhci/* || "$real" == */3610000.usb/* ) ]]; then
            say 'PASS：该 PICO 当前以 USB2 High-Speed 连接'
        else say 'FAIL：PICO 未以预期 USB2 速率/控制器连接'; ok=0; fi
    done
    if [[ "$pico_count" != 1 ]]; then say 'FAIL：未检测到唯一 PICO，无法完成本方案验收'; ok=0; fi
    if [[ $(sha "$CONFIG") != $(cat "$STATE/config-after.sha256") ||
          ! -f "$DEST" ]]; then
        say 'FAIL：下次启动的配置未指向本次候选配置，或目标 DTB 缺失'; ok=0
    elif [[ $(sha "$DEST") != $(cat "$STATE/target.sha256") ]]; then
        say 'FAIL：目标启动 DTB 已变化'; ok=0
    fi
    command -v lsusb >/dev/null && lsusb -t || true
    [[ "$ok" == 1 ]] || return 1
    say 'VERIFY PASS：运行中 USB3 分支已禁用，PICO 当前为 480M，持久启动配置一致。'
    say '请继续对 PICO 重启、整线拔插、主机重启分别重复 verify，并验证实际业务。'
}

usage() {
    cat <<'EOF'
用法：sudo bash pico-usb2.sh [check|apply|verify|status|rollback] [--port usb3-N]
  check     自动检查平台、当前默认 FDT、VIA/PICO 拓扑及 PHY；展示拟修改差异，不写 /boot。
  apply     检查通过后备份、生成独立 DTB、切换默认启动项；不会自动重启。
  verify    重启后核验运行中节点、PICO 480M 和持久启动配置；不等于业务压力测试。
  status    与 verify 相同。
  rollback  恢复原始启动配置；不会自动重启。
  --port    仅在已确认硬件映射时指定根 USB3 端口，如 usb3-1；不是下游 Hub 端口。
支持范围：P3767 / Tegra234，L4T R35.4.x，5.10.*-tegra，extlinux 显式 FDT。
自动识别范围：一台 PICO、一条 VIA 2109:0210/2210 特殊线、USB3 Hub 在 Tegra 根端口直下。
不能识别时停止，不会默认关闭全部 USB3。不依赖 Python，不修改原始 DTB，不自动安装依赖。
EOF
}

main() {
    ACTION=${1:-check}
    [[ $# == 0 ]] || shift
    case "$ACTION" in -h|--help|help) usage; return;; check|apply|verify|status|rollback) ;; *) usage; exit 2;; esac
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --port) [[ $# -ge 2 ]] || die '--port 缺少值'; PORT_ARG=$2; shift 2;;
            *) die "未知参数：$1";;
        esac
    done
    [[ -z "$PORT_ARG" || "$PORT_ARG" =~ ^usb3-[0-3]$ ]] || die '--port 格式错误。'
    need_tools
    check_platform
    WORK=$(mktemp -d /tmp/pico-usb2.XXXXXX)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'printf "STOP: 第 %s 行执行失败；未自动重启。备份目录：%s\n" "$LINENO" "$STATE" >&2' ERR
    if [[ "$ACTION" == apply || "$ACTION" == rollback ]]; then
        command -v flock >/dev/null || die '缺少 flock（util-linux 软件包）。'
        exec 9>"$LOCKFILE"
        flock -n 9 || die '另一份 pico-usb2 脚本正在修改配置。'
    fi
    case "$ACTION" in
        check)
            if [[ -d "$STATE" ]]; then
                read_state
                if [[ $(sha "$CONFIG") == $(cat "$STATE/config-after.sha256") ]]; then
                    say '该主机已有本脚本的 USB2 启动配置；请重启后运行 verify。'
                elif [[ $(sha "$CONFIG") == $(cat "$STATE/config-before.sha256") ]]; then
                    say '检测到之前的备份，当前配置已回滚；可运行 apply 重新启用。'
                else die '已有状态记录，但启动配置被其他操作修改，请检查备份。'; fi
            else preflight; fi;;
        apply) apply_new;;
        verify|status) verify;;
        rollback) rollback;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
