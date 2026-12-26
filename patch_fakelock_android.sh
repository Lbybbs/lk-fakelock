#!/system/bin/sh
# ============================================================================
# MTK LK 伪回锁修补 · 安卓端脚本（绿厂系 OPPO / OnePlus / Realme）
#
#   作者: Lbybbs（酷安 @Awa昴）
#   仓库: https://github.com/Lbybbs/lk-fakelock
#   许可: 脚本 MIT / 文档 CC BY-NC-SA 4.0
#   声明: 本项目完全免费公开，禁止倒卖；如果你为它付过钱，说明你被骗了
#
# 用法（默认用户有 su，读不了镜像时会自动借 su）：
#   sh patch_fakelock_android.sh                          # 按提示输入 LK 镜像完整路径
#   sh patch_fakelock_android.sh /sdcard/lk_b.img         # 也可以直接给路径
#   sh patch_fakelock_android.sh /sdcard/lk_b.img --check # 只体检，不写文件
#   sh patch_fakelock_android.sh /sdcard/lk_b.img --only lock,wp
#   sh patch_fakelock_android.sh /sdcard/lk_b.img -o /sdcard/out.img
#
# 输出默认：脚本所在目录下的 lk_fakelock.img
#
# 补丁类别（默认全做）：
#   lock   伪装回锁：全局状态读取 / 锁定状态查询 / 状态 getter / rpmb 状态读取 /
#                    csel 参数强制 / 状态写回校验
#   orange 去黄字  ：cmp wN,#2 ; b.cond -> 同目标无条件 b
#   wp     恢复写入：UFS ioctl 门控 + 参数（0xC2000120 锚点）
#                    ioctl 前 ldr wN,[sp] -> mov wN,#1 ；ioctl 参数 ldr w2 -> mov w2,#0
#   deep   免授权深刷：槽位表 b.lo -> b ；bl2_ext 安全校验函数 -> mov w0,#0; ret
#
# 每个补丁点都同时识别「待补 / 已补」两种形态；已打过的镜像会全部报「已存在」，改写 0 字节。
# 只依赖 toybox 的 od / awk / dd，不需要 Python。
# 只读镜像 + 写一个输出文件，不刷机、不改任何分区。
# ============================================================================
set -u

APP_NAME="lk-fakelock"
VERSION="1.3.1"
AUTHOR="Lbybbs（酷安 @Awa昴）"
REPO_URL="https://github.com/Lbybbs/lk-fakelock"
MANIFEST_URL="https://raw.githubusercontent.com/Lbybbs/lk-fakelock/main/SHA256SUMS"
NOTICE="本项目完全免费公开，禁止倒卖；如果你为它付过钱，说明你被骗了，请退款并举报。"
NOTICE_SHA="fe09b2b2"

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
    fi
}
sha256_str() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        printf '%s' "$1" | shasum -a 256 2>/dev/null | awk '{print $1}'
    fi
}

banner() {
    echo "=================================================================="
    echo " MTK LK 伪回锁修补 · v$VERSION"
    echo " 作者: $AUTHOR"
    echo " $NOTICE"
    echo " 官方仓库: $REPO_URL"
    echo " 刷机有风险，刷前请完整备份 lk_a / lk_b。"
    echo "=================================================================="
    # 声明自校验：被改动过就把地址再喊一遍
    _sha=$(sha256_str "$NOTICE")
    _sha8=$(printf '%s' "$_sha" | cut -c1-8)
    if [ "$_sha8" != "$NOTICE_SHA" ]; then
        echo " [!] 免费声明被改动过，这可能不是官方版本。"
        echo "     官方地址: $REPO_URL"
    fi
}

# 在线校验：拉官方清单比对本文件哈希，对不上只提醒，不阻止使用
net_check() {
    [ "${NO_NET:-0}" -eq 1 ] && return 0
    command -v curl >/dev/null 2>&1 || { echo " （无 curl，跳过在线校验）"; return 0; }
    _m=$(curl -fsSL --max-time 5 "$MANIFEST_URL" 2>/dev/null)
    if [ -z "$_m" ]; then
        echo " （取不到官方清单，跳过在线校验）"
        return 0
    fi
    _self=$(sha256_of "$0")
    if [ -n "$_self" ] && printf '%s' "$_m" | grep -q "$_self"; then
        echo " 在线校验: 与官方清单一致 ✔"
    else
        echo " [!] 本脚本哈希不在官方清单里（可能被改动、或是自制版）。"
        echo "     官方地址: $REPO_URL"
    fi
}

SCRIPT_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR=$(pwd)

shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

CHECK=0
NO_NET=0
IMG=""
OUT="$SCRIPT_DIR/lk_fakelock.img"
ONLY=""
MENU_DONE=0
WORKBASE=${WORKBASE:-/data/local/tmp}

while [ $# -gt 0 ]; do
    case "$1" in
        -V|--version)
            echo "$APP_NAME v$VERSION"
            echo "作者: $AUTHOR"
            echo "仓库: $REPO_URL"
            echo "许可: 脚本 MIT / 文档 CC BY-NC-SA 4.0"
            echo "声明: $NOTICE"
            exit 0 ;;
        --no-net) NO_NET=1 ;;
        --check) CHECK=1 ;;
        -o) shift; [ $# -gt 0 ] || { echo "[-] -o 需要参数" >&2; exit 1; }; OUT=$1 ;;
        --only) shift; [ $# -gt 0 ] || { echo "[-] --only 需要参数" >&2; exit 1; }; ONLY=$1; MENU_DONE=1 ;;
        -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
        -*) echo "[-] 未知参数: $1" >&2; exit 1 ;;
        *) IMG=$1 ;;
    esac
    shift
done

banner

# ---------------------------------------------------------------------------
# 修补类别：1~5 菜单（可用 --only 跳过）
# ---------------------------------------------------------------------------
if [ "$MENU_DONE" -eq 0 ]; then
    echo ""
    echo "请选择要修补的类别："
    echo "  [1] 伪装回锁    强制系统认为已回锁（verifiedbootstate = green）"
    echo "  [2] 去黄字警告  去掉 Orange 警告分支"
    echo "  [3] 恢复写入    写保护闸门 + UFS ioctl（Ace6 实机验证有效）"
    echo "  [4] 免授权深刷  槽位表边界放行 + bl2 打桩（实验性，规则最虚，不随 5 默认执行）"
    echo "  [5] 安全项（推荐，等价 1+2）"
    printf '请输入 1~5（可多选，如 1,3；直接回车 = 5）: '
    read -r CHOICE || CHOICE=""
    CHOICE=$(printf '%s' "$CHOICE" | tr -d ' \r')
    [ -n "$CHOICE" ] || CHOICE=5
    case "$CHOICE" in
        *5*|all|ALL) ONLY="lock,orange" ;;
        *)
            ONLY=""
            case "$CHOICE" in *1*) ONLY="lock" ;; esac
            case "$CHOICE" in *2*) ONLY="${ONLY:+$ONLY,}orange" ;; esac
            case "$CHOICE" in *3*) ONLY="${ONLY:+$ONLY,}wp" ;; esac
            case "$CHOICE" in *4*) ONLY="${ONLY:+$ONLY,}deep" ;; esac
            if [ -z "$ONLY" ]; then
                echo "[-] 输入无效，按「安全项」执行"
                ONLY="lock,orange"
            fi
            ;;
    esac
    echo "已选择: $ONLY"
fi

# ---------------------------------------------------------------------------
# 镜像路径：没给就交互询问
# ---------------------------------------------------------------------------
if [ -z "$IMG" ]; then
    printf '请输入 LK 镜像的完整路径（例如 /sdcard/lk_b.img）: '
    IFS= read -r IMG || IMG=""
    IMG=$(printf '%s' "$IMG" | tr -d '\r')
    IMG=$(printf '%s' "$IMG" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$IMG" in
        \'*\') IMG=${IMG#\'}; IMG=${IMG%\'} ;;
        \"*\") IMG=${IMG#\"}; IMG=${IMG%\"} ;;
    esac
fi
[ -n "$IMG" ] || { echo "[-] 没有提供镜像路径" >&2; exit 1; }
if [ ! -e "$IMG" ]; then
    # shell 看不到的路径（比如只在 root 命名空间里），问一下 su
    if command -v su >/dev/null 2>&1 && su -c "test -e $(shq "$IMG")" 2>/dev/null; then
        :
    else
        echo "[-] 路径不存在: $IMG" >&2
        exit 1
    fi
fi

WORK="$WORKBASE/fakelock_patch.$$"
if ! mkdir -p "$WORK" 2>/dev/null; then
    if command -v su >/dev/null 2>&1; then
        su -c "mkdir -p $(shq "$WORK") && chmod 777 $(shq "$WORK")" 2>/dev/null
    fi
fi
[ -d "$WORK" ] && [ -w "$WORK" ] || { echo "[-] 无法创建工作目录 $WORK（可先 su 再跑）" >&2; exit 1; }
cleanup() { rm -rf "$WORK" 2>/dev/null || su -c "rm -rf $(shq "$WORK")" 2>/dev/null; }
trap cleanup EXIT HUP INT TERM

ORIG=$IMG
if [ ! -f "$ORIG" ] || [ ! -r "$ORIG" ]; then
    command -v su >/dev/null 2>&1 || { echo "[-] 读不了 $IMG（需要 su，但系统里没有）" >&2; exit 1; }
    SRC="$WORK/lk_src.img"
    echo "[*] 直接读不了 $IMG，用 su 读取一份 ..."
    su -c "dd if=$(shq "$ORIG") of=$(shq "$SRC") bs=4096" 2>/dev/null
    [ -s "$SRC" ] || { echo "[-] su 也没能读出镜像: $IMG" >&2; exit 1; }
    ORIG=$SRC
fi

# ---------------------------------------------------------------------------
# MTK 容器解析
# ---------------------------------------------------------------------------
hex4() { od -A n -t x1 -j "$1" -N "$2" "${3:-$ORIG}" 2>/dev/null | tr -d ' \n\t'; }
u32at() { od -A n -t u4 -j "$1" -N 4 "${2:-$ORIG}" 2>/dev/null | tr -d ' \n\t'; }

MAGIC=$(hex4 0 4)
NAME=$(hex4 8 2)
FSIZE=$(wc -c < "$ORIG" | tr -d ' ')

echo "=================================================================="
echo " MTK LK 伪回锁修补（安卓端 · 语义定位） v$VERSION"
echo "=================================================================="
echo " 镜像: $IMG  ($FSIZE 字节)"
net_check

if [ "$MAGIC" != "88168858" ]; then
    echo "[-] 开头不是 MTK header（magic=$MAGIC，应为 88168858）" >&2
    exit 1
fi
[ "$NAME" = "6c6b" ] || { echo "[-] 第一段不是 lk（name hex=$NAME）" >&2; exit 1; }

# 按 MTK 容器链遍历，取 lk 与 bl2_ext
PARTS=""
PLOOP=0
POFF=0
while [ "$PLOOP" -lt 32 ]; do
    M=$(hex4 "$POFF" 4)
    [ "$M" = "88168858" ] || break
    M2=$(hex4 $((POFF + 48)) 4)
    [ "$M2" = "89168958" ] || break
    SZ=$(u32at $((POFF + 4)))
    NM=$(hex4 $((POFF + 8)) 8)
    case "$NM" in
        6c6b0000*)         TAG=lk ;;
        626c325f65*)       TAG=bl2 ;;
        63657274310000*)   TAG=cert1 ;;
        63657274320000*)   TAG=cert2 ;;
        6c6b5f6d61*)       TAG=lk_main ;;
        6c6b5f6474*)       TAG=lk_dtbo ;;
        6165650000*)       TAG=aee ;;
        *)                 TAG=$NM ;;
    esac
    HD=$(u32at $((POFF + 52)))
    case "$SZ" in ''|*[!0-9]*) break ;; esac
    case "$HD" in ''|*[!0-9]*) break ;; esac
    [ "$HD" -gt 0 ] && [ "$HD" -le 65536 ] || HD=512
    DOFF=$((POFF + HD))
    [ $((DOFF + SZ)) -le "$FSIZE" ] || break
    PARTS="$PARTS$TAG $DOFF $SZ
"
    POFF=$(( (DOFF + SZ + 15) / 16 * 16 ))
    PLOOP=$((PLOOP + 1))
done

[ -n "$PARTS" ] || { echo "[-] 解析 MTK 容器失败" >&2; exit 1; }

echo " 分区:"
printf '%s' "$PARTS" | while read -r nm o sz; do
    [ -n "$nm" ] || continue
    printf '   %-10s @0x%x  %d\n' "$nm" "$o" "$sz"
done

LK_HDR=$(printf '%s' "$PARTS" | awk '$1=="lk"{print $2; exit}')
LK_SIZE=$(printf '%s' "$PARTS" | awk '$1=="lk"{print $3; exit}')
BL2_HDR=$(printf '%s' "$PARTS" | awk '$1=="bl2"{print $2; exit}')
BL2_SIZE=$(printf '%s' "$PARTS" | awk '$1=="bl2"{print $3; exit}')
[ -n "$LK_HDR" ] || { echo "[-] 镜像里没有 lk 分区" >&2; exit 1; }
BL2_HDR=${BL2_HDR:-0}
BL2_SIZE=${BL2_SIZE:-0}

# ---------------------------------------------------------------------------
# 抓字 + 语义定位（纯算术，不用位运算）
# ---------------------------------------------------------------------------
AWK_P="$WORK/fl.awk"
cat > "$AWK_P" <<'AWK'
function hv(s,   i,c,v,n) {
    n=0; s=tolower(s)
    for (i=1;i<=length(s);i++) { c=substr(s,i,1); v=index("0123456789abcdef",c)-1; n=n*16+v }
    return n
}
function hi(w,k) { return int(w/POW[k]) }
# ---- 指令判定 ----
function is_bl(w)   { return hi(w,26)==37 }
function is_b(w)    { return hi(w,26)==5 }
function is_bcond(w){ return hi(w,24)==84 && (w%32)<16 }
function bc(w)      { return w%16 }
function is_adrp(w,   v,r) { v=hi(w,24); r=v%128; return (v>=128 && r%16==0 && int(r/16)%2==1) }
function ard(w)     { return w%32 }
function aimm(w)    { x=(int(w/32)%524288)*4+(int(w/POW[29])%4); return (x>=1048576 ? x-2097152 : x) }
function pageof(i,w,   o) { o=(i-1)*4; return int(o/4096)*4096 + aimm(w)*4096 }
function is_stp(w)  { return hi(w,22)==678 && w%32==29 && int(w/1024)%32==30 }
function is_cmp(w)  { return hi(w,23)==226 && w%32==31 }
function cimm(w)    { return (int(w/1024)%4096) * POW[(int(w/POW[21])%4)*12] }
function crn(w)     { return int(w/32)%32 }
function is_ldrw(w) { return hi(w,22)==741 }
function is_ldrsw(w){ return hi(w,22)==742 }
function is_strw(w) { return hi(w,22)==740 }
function rt(w)      { return w%32 }
function rn(w)      { return int(w/32)%32 }
function ioff(w)    { return (int(w/1024)%4096)*4 }
function is_movz(w) { return hi(w,23)==165 }
function is_movk(w) { return hi(w,23)==229 }
function imm16(w)   { return int(w/32)%65536 }
function hw16(w)    { return int(w/POW[21])%4 }
function is_movreg(w){ return hi(w,23)==84 && int(w/32)%32==31 }
function is_movx0(w){ return hi(w,23)==340 && int(w/32)%32==31 && w%32==0 }
function is_addsp(w){ return hi(w,22)==580 && int(w/32)%32==31 }
function addimm(w)  { return int(w/POW[10])%4096 }
function is_cbz(w)  { return hi(w,25)==26 }
function is_csetlike(w){ return hi(w,23)==53 }
function is_cseleq(w){ return hi(w,23)==53 && int(w/4096)%16==0 && int(w/1024)%4==0 }
function is_andw0(w){ return hi(w,23)==36 && w%32==0 }
function sext(v,b)  { return (v>=POW[b-1]) ? v-POW[b] : v }
function bltgt(i)   { return i + sext(A[i]%POW[26],26) }
function bctgt(i)   { return i + sext(int(A[i]/32)%524288,19) }
function encb(from,to,   d) { d=int((to-from)); return ENCB0 + (d%POW[26]) }
function esc(w,   s,i,b) { s=""; for(i=0;i<4;i++){ b=w%256; s=s sprintf("\\%03o",b); w=int(w/256) } return s }
function emit(idx, w, name, desc) {
    printf "P|%d|%s|%s|%s\n", BASE + (idx-1)*4, esc(w), name, desc
}
function emit2(idx, w0,w1, name, desc) {
    printf "P|%d|%s%s|%s|%s\n", BASE + (idx-1)*4, esc(w0), esc(w1), name, desc
}
function emit4(idx, w0,w1,w2,w3, name, desc) {
    printf "P|%d|%s%s%s%s|%s|%s\n", BASE + (idx-1)*4, esc(w0),esc(w1),esc(w2),esc(w3), name, desc
}
function done(name, desc) { printf "D|%s|%s\n", name, desc }
function miss(name, desc) { printf "M|%s|%s\n", name, desc }
BEGIN {
    POW[0]=1; for (i=1;i<=32;i++) POW[i]=POW[i-1]*2
    PACIA=hv("d503233f"); AUTIA=hv("d50323bf"); RET=hv("d65f03c0"); BTIC=hv("d503245f")
    MOV0=hv("52800000"); ENCB0=hv("14000000"); MOVREG0=hv("2a0003e0")
    MOV1=hv("52800020"); MOVW2=hv("52800002"); IMM120=288; IMMC200=49664
    NOPV=hv("d503201f")
    ST0=hv("52800028"); ST1=hv("b9000008"); ST2=hv("52800000"); ST3=hv("d65f03c0")
    BASE=base+0
    want_lock=0; want_orange=0; want_wp=0; want_deep=0
    if (phase=="bl2") { want_bl2=1 }
    else {
        if (index(onlys,"lock"))   want_lock=1
        if (index(onlys,"orange")) want_orange=1
        if (index(onlys,"wp"))     want_wp=1
        if (index(onlys,"deep"))   want_deep=1
    }
}
{ for (i=1;i<=NF;i++) { n++; A[n]=$i+0 } }
END {
    # ============ [lock] 1. 全局状态读取 ============
    if (want_lock) {
        gp=0; site=-1
        for (i=2;i<=n-2;i++) {
            w=A[i]
            if (!(is_ldrw(w)||is_ldrsw(w))) continue
            r=rt(w); if (r!=rn(w)) continue
            if (!is_adrp(A[i-1]) || ard(A[i-1])!=r) continue
            if (is_cmp(A[i+1]) && cimm(A[i+1])==3 && crn(A[i+1])==r && is_bcond(A[i+2]) && bc(A[i+2])==8) {
                if (gp==0) { gp=i; gpr=r; site=pageof(i-1,A[i-1])+ioff(w) }
            }
        }
        if (gp>0) emit(gp, MOV0+gpr, "全局状态读取", sprintf("%x: ldr w%d -> mov w%d,#0", BASE+(gp-1)*4, gpr, gpr))
        else {
            gd=0
            for (i=2;i<=n-2;i++) {
                w=A[i]
                if (!(is_movz(w) && imm16(w)==0 && hw16(w)==0)) continue
                r=rt(w)
                if (!is_adrp(A[i-1]) || ard(A[i-1])!=r) continue
                if (is_cmp(A[i+1]) && cimm(A[i+1])==3 && crn(A[i+1])==r && is_bcond(A[i+2]) && bc(A[i+2])==8) { gd=i; break }
            }
            if (gd>0) done("全局状态读取", sprintf("%x: 已是 mov w%d,#0", BASE+(gd-1)*4, rt(A[gd])))
            else miss("全局状态读取", "未找到 adrp;ldr;cmp wN,#3;b.hi")
        }

        # ============ [lock] 2. 锁定状态查询 ============
        lp=0; ld=0
        for (i=1;i<=n-2;i++) {
            w=A[i]
            if (!(is_bl(w)||w==MOV0)) continue
            if (!(is_cmp(A[i+1]) && cimm(A[i+1])==3 && crn(A[i+1])==0)) continue
            if (!(is_bcond(A[i+2]) && bc(A[i+2])==8)) continue
            ok=0
            for (k=1;k<=8 && i-k>=1;k++) if (A[i-k]==PACIA || is_stp(A[i-k])) { ok=1; break }
            if (!ok) continue
            if (is_bl(w)) { if (lp==0) lp=i } else { if (ld==0) ld=i }
        }
        if (lp>0) emit(lp, MOV0, "锁定状态查询", sprintf("%x: bl -> mov w0,#0", BASE+(lp-1)*4))
        else if (ld>0) done("锁定状态查询", sprintf("%x: 已是 mov w0,#0", BASE+(ld-1)*4))
        else miss("锁定状态查询", "未找到 bl;cmp w0,#3;b.hi")

        # ============ [lock] 3. 状态 getter ============
        gp2=0
        if (site>=0) {
            for (i=1;i<=n-5;i++) {
                if (A[i]!=PACIA) continue
                if (!(is_adrp(A[i+1]) && is_ldrw(A[i+2]))) continue
                if (rt(A[i+2])!=0 || rn(A[i+2])!=ard(A[i+1])) continue
                if (pageof(i+1,A[i+1])+ioff(A[i+2]) != site) continue
                t=A[i+3]
                if ((t==AUTIA && A[i+4]==RET) || t==RET) { gp2=i; break }
            }
        }
        if (gp2>0) emit2(gp2, MOV0, RET, "状态 getter", sprintf("%x: -> mov w0,#0; ret", BASE+(gp2-1)*4))
        else {
            gd2=0
            for (i=1;i<=n-3;i++) {
                if (A[i]!=MOV0 || A[i+1]!=RET) continue
                if (!(is_ldrw(A[i+2]) && rt(A[i+2])==0)) continue
                if (A[i+3]==AUTIA || A[i+3]==RET) { gd2=i; break }
            }
            if (gd2>0) done("状态 getter", sprintf("%x: 已是 mov w0,#0; ret", BASE+(gd2-1)*4))
            else if (site<0) miss("状态 getter", "未找到状态全局变量，跳过")
            else miss("状态 getter", "未找到同一全局变量的 getter")
        }

        # ============ [lock] 4. rpmb / 状态读取 ============
        got4=0
        for (i=1;i<=n-10;i++) {
            m=A[i]
            if (!(is_movz(m) && imm16(m)==1 && hw16(m)==0)) continue
            a=A[i+1]
            if (!(is_addsp(a) && is_strw(A[i+2]) && is_bl(A[i+3]))) continue
            im=addimm(a); s=A[i+2]
            if (rt(s)!=rt(m)) continue
            if (!((rn(s)==31 || rn(s)==rt(a)) && ioff(s)==im)) continue
            ok=0
            for (j=1;j<=6;j++) {
                l=A[i+3+j]
                if (!(is_ldrw(l) && ioff(l)==im && (rn(l)==31 || rn(l)==rt(a)))) continue
                c=A[i+4+j]; cs=A[i+5+j]
                if (is_cmp(c) && cimm(c)==0 && is_csetlike(cs) && rt(cs)==0) { ok=1; break }
            }
            if (!ok) continue
            tgt=bltgt(i+3)
            if (tgt<1 || tgt>n-1) continue
            if (A[tgt]==MOV0 && A[tgt+1]==RET) done("rpmb 状态读取", sprintf("%x: 已是 mov w0,#0; ret", BASE+(tgt-1)*4))
            else { emit2(tgt, MOV0, RET, "rpmb 状态读取", sprintf("%x: 函数 -> mov w0,#0; ret", BASE+(tgt-1)*4)) }
            got4=1; break
        }
        if (!got4) miss("rpmb 状态读取", "此固件无该结构（跳过）")

        # ============ [lock] 5. csel 参数强制 ============
        got5=0
        for (i=2;i<=n-3;i++) {
            c=A[i]
            if (!(is_cmp(c) && cimm(c)==0 && is_cseleq(A[i+1]) && is_movx0(A[i+2]) && is_bl(A[i+3]))) continue
            cs=A[i+1]; rd=cs%32; rr=int(cs/32)%32
            emit(i+1, MOVREG0+rr*65536+rd, "条件选择",
                 sprintf("%x: csel w%d,w%d,… -> mov w%d,w%d", BASE+i*4, rd, rr, rd, rr))
            got5=1; break
        }
        if (!got5) {
            for (i=2;i<=n-3;i++) {
                c=A[i]
                if (!(is_cmp(c) && cimm(c)==0 && is_movreg(A[i+1]) && is_movx0(A[i+2]) && is_bl(A[i+3]))) continue
                done("条件选择", sprintf("%x: 已是 mov w%d,w%d", BASE+i*4, rt(A[i+1]), int(A[i+1]/POW[16])%32))
                got5=1; break
            }
        }
        if (!got5) miss("条件选择", "此固件无该结构（跳过）")

        # ============ [lock] 6. 状态写回校验 ============
        got6=0
        for (i=1;i<=n-3;i++) {
            if (!(is_cmp(A[i]) && cimm(A[i])==3 && is_csetlike(A[i+1]) && is_strw(A[i+2]))) continue
            cs=A[i+1]; s=A[i+2]
            if (rt(s)!=rt(cs) || rn(s)==31) continue
            head=0; kind=""
            for (k=1;k<=1024 && i-k>=1;k++) {
                w2=A[i-k]
                if (w2==PACIA) { head=i-k; kind="pacia"; break }
                if (is_stp(w2)) { head=i-k; kind="stp"; break }
                if (i-k+3<=n && A[i-k]==ST0 && A[i-k+1]==ST1 && A[i-k+2]==ST2 && A[i-k+3]==ST3) { head=i-k; kind="stub"; break }
            }
            if (kind=="stub") done("状态写回校验", sprintf("%x: 已是写回打桩", BASE+(head-1)*4))
            else if (kind!="") emit4(head, ST0,ST1,ST2,ST3, "状态写回校验",
                    sprintf("%x: 函数头 -> mov w8,#1; str w8,[x0]; mov w0,#0; ret", BASE+(head-1)*4))
            else miss("状态写回校验", "定位到写回点但找不到函数头")
            got6=1; break
        }
        if (!got6) miss("状态写回校验", "此固件无该结构（跳过）")
    }

    # ============ [orange] 7. 黄字门 ============
    if (want_orange) {
        got7=0
        for (i=9;i<=n-2;i++) {
            c=A[i]
            if (!(is_cmp(c) && cimm(c)==2)) continue
            r=crn(c); b=A[i+1]
            if (!((is_bcond(b) && bc(b)!=0) || is_b(b))) continue
            fg=0
            for (k=1;k<=8 && i-k>=2;k++) {
                w2=A[i-k]
                if ((is_ldrw(w2)||is_ldrsw(w2)) && rt(w2)==r) { fg=(is_adrp(A[i-k-1]) && ard(A[i-k-1])==rn(w2)); break }
            }
            if (!fg) continue
            has1=0
            for (k=1;k<=6;k++) if (is_cmp(A[i-k]) && cimm(A[i-k])==1 && crn(A[i-k])==r) { has1=1; break }
            hasb=0
            for (k=1;k<=6;k++) if (is_b(A[i-k])) { hasb=1; break }
            nx=A[i+2]; leaf=(nx==PACIA || is_stp(nx))
            if (!(has1 && (leaf||hasb))) continue
            if (is_bcond(b)) {
                t=bctgt(i+1)
                emit(i+1, encb(i+1,t), "Orange 警告", sprintf("%x: b.cond -> b %x", BASE+i*4, BASE+(t-1)*4))
            } else {
                done("Orange 警告", sprintf("%x: 已是无条件 b", BASE+i*4))
            }
            got7=1
        }
        if (!got7) miss("Orange 警告", "未找到 cmp wN,#2 的黄字门（跳过）")
    }

    # ============ [wp] 写保护：只看 UFS ioctl（旧「闸门」规则已删） ============
    if (want_wp) {
        got13=0
        for (i=5;i<=n-5;i++) {
            w=A[i]
            if (hi(w,23)!=36) continue                 # and wN, xM, #imm
            r=w%32
            if (!(is_cmp(A[i+1]) && cimm(A[i+1])==4 && crn(A[i+1])==r)) continue
            if (!(is_bcond(A[i+2]) && bc(A[i+2])==0)) continue
            if (!(is_cmp(A[i+3]) && cimm(A[i+3])==1 && crn(A[i+3])==r)) continue
            if (!is_adrp(A[i+5])) continue
            g=i+4
            if (A[g]==NOPV) { done("写保护闸门", sprintf("%x: 已是 nop", BASE+(g-1)*4)); got13=1; break }
            if (is_bcond(A[g]) && bc(A[g])==1) {
                emit(g, NOPV, "写保护闸门", sprintf("%x: b.ne -> nop（放行写保护流程）", BASE+(g-1)*4))
                got13=1; break
            }
        }
        if (!got13) miss("写保护闸门", "未找到 and;cmp#4;b.eq;cmp#1;b.ne 结构（跳过）")

        nc=0
        for (i=1;i<=n-9;i++) {
            w=A[i]
            if (!(is_movz(w) && imm16(w)==IMM120 && hw16(w)==0 && rt(w)==0)) continue
            for (j=1;j<=8;j++) {
                k2=A[i+j]
                if (is_movk(k2) && imm16(k2)==IMMC200 && hw16(k2)==1 && rt(k2)==0) { nc++; CI[nc]=i; CJ[nc]=j; break }
            }
        }
        if (nc==0) miss("UFS 写保护门控", "未找到 0xc200120 ioctl（跳过）")
        else {
            hit=0
            for (c=1;c<=nc && !hit;c++) {
                io0=CI[c]
                for (k=1;k<CJ[c];k++) {
                    a=io0+k; w=A[a]
                    if (is_ldrw(w) && rt(w)==2) {
                        emit(a, MOVW2, "ioctl 参数", sprintf("%x: ldr w2 -> mov w2,#0", BASE+(a-1)*4))
                        hit=1; break
                    }
                    if (w==MOVW2) { done("ioctl 参数", sprintf("%x: 已是 mov w2,#0", BASE+(a-1)*4)); hit=1; break }
                }
            }
            if (!hit) miss("ioctl 参数", "ioctl 里未找到 w2 参数")

            io0=CI[1]; head=0
            for (k=1;k<=1024 && io0-k>=1;k++) if (A[io0-k]==PACIA || is_stp(A[io0-k])) { head=io0-k; break }
            lo=(head>0)?head:1
            gk=0; gkind=""
            for (a=lo;a<io0;a++) {
                w=A[a]; c=A[a+1]
                if (!is_cbz(c)) continue
                if (is_ldrw(w) && rn(w)==31 && rt(w)==rt(c)) { gk=a; gkind="pend" }
                else if (is_movz(w) && imm16(w)==1 && hw16(w)==0 && rt(w)==rt(c)) { gk=a; gkind="done" }
            }
            if (gk==0) miss("UFS 门控", "未找到 ldr[sp];cbz 门控")
            else if (gkind=="pend") emit(gk, MOV1+rt(A[gk]), "UFS 门控",
                    sprintf("%x: ldr w%d,[sp] -> mov w%d,#1", BASE+(gk-1)*4, rt(A[gk]), rt(A[gk])))
            else done("UFS 门控", sprintf("%x: 已是 mov w%d,#1", BASE+(gk-1)*4, rt(A[gk])))
        }
    }

    # ============ [deep] 10. 槽位表边界 ============
    if (want_deep) {
        got10=0
        for (i=1;i<=n-3;i++) {
            if (A[i]!=BTIC) continue
            m=A[i+1]
            if (!(is_movreg(m) && rt(m)==3 && int(m/POW[16])%32==0)) continue
            if (!(is_cmp(A[i+2]) && cimm(A[i+2])==2 && crn(A[i+2])==0)) continue
            b=A[i+3]
            if (is_bcond(b) && bc(b)==3) {
                t=bctgt(i+3)
                emit(i+3, encb(i+3,t), "槽位表边界", sprintf("%x: b.lo -> b %x", BASE+(i+2)*4, BASE+(t-1)*4))
                got10=1
            } else if (is_b(b)) {
                done("槽位表边界", sprintf("%x: 已是无条件 b", BASE+(i+2)*4)); got10=1
            }
        }
        if (!got10) miss("槽位表边界", "未找到 bti c;mov w3,w0;cmp #2;b.lo（跳过）")
    }

    # ============ [deep] 11. bl2 安全校验 ============
    if (want_bl2) {
        got11=0
        for (i=1;i<=n-5;i++) {
            if (!is_stp(A[i])) continue
            a=A[i+1]
            if (!(is_addsp(a) && rt(a)==29 && addimm(a)==0)) continue
            if (!(is_bl(A[i+2]) && is_bl(A[i+3]))) continue
            if (!is_andw0(A[i+4])) continue
            tgt=bltgt(i+3)
            if (tgt<1 || tgt>n-1) continue
            if (A[tgt]==MOV0 && A[tgt+1]==RET) done("bl2 安全校验", sprintf("%x: 已是 mov w0,#0; ret", BASE+(tgt-1)*4))
            else emit2(tgt, MOV0, RET, "bl2 安全校验", sprintf("%x: 安全校验函数 -> mov w0,#0; ret", BASE+(tgt-1)*4))
            got11=1; break
        }
        if (!got11) miss("bl2 安全校验", "此固件无该结构（跳过）")
    }
}
AWK

SCAN=$(od -A n -t u4 -v -j "$LK_HDR" -N "$LK_SIZE" "$ORIG" \
        | awk -v base="$LK_HDR" -v onlys="$ONLY" -v phase=lk -f "$AWK_P" 2>/dev/null)
[ -n "$SCAN" ] || { echo "[-] lk 层语义扫描失败" >&2; exit 1; }

# bl2_ext 层（单独一次扫描）
SCAN2=""
if [ "$BL2_HDR" -gt 0 ] && printf '%s' "$ONLY" | grep -q 'deep'; then
    SCAN2=$(od -A n -t u4 -v -j "$BL2_HDR" -N "$BL2_SIZE" "$ORIG" \
            | awk -v base="$BL2_HDR" -v onlys="$ONLY" -v phase=bl2 -f "$AWK_P" 2>/dev/null)
fi

# ---------------------------------------------------------------------------
# 打印结果 & 收集补丁
# ---------------------------------------------------------------------------
PATCHFILE="$WORK/patches.txt"
: > "$PATCHFILE"
COUNT=0
BAD=0

echo ""
echo "定位结果:"
printf '%s\n' "$SCAN" | while IFS='|' read -r tag a b c d; do
    case "$tag" in
        P) printf '   待补 [%s] %s\n' "$c" "$d" ;;
        D) printf '   已存在 [%s] %s\n' "$a" "$b" ;;
        M) printf '   跳过 [%s] %s\n' "$a" "$b" ;;
    esac
done
if [ -n "$SCAN2" ]; then
    printf '%s\n' "$SCAN2" | while IFS='|' read -r tag a b c d; do
        case "$tag" in
            P) printf '   待补 [%s] %s\n' "$c" "$d" ;;
            D) printf '   已存在 [%s] %s\n' "$a" "$b" ;;
            M) printf '   跳过 [%s] %s\n' "$a" "$b" ;;
        esac
    done
fi

printf '%s\n%s\n' "$SCAN" "$SCAN2" | awk -F'|' '$1=="P"{print $2"|"$3}' > "$PATCHFILE"
COUNT=$(awk 'END{print NR}' "$PATCHFILE" 2>/dev/null)
COUNT=${COUNT:-0}
ALL="$(printf '%s\n%s\n' "$SCAN" "$SCAN2")"
DONE_N=$(printf '%s\n' "$ALL" | awk '/^D\|/{c++} END{print c+0}')
MISS_N=$(printf '%s\n' "$ALL" | awk '/^M\|/{c++} END{print c+0}')

echo ""
echo "待补 $COUNT 处，已存在 $DONE_N 项，跳过 $MISS_N 项"

if [ "$COUNT" -eq 0 ]; then
    echo "==> 没有需要修补的点（多半是已经打过补丁了）"
    exit 0
fi

if [ "$CHECK" -eq 1 ]; then
    echo "[--check] 仅检测，未写文件。"
    exit 0
fi

# ---------------------------------------------------------------------------
# 写输出：复制原镜像后逐点 dd
# ---------------------------------------------------------------------------
if [ -e "$OUT" ] && [ "$(readlink -f "$OUT" 2>/dev/null || echo "$OUT")" = "$(readlink -f "$IMG" 2>/dev/null || echo "$IMG")" ]; then
    echo "[-] 输出路径与输入镜像相同，拒绝覆盖原文件" >&2
    exit 1
fi

write_out() {
    cp -f "$ORIG" "$OUT" 2>/dev/null || return 1
    while IFS='|' read -r off esc_bytes; do
        [ -n "$off" ] || continue
        printf "$esc_bytes" | dd of="$OUT" bs=1 seek="$off" conv=notrunc 2>/dev/null || return 1
    done < "$PATCHFILE"
    return 0
}

TMPOUT="$WORK/out.img"
if ! write_out 2>/dev/null; then
    # 写不了目标位置（比如 /sdcard 权限），先写临时文件再 su 拷过去
    cp -f "$ORIG" "$TMPOUT" 2>/dev/null || { echo "[-] 无法准备输出文件" >&2; exit 1; }
    while IFS='|' read -r off esc_bytes; do
        [ -n "$off" ] || continue
        printf "$esc_bytes" | dd of="$TMPOUT" bs=1 seek="$off" conv=notrunc 2>/dev/null
    done < "$PATCHFILE"
    OUT=$TMPOUT
fi
[ -f "$OUT" ] || { echo "[-] 无法写入输出文件" >&2; exit 1; }

# 抽查：每个补丁点的首 4 字节
FAIL=0
while IFS='|' read -r off esc_bytes; do
    [ -n "$off" ] || continue
    wb=$(printf "$esc_bytes" | od -A n -t x1 | tr -d ' \n\t')
    nbytes=$(( ${#wb} / 2 ))
    want=$wb
    got=$(od -A n -t x1 -j "$off" -N "$nbytes" "$OUT" 2>/dev/null | tr -d ' \n\t')
    [ "$want" = "$got" ] || { echo "   [-] 校验失败 @$off: 期望 $want 实际 $got"; FAIL=1; }
done < "$PATCHFILE"

if [ "$FAIL" -ne 0 ]; then
    echo "[-] 写入校验失败" >&2
    exit 1
fi

echo "   写入校验: 全部通过 ✔"
if command -v sha256sum >/dev/null 2>&1; then
    echo "   sha256: $(sha256sum "$OUT" 2>/dev/null | awk '{print $1}')"
fi
echo "   已输出: $OUT"

# 产物旁留一份出处说明，跟着镜像走
{
    echo "文件    : $(basename "$OUT")"
    echo "生成工具: $APP_NAME v$VERSION"
    echo "作者    : $AUTHOR"
    echo "仓库    : $REPO_URL"
    echo "许可    : 脚本 MIT / 文档 CC BY-NC-SA 4.0"
    echo "声明    : $NOTICE"
    echo "时间    : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "输入镜像: $(basename "$IMG")"
    echo "输入哈希: $(sha256_of "$ORIG")"
    echo "输出哈希: $(sha256_of "$OUT")"
    echo "补丁点数: $COUNT"
} > "$OUT.txt" 2>/dev/null && echo "   出处说明: $OUT.txt"

# ---------------------------------------------------------------------------
# 安全警示 / 免责声明
# ---------------------------------------------------------------------------
echo ""
echo "============================== 安全警示 / 免责声明 =============================="
echo " [!] 本脚本按指令语义自动定位，不保证覆盖所有构建；LK 补丁属于高危操作！"
echo " [!] 刷入错误的 LK 可能导致设备无法开机、数据丢失、保修失效。"
echo " [!] 刷机前请确认机型与槽位，完整备份 lk_a / lk_b，并准备好 BROM/EDL/救砖方案。"
echo " [!] 本脚本不改 cert2 证书区；若机型 preloader 严格校验，需另做 cert2 免重签。"
echo " [!] 使用本脚本及刷入补丁造成的一切后果由使用者自行承担，作者不承担任何责任。"
echo "=============================================================================="
exit 0
