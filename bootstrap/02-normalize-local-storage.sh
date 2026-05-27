#!/usr/bin/env bash
set -Eeuo pipefail

STORAGE_CFG="/etc/pve/storage.cfg"
BACKUP_DIR="/root/homelab-backups/storage"
mkdir -p "$BACKUP_DIR"

echo
echo "🧩 Proxmox local + Homelab NVMe storage normalize ediliyor..."

if [[ ! -f "$STORAGE_CFG" ]]; then
  echo "❌ $STORAGE_CFG bulunamadı. Bu script Proxmox host üzerinde çalışmalı."
  exit 1
fi

cp "$STORAGE_CFG" "$BACKUP_DIR/storage.cfg.backup.before-v245-storage.$(date +%F-%H%M%S)" || true

# Disabled/legacy dir: local bloğunu kaldır.
awk '
BEGIN { skip=0 }
$0=="dir: local" { skip=1; next }
skip && NF==0 { skip=0; next }
!skip { print }
' "$STORAGE_CFG" > /tmp/storage.cfg.new
cat /tmp/storage.cfg.new > "$STORAGE_CFG"

# Fresh BTRFS kurulumlarında local storage farklı isimlerle gelebiliyor.
# Homelab scriptleri klasik local:iso/... beklediği için normalize ediyoruz.
sed -i \
  -e 's/^btrfs: local-system$/btrfs: local/' \
  -e 's/^btrfs: local-btrfs$/btrfs: local/' \
  "$STORAGE_CFG"

storage_exists() {
  local s="$1"
  pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$s"
}

zpool_exists() {
  zpool list -H -o name 2>/dev/null | grep -qx "$1"
}

disk_has_children() {
  local dev="$1"
  # only bare disk without partitions/holders should be auto-used
  [[ "$(lsblk -n "$dev" 2>/dev/null | wc -l)" -gt 1 ]]
}

disk_is_mounted_or_claimed() {
  local dev="$1" name
  name="$(basename "$dev")"

  # Mounted filesystems under this disk?
  if lsblk -nr -o NAME,MOUNTPOINT "$dev" 2>/dev/null | awk '$2!="" {found=1} END{exit found?0:1}'; then
    return 0
  fi

  # Existing ZFS/LVM/md signatures?
  if wipefs -n "$dev" 2>/dev/null | grep -Eiq 'zfs_member|LVM2_member|linux_raid_member|crypto_LUKS'; then
    return 0
  fi

  # Kernel holders, e.g. dm/md
  if [[ -d "/sys/block/$name/holders" ]] && find "/sys/block/$name/holders" -mindepth 1 -maxdepth 1 | grep -q .; then
    return 0
  fi

  return 1
}

root_parent_disk() {
  local root_src pk
  root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
  [[ -n "$root_src" ]] || return 0
  pk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n1 || true)"
  [[ -n "$pk" ]] && echo "/dev/$pk"
}

is_root_disk() {
  local dev="$1" rootdisk
  rootdisk="$(root_parent_disk || true)"
  [[ -n "$rootdisk" && "$dev" == "$rootdisk" ]]
}

find_mld_m500_nvme() {
  local name model serial size type dev
  while read -r name model serial size type; do
    [[ "$type" == "disk" ]] || continue
    [[ "$name" == nvme* ]] || continue
    dev="/dev/$name"
    if grep -Eiq '(^|[[:space:]_-])MLD([[:space:]_-])*M500|MLD.*M500|M500' <<<"$model $serial"; then
      echo "$dev|$model|$serial|$size"
      return 0
    fi
  done < <(lsblk -dn -o NAME,MODEL,SERIAL,SIZE,TYPE | sed 's/[[:space:]][[:space:]]*/ /g')
  return 1
}

create_nvme_vm_two() {
  local storage="${MEDIA_VM_STORAGE:-nvme-vm-two}"
  local chia_storage="${CHIA_VM_STORAGE:-nvme-vm-two}"
  local dev="" model="" serial="" size="" ans=""

  # v2.4.5 standard: VM106 + VM107 use one shared dedicated Proxmox ZFS storage.
  if [[ "$storage" != "nvme-vm-two" || "$chia_storage" != "nvme-vm-two" ]]; then
    echo "ℹ️ MEDIA_VM_STORAGE/CHIA_VM_STORAGE override edilmiş: MEDIA=$storage CHIA=$chia_storage"
    echo "   nvme-vm-two otomatik oluşturma yine denenir; VM scriptleri override değerlerine uyar."
  fi

  echo
  echo "💽 v2.4.5 dedicated storage kontrolü: nvme-vm-two"
  echo "Hedef: MLD M500 NVMe -> ZFS pool + Proxmox storage 'nvme-vm-two'"
  echo "Kullanım: VM106 docker-media 512G, VM107 chia-farmer kalan güvenli alan."

  if storage_exists "nvme-vm-two"; then
    echo "✅ nvme-vm-two Proxmox storage zaten mevcut."
    return 0
  fi

  if zpool_exists "nvme-vm-two"; then
    echo "ℹ️ ZFS pool nvme-vm-two mevcut ama Proxmox storage yok; pvesm'e ekleniyor."
    pvesm add zfspool nvme-vm-two -pool nvme-vm-two -content images,rootdir -sparse 1 || true
    storage_exists "nvme-vm-two" && { echo "✅ nvme-vm-two storage eklendi."; return 0; }
  fi

  local found
  found="$(find_mld_m500_nvme || true)"
  if [[ -z "$found" ]]; then
    echo "❌ MLD M500 NVMe bulunamadı; nvme-vm-two oluşturulamadı."
    echo "   v2.4.5 artık VM106/VM107 için nvme-vm-two bekler. Storage hazır olmadan pipeline devam etmemeli."
    echo
    echo "Debug için öneri:"
    echo "  lsblk -dn -o NAME,MODEL,SERIAL,SIZE,TYPE"
    echo "  pvesm status"
    return 1
  fi

  IFS='|' read -r dev model serial size <<<"$found"
  echo "✅ Aday bulundu: $dev / model=$model / serial=$serial / size=$size"

  if is_root_disk "$dev"; then
    echo "❌ Güvenlik freni: $dev root/boot diski gibi görünüyor. Wipe edilmeyecek."
    return 1
  fi

  if disk_has_children "$dev"; then
    echo "❌ $dev üzerinde partition/child device var. Otomatik wipe edilmeyecek."
    echo "   Yanlış diski silmemek için kurulumu durduruyorum."
    lsblk "$dev" || true
    return 1
  fi

  if disk_is_mounted_or_claimed "$dev"; then
    echo "❌ $dev mount edilmiş veya ZFS/LVM/RAID gibi mevcut imza taşıyor. Otomatik wipe edilmeyecek."
    wipefs -n "$dev" || true
    return 1
  fi

  ans="${AUTO_CREATE_NVME_VM_TWO:-}"
  if [[ "$ans" != "1" ]]; then
    echo
    echo "DİKKAT: Bu işlem $dev diskini TAMAMEN SİLER ve ZFS pool 'nvme-vm-two' oluşturur."
    echo "Bu sadece boş/unused MLD M500 NVMe için güvenlidir."
    read -r -p "Devam etmek için büyük harfle YES yaz: " ans
    [[ "$ans" == "YES" ]] || { echo "❌ nvme-vm-two oluşturma iptal edildi."; return 1; }
  fi

  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y gdisk zfsutils-linux >/dev/null 2>&1 || true

  echo "🧹 Disk imzaları temizleniyor: $dev"
  wipefs -a "$dev" || true
  sgdisk --zap-all "$dev" || true
  partprobe "$dev" 2>/dev/null || true
  sleep 2

  echo "🧊 ZFS pool oluşturuluyor: nvme-vm-two -> $dev"
  zpool create -f -o ashift=12 -O compression=lz4 -O atime=off nvme-vm-two "$dev"
  pvesm add zfspool nvme-vm-two -pool nvme-vm-two -content images,rootdir -sparse 1 || true

  storage_exists "nvme-vm-two" || { echo "❌ nvme-vm-two pvesm doğrulaması başarısız."; return 1; }
  echo "✅ nvme-vm-two storage hazır."
}

create_nvme_vm_two

# Eski hatalı apt backup dosyalarını sources.list.d dışına taşı; apt warninglerini susturur.
APT_BACKUP_DIR="/root/homelab-backups/apt-sources"
mkdir -p "$APT_BACKUP_DIR"
find /etc/apt/sources.list.d -maxdepth 1 -type f \
  \( -name '*.backup.*' -o -name '*.bak.*' \) \
  -exec mv -f {} "$APT_BACKUP_DIR/" \; 2>/dev/null || true

echo
echo "===== Yeni storage.cfg ====="
cat "$STORAGE_CFG"

echo
echo "===== Proxmox storage durumu ====="
pvesm status || true

echo
echo "✅ local + nvme-vm-two storage normalize tamamlandı."
