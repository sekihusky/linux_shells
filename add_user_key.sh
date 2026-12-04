#!/bin/bash
# Ubuntu / Debian / Rocky Linux: create a user or append an SSH public key.
# Run interactively as root: bash add_user_key.sh
set -Eeuo pipefail
umask 077

fail() { printf '錯誤：%s\n' "$*" >&2; exit 1; }
trap 'printf "操作失敗（第 %s 行），已完成的變更不會自動復原。\n" "$LINENO" >&2' ERR
[[ $EUID -eq 0 ]] || fail '請以 root 執行 bash add_user_key.sh。'
for command in getent id ssh-keygen mktemp awk stat cp mv install useradd; do
  command -v "$command" >/dev/null || fail "缺少必要指令：$command"
done
if [[ -e /sys/fs/selinux/enforce ]]; then
  command -v restorecon >/dev/null || fail 'SELinux 已啟用，但缺少 restorecon（Rocky Linux 可安裝 policycoreutils）。'
fi

read -r -p '請輸入使用者名稱: ' username || fail '輸入已中斷。'
[[ $username =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail '帳號須以小寫字母或底線開頭，只能包含小寫字母、數字、底線、連字號，最多 32 字元。'
existing=false
if id "$username" >/dev/null 2>&1; then
  existing=true
  [[ $(id -u "$username") -ne 0 ]] || fail '此腳本不處理 root 或其他 UID 0 帳號。'
fi

printf '請貼上一行 SSH 公鑰（例如 ssh-ed25519 AAAA... comment）：\n'
IFS= read -r ssh_key || fail '輸入已中斷。'
ssh_key=${ssh_key%$'\r'}
read -r key_type key_blob key_comment <<< "$ssh_key"
case "$key_type" in
  ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
  *) fail '請輸入原始公鑰；不接受私鑰、authorized_keys 選項或不支援的金鑰類型。' ;;
esac
[[ -n ${key_blob:-} ]] || fail '公鑰內容不能為空。'
work_dir=$(mktemp -d)
staged_file=''
sudo_stage=''
cleanup() {
  [[ -z $staged_file ]] || rm -f -- "$staged_file"
  [[ -z $sudo_stage ]] || rm -f -- "$sudo_stage"
  rm -rf -- "$work_dir"
}
trap cleanup EXIT
printf '%s\n' "$ssh_key" > "$work_dir/key.pub"
ssh-keygen -lf "$work_dir/key.pub" || fail 'SSH 公鑰格式無效。'

read -r -p '是否授予免密碼 sudo（可執行所有 root 指令）？ [y/N] ' sudo_answer || fail '輸入已中斷。'
grant_sudo=false
case "$sudo_answer" in
  y|Y) grant_sudo=true ;;
  ''|n|N) ;;
  *) fail '請輸入 y 或 N。' ;;
esac

if $grant_sudo; then
  command -v sudo >/dev/null && command -v visudo >/dev/null || fail '請先安裝 sudo。'
  [[ -d /etc/sudoers.d ]] || fail '找不到 /etc/sudoers.d，請先確認主機的 sudo 設定。'
  visudo -c >/dev/null || fail '現有 sudoers 設定未通過檢查。'
  sudo_rule="/etc/sudoers.d/99-add-user-key-$username"
  sudo_stage=$(mktemp /etc/sudoers.d/.add-user-key.XXXXXX)
  printf '%s ALL=(root) NOPASSWD: ALL\n' "$username" > "$sudo_stage"
  chown 0:0 -- "$sudo_stage"
  chmod 0440 -- "$sudo_stage"
  visudo -cf "$sudo_stage" >/dev/null || fail '免密碼 sudo 規則未通過檢查。'
fi

if ! $existing; then
  useradd -m -U -s /bin/bash -p '!' "$username"
fi
account=$(getent passwd "$username") || fail '找不到帳號資料。'
IFS=: read -r account_name account_password user_uid user_gid account_gecos user_home user_shell <<< "$account"
[[ $user_home == /* && $user_home != / && -d $user_home && ! -L $user_home ]] || fail '家目錄必須是已存在的絕對路徑，且不能為 / 或符號連結。'
[[ $(stat -c %u -- "$user_home") == "$user_uid" ]] || fail '家目錄擁有者不是該使用者，請先手動確認。'
home_mode=$(stat -c %a -- "$user_home")
(( (8#$home_mode & 0022) == 0 )) || fail '家目錄可被群組或其他人寫入，請先手動修正。'

ssh_dir="$user_home/.ssh"
auth_file="$ssh_dir/authorized_keys"
[[ ! -L $ssh_dir && ! -L $auth_file ]] || fail '.ssh 或 authorized_keys 是符號連結，拒絕修改。'
[[ ! -e $ssh_dir || -d $ssh_dir ]] || fail '.ssh 不是目錄。'
[[ ! -e $auth_file || -f $auth_file ]] || fail 'authorized_keys 不是一般檔案。'
if [[ -e $auth_file ]]; then
  [[ $(stat -c %h -- "$auth_file") == 1 ]] || fail 'authorized_keys 有硬連結，拒絕修改。'
fi

install -d -m 700 -o "$user_uid" -g "$user_gid" -- "$ssh_dir"
# Match key material, including existing entries with restrictions. Do not
# append an unrestricted duplicate of a restricted key.
if [[ -f $auth_file ]] && awk -v type="$key_type" -v blob="$key_blob" '
  /^[[:space:]]*#/ { next }
  { for (i=1; i<NF; i++) if ($i == type && $(i+1) == blob) found=1 }
  END { exit !found }
' "$auth_file"; then
  printf '此公鑰已存在，保留原本的內容與限制。\n'
else
  staged_file=$(mktemp "$ssh_dir/.authorized_keys.XXXXXX")
  if [[ -f $auth_file ]]; then
    backup_file=$(mktemp "$ssh_dir/authorized_keys.backup.XXXXXX")
    cp -- "$auth_file" "$backup_file"
    chmod 600 -- "$backup_file"
    printf '原有金鑰已備份至：%s\n' "$backup_file"
    cat -- "$auth_file" > "$staged_file"
    # A blank separator also handles an existing file without a final newline.
    printf '\n' >> "$staged_file"
  fi
  printf '%s\n' "$ssh_key" >> "$staged_file"
  chown "$user_uid:$user_gid" -- "$staged_file"
  chmod 600 -- "$staged_file"
  mv -f -- "$staged_file" "$auth_file"
  staged_file=''
fi
chown "$user_uid:$user_gid" -- "$auth_file"
chmod 600 -- "$auth_file"
if [[ -e /sys/fs/selinux/enforce ]]; then
  restorecon -- "$ssh_dir" "$auth_file"
fi

if $grant_sudo; then
  sudo_rule_created=false
  if [[ -e $sudo_rule || -L $sudo_rule ]]; then
    [[ -f $sudo_rule && ! -L $sudo_rule ]] && cmp -s -- "$sudo_stage" "$sudo_rule" ||
      fail "既有 sudoers 規則與預期不同：$sudo_rule"
  else
    ln -T -- "$sudo_stage" "$sudo_rule"
    sudo_rule_created=true
  fi
  if ! sudo_check=$(LC_ALL=C visudo -c) || [[ $sudo_check != *"$sudo_rule: parsed OK"* ]]; then
    if $sudo_rule_created; then rm -- "$sudo_rule"; fi
    fail 'sudoers 規則未通過完整設定檢查，或主機未讀取該規則。'
  fi
  printf '免密碼 sudo 規則已設定於 %s\n' "$sudo_rule"
fi

printf '\n完成：%s 的公鑰已設定於 %s\n' "$username" "$auth_file"
printf '請保留目前連線，另開終端測試 SSH 登入；實際登入仍依 sshd 設定。\n'
