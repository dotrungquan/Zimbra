#!/bin/bash
# ============================================================
# zimbra-letsencrypt.sh
# Tự động lấy chứng chỉ Let's Encrypt và deploy cho Zimbra
# Chạy bằng root:  bash zimbra-letsencrypt.sh
# Hỗ trợ: Zimbra 8.8.x / 9.x / 10.x, Ubuntu/Debian, RHEL/CentOS/Rocky/Alma
# ============================================================

set -uo pipefail

ZIMBRA_HOME="/opt/zimbra"
ZMCERTMGR="$ZIMBRA_HOME/bin/zmcertmgr"
LE_DIR="/etc/letsencrypt/live"
WORK_DIR="$ZIMBRA_HOME/ssl/letsencrypt"
DEPLOY_SCRIPT="/usr/local/bin/zimbra-le-deploy.sh"
ISRG_ROOT_URL="https://letsencrypt.org/certs/isrgrootx1.pem"

R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; N='\033[0m'
info() { echo -e "${G}[OK]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
die()  { echo -e "${R}[LỖI]${N} $*" >&2; exit 1; }

# ---------- 1. Kiểm tra ----------
[ "$(id -u)" -eq 0 ] || die "Cần chạy bằng root."
[ -x "$ZMCERTMGR" ] || die "Không tìm thấy Zimbra tại $ZIMBRA_HOME."

# ---------- 2. Nhập domain ----------
DOMAIN="${1:-}"
if [ -z "$DOMAIN" ]; then
    read -rp "Nhập hostname mail Zimbra (vd: mail.example.com): " DOMAIN
fi
DOMAIN="$(echo "$DOMAIN" | tr 'A-Z' 'a-z' | xargs)"
[[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || die "Domain không hợp lệ: $DOMAIN"

read -rp "Email nhận thông báo từ Let's Encrypt: " LE_EMAIL
[[ "$LE_EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]] || die "Email không hợp lệ."

# ---------- 3. Kiểm tra DNS ----------
SERVER_IP="$(curl -s4 --max-time 8 https://api.ipify.org || true)"
DOMAIN_IP="$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}')"
if [ -z "$DOMAIN_IP" ]; then
    die "$DOMAIN chưa phân giải được IP. Hãy trỏ A record về server trước."
fi
if [ -n "$SERVER_IP" ] && [ "$SERVER_IP" != "$DOMAIN_IP" ]; then
    warn "$DOMAIN trỏ về $DOMAIN_IP nhưng IP public của server là $SERVER_IP"
    read -rp "Vẫn tiếp tục? (y/N): " ans
    [[ "$ans" =~ ^[Yy]$ ]] || exit 1
fi
info "DNS: $DOMAIN -> $DOMAIN_IP"

# ---------- 4. Cài certbot ----------
if ! command -v certbot >/dev/null 2>&1; then
    warn "Chưa có certbot, đang cài..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y && apt-get install -y certbot curl
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y epel-release && dnf install -y certbot curl
    elif command -v yum >/dev/null 2>&1; then
        yum install -y epel-release && yum install -y certbot curl
    else
        die "Không nhận diện được package manager, hãy cài certbot thủ công."
    fi
fi
command -v certbot >/dev/null 2>&1 || die "Cài certbot thất bại."
info "certbot: $(certbot --version 2>&1)"

# ---------- 5. Tạo script deploy (dùng cho cả lần đầu và gia hạn) ----------
cat > "$DEPLOY_SCRIPT" <<'DEPLOY_EOF'
#!/bin/bash
# Deploy cert Let's Encrypt vào Zimbra. Tham số: $1 = domain
set -u
DOMAIN="$1"
ZIMBRA_HOME="/opt/zimbra"
SRC="/etc/letsencrypt/live/$DOMAIN"
WORK="$ZIMBRA_HOME/ssl/letsencrypt"
ISRG_ROOT_URL="https://letsencrypt.org/certs/isrgrootx1.pem"

[ -f "$SRC/fullchain.pem" ] || { echo "Không thấy cert tại $SRC"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK"
cp "$SRC/privkey.pem" "$WORK/privkey.pem"
cp "$SRC/cert.pem"    "$WORK/cert.pem"
cp "$SRC/chain.pem"   "$WORK/chain.pem"

# Zimbra yêu cầu chain đầy đủ tới root -> thêm ISRG Root X1
curl -fsSL "$ISRG_ROOT_URL" -o "$WORK/isrgrootx1.pem" || { echo "Không tải được ISRG Root X1"; exit 1; }
cat "$WORK/isrgrootx1.pem" >> "$WORK/chain.pem"

chown -R zimbra:zimbra "$WORK"
chmod 640 "$WORK"/*.pem

# Backup cert hiện tại
BK="$ZIMBRA_HOME/ssl/zimbra.bak.$(date +%Y%m%d-%H%M%S)"
cp -a "$ZIMBRA_HOME/ssl/zimbra" "$BK" && echo "Đã backup: $BK"

# Đặt private key vào đúng vị trí commercial
mkdir -p "$ZIMBRA_HOME/ssl/zimbra/commercial"
cp "$WORK/privkey.pem" "$ZIMBRA_HOME/ssl/zimbra/commercial/commercial.key"
chown zimbra:zimbra "$ZIMBRA_HOME/ssl/zimbra/commercial/commercial.key"

# Verify
su - zimbra -c "$ZIMBRA_HOME/bin/zmcertmgr verifycrt comm $WORK/privkey.pem $WORK/cert.pem $WORK/chain.pem" \
    || { echo "Verify cert thất bại, giữ nguyên cert cũ (backup: $BK)"; exit 1; }

# Deploy
su - zimbra -c "$ZIMBRA_HOME/bin/zmcertmgr deploycrt comm $WORK/cert.pem $WORK/chain.pem" \
    || { echo "Deploy cert thất bại (backup: $BK)"; exit 1; }

# Restart dịch vụ
su - zimbra -c "zmcontrol restart"
echo "Deploy hoàn tất."
DEPLOY_EOF
chmod 700 "$DEPLOY_SCRIPT"
info "Đã tạo $DEPLOY_SCRIPT"

# ---------- 6. Giải phóng port 80, lấy cert ----------
warn "Tạm dừng zmproxy để giải phóng port 80..."
su - zimbra -c "zmproxyctl stop" >/dev/null 2>&1 || true

if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE ':80$'; then
    warn "Port 80 vẫn đang bị chiếm:"
    ss -ltnp | grep ':80 ' || true
    su - zimbra -c "zmproxyctl start" >/dev/null 2>&1 || true
    die "Hãy giải phóng port 80 rồi chạy lại."
fi

certbot certonly --standalone \
    -d "$DOMAIN" \
    --non-interactive --agree-tos \
    -m "$LE_EMAIL" \
    --preferred-challenges http
CERTBOT_RC=$?

su - zimbra -c "zmproxyctl start" >/dev/null 2>&1 || true

[ $CERTBOT_RC -eq 0 ] || die "Lấy chứng chỉ thất bại. Kiểm tra DNS, firewall port 80 và log: /var/log/letsencrypt/letsencrypt.log"
info "Đã lấy chứng chỉ cho $DOMAIN"

# ---------- 7. Deploy ----------
"$DEPLOY_SCRIPT" "$DOMAIN" || die "Deploy thất bại."

# ---------- 8. Tự động gia hạn ----------
CRON_FILE="/etc/cron.d/zimbra-letsencrypt"
cat > "$CRON_FILE" <<CRON_EOF
# Gia hạn Let's Encrypt cho Zimbra (chạy 03:15 mỗi ngày, chỉ gia hạn khi sắp hết hạn)
15 3 * * * root certbot renew --quiet --cert-name $DOMAIN --preferred-challenges http \\
  --pre-hook "su - zimbra -c 'zmproxyctl stop'" \\
  --post-hook "su - zimbra -c 'zmproxyctl start'" \\
  --deploy-hook "$DEPLOY_SCRIPT $DOMAIN" >> /var/log/zimbra-letsencrypt.log 2>&1
CRON_EOF
chmod 644 "$CRON_FILE"
info "Đã tạo cron gia hạn tự động: $CRON_FILE"

# ---------- 9. Kết quả ----------
echo
info "HOÀN TẤT! Kiểm tra chứng chỉ:"
echo "  su - zimbra -c 'zmcertmgr viewdeployedcrt'"
echo "  echo | openssl s_client -connect $DOMAIN:443 -servername $DOMAIN 2>/dev/null | openssl x509 -noout -dates -issuer"
echo "  Test gia hạn: certbot renew --dry-run --cert-name $DOMAIN"
