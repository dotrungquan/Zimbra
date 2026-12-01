#!/bin/bash
# ============================================================
# zimbra-paid-ssl.sh
# Tự động nhận diện các file chứng chỉ SSL trả phí (cert, intermediate,
# root, private key, CSR...), loại file thừa, dựng chain đúng thứ tự,
# kiểm tra rồi deploy vào Zimbra.
#
# Cách dùng:
#   bash zimbra-paid-ssl.sh                      # hỏi đường dẫn thư mục/zip
#   bash zimbra-paid-ssl.sh /root/ssl.zip        # file zip CA gửi về
#   bash zimbra-paid-ssl.sh -d /root/ssl-files   # thư mục đã giải nén
#   bash zimbra-paid-ssl.sh -d /root/ssl --check-only   # chỉ phân tích, không cài
#
# Tuỳ chọn:
#   -d, --dir DIR|ZIP   Thư mục hoặc file .zip chứa chứng chỉ
#   -k, --key FILE      Chỉ định file private key (nếu không nằm trong thư mục)
#   --check-only        Chỉ phân tích + xuất file đã sắp xếp ra ./ssl-sorted
#   -y, --yes           Không hỏi xác nhận trước khi deploy
# ============================================================

set -o pipefail

ZIMBRA_HOME="/opt/zimbra"
ZMCERTMGR="$ZIMBRA_HOME/bin/zmcertmgr"
ZM_COMM_KEY="$ZIMBRA_HOME/ssl/zimbra/commercial/commercial.key"
DEPLOY_DIR="$ZIMBRA_HOME/ssl/paid-ssl"
SORTED_DIR="./ssl-sorted"

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; B='\033[1;36m'; N='\033[0m'
info() { echo -e "${G}[OK]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
die()  { echo -e "${R}[LỖI]${N} $*" >&2; exit 1; }
head1() { echo -e "\n${B}== $* ==${N}"; }

(( BASH_VERSINFO[0] >= 4 )) || die "Cần bash >= 4."
command -v openssl >/dev/null 2>&1 || die "Chưa cài openssl."
command -v awk >/dev/null 2>&1     || die "Chưa cài awk."

# ---------- Tham số ----------
SRC=""; KEY_OVERRIDE=""; CHECK_ONLY=0; ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--dir)     SRC="$2"; shift 2 ;;
        -k|--key)     KEY_OVERRIDE="$2"; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        -y|--yes)     ASSUME_YES=1; shift ;;
        -h|--help)    sed -n '2,22p' "$0"; exit 0 ;;
        *)            SRC="$1"; shift ;;
    esac
done
if [ -z "$SRC" ]; then
    read -rp "Đường dẫn thư mục (hoặc file .zip) chứa chứng chỉ [.]: " SRC
    SRC="${SRC:-.}"
fi
[ -e "$SRC" ] || die "Không tồn tại: $SRC"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BLK="$TMP/blocks"; POOL="$TMP/pool"; SYSPOOL="$TMP/syspool"
mkdir -p "$BLK" "$POOL"

# ---------- Cấu trúc dữ liệu ----------
declare -A FP_SRC        # fingerprint cert -> file nguồn đầu tiên
declare -A FP_LABELS     # fingerprint cert -> mọi file chứa nó
declare -A LABEL_FPS     # file -> danh sách fingerprint cert
declare -A LABEL_KEYS    # file -> danh sách hash key
declare -A NOTE          # file -> ghi chú
declare -A KEY_FILE      # hash public key -> đường dẫn file key
declare -A ROLE          # fingerprint -> LEAF / INTER / ROOT
FP_LIST=()
LABELS=()
SUB=0

split_blocks() {   # $1=file  $2=prefix
    awk -v out="$BLK/$2" '
        { sub(/\r$/, "") }
        /-----BEGIN /{ n++; t=$0; gsub(/-----BEGIN /,"",t); gsub(/-----.*/,"",t); gsub(/ /,"_",t);
                       f=sprintf("%s_%03d.%s", out, n, t); inb=1 }
        inb { print > f }
        /-----END /{ if (inb) { close(f); inb=0 } }
    ' "$1"
}

add_cert() {       # $1=block $2=label
    local fp
    fp=$(openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':')
    if [ -z "$fp" ]; then
        NOTE["$2"]+="khối chứng chỉ bị lỗi, đọc không được; "
        return
    fi
    if [ -n "${FP_SRC[$fp]:-}" ]; then
        FP_LABELS[$fp]+="|$2"
    else
        cp "$1" "$POOL/$fp.pem"
        FP_SRC[$fp]="$2"; FP_LABELS[$fp]="$2"; FP_LIST+=("$fp")
    fi
    LABEL_FPS["$2"]+="$fp "
}

add_key() {        # $1=block/file  $2=label  $3=type
    local pub h
    if [ "$3" = "ENCRYPTED_PRIVATE_KEY" ] || grep -aq "ENCRYPTED" "$1" 2>/dev/null; then
        NOTE["$2"]+="private key có passphrase (cần gỡ: openssl rsa -in $2 -out key-nopass.pem); "
        return
    fi
    pub=$(openssl pkey -in "$1" -pubout 2>/dev/null)
    if [ -z "$pub" ]; then
        NOTE["$2"]+="private key không đọc được; "
        return
    fi
    h=$(echo "$pub" | sha256sum | cut -d' ' -f1)
    KEY_FILE[$h]="$1"
    LABEL_KEYS["$2"]+="$h "
}

process_blocks() { # $1=prefix  $2=label
    local blk type
    for blk in "$BLK/$1"_*; do
        [ -e "$blk" ] || continue
        type="${blk##*.}"
        case "$type" in
            CERTIFICATE|X509_CERTIFICATE) add_cert "$blk" "$2" ;;
            PRIVATE_KEY|RSA_PRIVATE_KEY|EC_PRIVATE_KEY|ENCRYPTED_PRIVATE_KEY) add_key "$blk" "$2" "$type" ;;
            CERTIFICATE_REQUEST|NEW_CERTIFICATE_REQUEST) NOTE["$2"]+="CSR (yêu cầu cấp cert), không cần khi cài; " ;;
            PKCS7)
                SUB=$((SUB+1))
                if openssl pkcs7 -in "$blk" -print_certs -out "$TMP/p7_$SUB.txt" 2>/dev/null; then
                    split_blocks "$TMP/p7_$SUB.txt" "s$SUB"
                    process_blocks "s$SUB" "$2"
                fi ;;
            *) NOTE["$2"]+="loại $type, bỏ qua; " ;;
        esac
    done
}

# ---------- 1. Thu thập file ----------
head1 "1. Quét file chứng chỉ"
if [ -f "$SRC" ] && [[ "$SRC" == *.zip ]]; then
    command -v unzip >/dev/null 2>&1 || die "Cần cài unzip để đọc file zip."
    mkdir -p "$TMP/src"
    unzip -q -o "$SRC" -d "$TMP/src" || die "Giải nén $SRC thất bại."
    SCAN="$TMP/src"
elif [ -d "$SRC" ]; then
    SCAN="${SRC%/}"
else
    SCAN="$(dirname "$SRC")"
fi

if [ -f "$SRC" ] && [[ "$SRC" != *.zip ]]; then
    mapfile -t FILES < <(echo "$SRC")
else
    mapfile -t FILES < <(find "$SCAN" -type f -size -2048k 2>/dev/null | sort)
fi
[ "${#FILES[@]}" -gt 0 ] || die "Không có file nào để phân tích."

id=0
for f in "${FILES[@]}"; do
    id=$((id+1))
    label="${f#$SCAN/}"; [ "$label" = "$f" ] && label="$(basename "$f")"
    LABELS+=("$label")
    if grep -aq -- '-----BEGIN ' "$f" 2>/dev/null; then
        split_blocks "$f" "$id"
        process_blocks "$id" "$label"
    elif openssl x509 -inform der -in "$f" -out "$BLK/${id}_001.CERTIFICATE" 2>/dev/null; then
        process_blocks "$id" "$label"
    elif openssl pkcs7 -inform der -in "$f" -print_certs -out "$TMP/p7_d$id.txt" 2>/dev/null; then
        split_blocks "$TMP/p7_d$id.txt" "d$id"
        process_blocks "d$id" "$label"
    else
        NOTE["$label"]+="không phải file chứng chỉ/key; "
    fi
done

# Key bổ sung: -k hoặc commercial.key do zmcertmgr createcsr tạo trước đó
if [ -n "$KEY_OVERRIDE" ]; then
    [ -f "$KEY_OVERRIDE" ] || die "Không thấy file key: $KEY_OVERRIDE"
    LABELS+=("(-k) $KEY_OVERRIDE")
    add_key "$KEY_OVERRIDE" "(-k) $KEY_OVERRIDE" PRIVATE_KEY
fi
if [ -r "$ZM_COMM_KEY" ]; then
    LABELS+=("(Zimbra) commercial.key")
    add_key "$ZM_COMM_KEY" "(Zimbra) commercial.key" PRIVATE_KEY
fi

[ "${#FP_LIST[@]}" -gt 0 ] || die "Không tìm thấy chứng chỉ nào trong $SRC."
info "Tìm thấy ${#FP_LIST[@]} chứng chỉ khác nhau, ${#KEY_FILE[@]} private key."

# ---------- 2. Tìm cert chính (leaf) khớp private key ----------
subj() { openssl x509 -in "$1" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//'; }
issr() { openssl x509 -in "$1" -noout -issuer  -nameopt RFC2253 2>/dev/null | sed 's/^issuer= *//'; }
cn_of() { subj "$1" | sed -n 's/.*CN=\([^,]*\).*/\1/p' | head -1; }
fp_of() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':'; }
pub_of_cert() { openssl x509 -in "$1" -noout -pubkey 2>/dev/null | sha256sum | cut -d' ' -f1; }
end_epoch() { date -d "$(openssl x509 -in "$1" -noout -enddate | cut -d= -f2)" +%s 2>/dev/null || echo 0; }
start_epoch() { date -d "$(openssl x509 -in "$1" -noout -startdate | cut -d= -f2)" +%s 2>/dev/null || echo 0; }

head1 "2. Ghép cert với private key"
LEAF_FP=""; KEY_H=""; best=0
for fp in "${FP_LIST[@]}"; do
    h=$(pub_of_cert "$POOL/$fp.pem")
    if [ -n "${KEY_FILE[$h]:-}" ]; then
        e=$(end_epoch "$POOL/$fp.pem")
        if [ "$e" -gt "$best" ]; then best=$e; LEAF_FP="$fp"; KEY_H="$h"; fi
    fi
done

if [ -z "$LEAF_FP" ]; then
    echo "Các chứng chỉ tìm được:"
    for fp in "${FP_LIST[@]}"; do echo "  - $(cn_of "$POOL/$fp.pem")  (file: ${FP_SRC[$fp]})"; done
    echo
    for l in "${!NOTE[@]}"; do echo "  * $l: ${NOTE[$l]}"; done
    die "Không có cert nào khớp với private key. Nguyên nhân thường gặp:
   - Thiếu file .key (key được tạo cùng lúc với CSR, CA không gửi lại cho anh).
     Nếu CSR tạo bằng 'zmcertmgr createcsr' thì key nằm ở $ZM_COMM_KEY.
   - Cert được cấp từ CSR khác (tạo CSR lại nhiều lần nên key bị ghi đè).
   - Dùng -k /đường/dẫn/key.pem để chỉ định key thủ công."
fi
LEAF="$POOL/$LEAF_FP.pem"
ROLE[$LEAF_FP]="LEAF"
info "Cert chính: $(cn_of "$LEAF")  (file: ${FP_SRC[$LEAF_FP]})"

# ---------- 3. Dựng chain ----------
find_issuer() {    # $1=cert  $2=thư mục tìm
    local cur="$1" dir="$2" want c cands=()
    want=$(issr "$cur")
    for c in "$dir"/*.pem; do
        [ -e "$c" ] || continue
        [ "$c" = "$cur" ] && continue
        [ "$(subj "$c")" = "$want" ] && cands+=("$c")
    done
    [ "${#cands[@]}" -gt 0 ] || return 1
    if [ "${#cands[@]}" -gt 1 ]; then
        for c in "${cands[@]}"; do
            if openssl verify -partial_chain -CAfile "$c" "$cur" >/dev/null 2>&1; then echo "$c"; return 0; fi
        done
    fi
    echo "${cands[0]}"
}

fetch_aia() {      # $1=cert -> in đường dẫn cert đã tải
    local url raw="$TMP/aia_$RANDOM.raw" out="$TMP/aia_$RANDOM.pem"
    command -v curl >/dev/null 2>&1 || return 1
    url=$(openssl x509 -in "$1" -noout -text 2>/dev/null | grep -o 'CA Issuers - URI:[^ ]*' | head -1 | sed 's/CA Issuers - URI://')
    [ -n "$url" ] || return 1
    curl -fsSL --max-time 15 "$url" -o "$raw" 2>/dev/null || return 1
    if openssl x509 -in "$raw" -out "$out" 2>/dev/null || openssl x509 -inform der -in "$raw" -out "$out" 2>/dev/null; then
        echo "$out"; return 0
    fi
    return 1
}

build_syspool() {
    [ -d "$SYSPOOL" ] && return
    mkdir -p "$SYSPOOL"
    local b
    for b in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
        if [ -f "$b" ]; then
            awk -v d="$SYSPOOL" '
                /-----BEGIN CERTIFICATE-----/{ n++; f=sprintf("%s/%d.pem", d, n) }
                f { print > f }
                /-----END CERTIFICATE-----/{ close(f); f="" }' "$b"
            break
        fi
    done
}

head1 "3. Dựng chain chứng chỉ"
CHAIN=(); ROOT_OK=0; cur="$LEAF"
for _ in 1 2 3 4 5 6 7 8; do
    if [ "$(subj "$cur")" = "$(issr "$cur")" ]; then ROOT_OK=1; break; fi
    nxt=$(find_issuer "$cur" "$POOL") || nxt=""
    if [ -z "$nxt" ]; then
        if aia=$(fetch_aia "$cur"); then
            nfp=$(fp_of "$aia")
            if [ -z "${FP_SRC[$nfp]:-}" ]; then
                cp "$aia" "$POOL/$nfp.pem"; FP_SRC[$nfp]="(tự tải từ AIA của CA)"; FP_LIST+=("$nfp")
            fi
            nxt="$POOL/$nfp.pem"
            warn "Thiếu cert trung gian/root, đã tự tải: $(cn_of "$nxt")"
        fi
    fi
    if [ -z "$nxt" ]; then
        build_syspool
        nxt=$(find_issuer "$cur" "$SYSPOOL") || nxt=""
        if [ -n "$nxt" ]; then
            nfp=$(fp_of "$nxt")
            cp "$nxt" "$POOL/$nfp.pem"; nxt="$POOL/$nfp.pem"
            [ -z "${FP_SRC[$nfp]:-}" ] && { FP_SRC[$nfp]="(kho CA của hệ điều hành)"; FP_LIST+=("$nfp"); }
            warn "Thiếu root trong bộ file, lấy từ kho CA hệ thống: $(cn_of "$nxt")"
        fi
    fi
    [ -n "$nxt" ] || break
    CHAIN+=("$nxt"); cur="$nxt"
    nfp=$(fp_of "$nxt")
    if [ "$(subj "$nxt")" = "$(issr "$nxt")" ]; then ROLE[$nfp]="ROOT"; else ROLE[$nfp]="INTER"; fi
done

echo "Thứ tự chain:"
echo "  [cert]   $(cn_of "$LEAF")"
for c in "${CHAIN[@]}"; do
    echo "  [chain]  $(cn_of "$c")  <- ${ROLE[$(fp_of "$c")]}"
done

# ---------- 4. Báo cáo từng file ----------
head1 "4. Kết luận từng file"
for l in "${LABELS[@]}"; do
    used=0; parts=""
    for fp in ${LABEL_FPS[$l]:-}; do
        r="${ROLE[$fp]:-}"
        case "$r" in
            LEAF)  parts+="cert chính; "; used=1 ;;
            INTER) parts+="intermediate ($(cn_of "$POOL/$fp.pem")); "; used=1 ;;
            ROOT)  parts+="root ($(cn_of "$POOL/$fp.pem")); "; used=1 ;;
            *)
                if [ "$(subj "$POOL/$fp.pem")" = "$(issr "$POOL/$fp.pem")" ]; then
                    parts+="root không nằm trong chain ($(cn_of "$POOL/$fp.pem")); "
                else
                    parts+="cert khác/cũ ($(cn_of "$POOL/$fp.pem")); "
                fi ;;
        esac
    done
    for h in ${LABEL_KEYS[$l]:-}; do
        if [ "$h" = "$KEY_H" ]; then parts+="private key khớp cert; "; used=1
        else parts+="private key khác, không khớp; "; fi
    done
    parts+="${NOTE[$l]:-}"
    [ -z "$parts" ] && parts="không có nội dung dùng được; "
    if [ "$used" -eq 1 ]; then
        printf "  ${G}✔ DÙNG${N}  %-38s %s\n" "$l" "$parts"
    else
        printf "  ${R}✘ BỎ  ${N}  %-38s %s\n" "$l" "$parts"
    fi
done

# ---------- 5. Kiểm tra cert ----------
head1 "5. Kiểm tra chứng chỉ"
now=$(date +%s); e=$(end_epoch "$LEAF"); s=$(start_epoch "$LEAF")
days=$(( (e - now) / 86400 ))
echo "  Subject : $(subj "$LEAF")"
echo "  Issuer  : $(issr "$LEAF")"
echo "  Hiệu lực: $(openssl x509 -in "$LEAF" -noout -startdate | cut -d= -f2)  ->  $(openssl x509 -in "$LEAF" -noout -enddate | cut -d= -f2)"
[ "$e" -gt "$now" ] || die "Chứng chỉ đã HẾT HẠN."
[ "$s" -le "$now" ] || warn "Chứng chỉ chưa đến ngày hiệu lực (kiểm tra lại giờ hệ thống)."
info "Còn $days ngày hiệu lực."

NAMES="$( { openssl x509 -in "$LEAF" -noout -text | grep -A1 'Subject Alternative Name' | grep -o 'DNS:[^,[:space:]]*' | sed 's/DNS://'; cn_of "$LEAF"; } | sort -u)"
echo "  Tên miền trong cert: $(echo "$NAMES" | tr '\n' ' ')"

host_match() {
    local h="$1" n
    while read -r n; do
        [ -z "$n" ] && continue
        [ "$n" = "$h" ] && return 0
        case "$n" in
            \*.*) [[ "$h" == *.* ]] && [ "${h#*.}" = "${n#*.}" ] && return 0 ;;
        esac
    done <<< "$NAMES"
    return 1
}
ZHOST=""
if [ "$(id -u)" -eq 0 ] && [ -x "$ZMCERTMGR" ]; then
    ZHOST=$(su - zimbra -c "$ZIMBRA_HOME/bin/zmhostname" 2>/dev/null | tr -d '[:space:]')
fi
if [ -n "$ZHOST" ]; then
    if host_match "$ZHOST"; then info "Cert khớp hostname Zimbra: $ZHOST"
    else warn "Cert KHÔNG phủ hostname Zimbra ($ZHOST). Trình duyệt/mail client sẽ báo lỗi."; fi
fi

# Ghép chain.crt và kiểm tra bằng openssl
write_sorted() {   # $1=thư mục đích
    local d="$1" c
    mkdir -p "$d"
    cp "$LEAF" "$d/cert.crt"
    : > "$d/chain.crt"
    for c in "${CHAIN[@]}"; do cat "$c" >> "$d/chain.crt"; done
    cat "$d/cert.crt" "$d/chain.crt" > "$d/fullchain.crt"
    cp "${KEY_FILE[$KEY_H]}" "$d/privkey.pem"
    chmod 600 "$d/privkey.pem"
}

[ "$ROOT_OK" -eq 1 ] || die "Không dựng được chain đầy đủ tới root. Hãy tải thêm file CA Bundle/Intermediate từ nhà cung cấp SSL."

write_sorted "$TMP/check"
if openssl verify -CAfile "$TMP/check/chain.crt" "$TMP/check/cert.crt" >/dev/null 2>&1; then
    info "openssl verify: chain hợp lệ."
else
    warn "openssl verify báo lỗi chain:"
    openssl verify -CAfile "$TMP/check/chain.crt" "$TMP/check/cert.crt" 2>&1 | sed 's/^/     /'
fi

# ---------- 6. Chỉ kiểm tra ----------
if [ "$CHECK_ONLY" -eq 1 ]; then
    write_sorted "$SORTED_DIR"
    head1 "Đã xuất file đã sắp xếp (--check-only)"
    echo "  $SORTED_DIR/cert.crt       cert chính"
    echo "  $SORTED_DIR/chain.crt      intermediate + root"
    echo "  $SORTED_DIR/fullchain.crt  cert + chain (dùng cho nginx/apache)"
    echo "  $SORTED_DIR/privkey.pem    private key (giữ bí mật)"
    exit 0
fi

# ---------- 7. Deploy vào Zimbra ----------
head1 "6. Cài vào Zimbra"
[ "$(id -u)" -eq 0 ] || die "Cần chạy bằng root để deploy (hoặc dùng --check-only)."
[ -x "$ZMCERTMGR" ] || die "Không tìm thấy Zimbra tại $ZIMBRA_HOME."

if [ "$ASSUME_YES" -ne 1 ]; then
    warn "Deploy sẽ restart toàn bộ dịch vụ Zimbra (mail gián đoạn vài phút)."
    read -rp "Tiếp tục? (y/N): " ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "Đã huỷ."; exit 0; }
fi

BK="$ZIMBRA_HOME/ssl/zimbra.bak.$(date +%Y%m%d-%H%M%S)"
cp -a "$ZIMBRA_HOME/ssl/zimbra" "$BK" && info "Đã backup cert hiện tại: $BK"

rm -rf "$DEPLOY_DIR"
write_sorted "$DEPLOY_DIR"
chown -R zimbra:zimbra "$DEPLOY_DIR"; chmod 750 "$DEPLOY_DIR"

mkdir -p "$ZIMBRA_HOME/ssl/zimbra/commercial"
cp -f "$DEPLOY_DIR/privkey.pem" "$ZM_COMM_KEY"
chown zimbra:zimbra "$ZM_COMM_KEY"; chmod 640 "$ZM_COMM_KEY"

su - zimbra -c "$ZMCERTMGR verifycrt comm $DEPLOY_DIR/privkey.pem $DEPLOY_DIR/cert.crt $DEPLOY_DIR/chain.crt" \
    || die "zmcertmgr verifycrt thất bại. Chưa deploy gì, cert cũ vẫn nguyên (backup: $BK)."

su - zimbra -c "$ZMCERTMGR deploycrt comm $DEPLOY_DIR/cert.crt $DEPLOY_DIR/chain.crt" \
    || die "zmcertmgr deploycrt thất bại (backup: $BK)."
info "Deploy thành công, đang restart Zimbra..."
su - zimbra -c "zmcontrol restart"

rm -f "$DEPLOY_DIR/privkey.pem"   # key đã nằm trong commercial.key

head1 "HOÀN TẤT"
echo "  Kiểm tra cert đang chạy:"
echo "    su - zimbra -c 'zmcertmgr viewdeployedcrt'"
echo "    echo | openssl s_client -connect ${ZHOST:-mail.domain.com}:443 -servername ${ZHOST:-mail.domain.com} 2>/dev/null | openssl x509 -noout -subject -dates -issuer"
echo "  Khôi phục nếu cần: cp -a $BK/. $ZIMBRA_HOME/ssl/zimbra/ && su - zimbra -c 'zmcontrol restart'"
