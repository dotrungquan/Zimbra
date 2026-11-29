# Zimbra — Bộ script quản trị mail server

Bộ script Shell quản trị mail server Zimbra.

## Có gì trong repo

- `zimbra-backup.sh`, `backup-zimbra.sh` — sao lưu Zimbra
- `zimbra-letsencrypt.sh` — cài/gia hạn chứng chỉ Let's Encrypt
- `change-hostname.sh`, `change-ip-zimbra.sh` — đổi hostname/IP
- `change-logo-zimbra.sh` — đổi logo trang đăng nhập
- `delegate-admin.sh`, `zimbra-admin.sh` — phân quyền quản trị
- `check_quota_account.sh` — kiểm tra dung lượng tài khoản

## Lưu ý

- Chạy bằng quyền root (hoặc user zimbra tùy script) trên mail server Zimbra.
- Sao lưu trước khi đổi hostname/IP.
