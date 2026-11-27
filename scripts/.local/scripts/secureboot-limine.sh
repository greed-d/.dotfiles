#!/usr/bin/env bash
#
# secureboot-limine.sh - sign Limine + systemd UKIs for UEFI Secure Boot on
# vanilla Arch, while keeping a Microsoft/Windows dual boot working.
#
# Defaults target this machine:
#   ESP            /boot
#   Limine binary  /boot/EFI/BOOT/BOOTX64.EFI
#   Limine config  /boot/EFI/BOOT/limine.conf
#   UKIs           /boot/EFI/Linux/*.efi
#
# What it does:
#   1. creates sbctl keys if they are missing
#   2. enrolls them plus Microsoft's certs (only when firmware is in Setup Mode)
#   3. regenerates UKIs so the sbctl mkinitcpio post-hook signs them
#   4. rebuilds Limine from the pristine package binary, enrolls the
#      limine.conf BLAKE2B hash, and signs it
#   5. verifies every signature
#
# Rebuilding Limine from /usr/share/limine/BOOTX64.EFI is deliberate:
# enrolling a config hash patches the EFI binary, which invalidates any
# existing signature. sbctl then refuses to sign it with "incorrect digest".
# Starting from the pristine binary every time avoids that trap.
#
# Usage: sudo ./secureboot-limine.sh [options]
#   --no-config-hash   don't enroll the limine.conf hash (no strict mode)
#   --no-rebuild       don't run mkinitcpio -P
#   --dry-run          print commands instead of running them
#   -y, --yes          don't prompt
#   -h, --help         show this help

set -euo pipefail

ESP="${ESP:-/boot}"
LIMINE_EFI="${LIMINE_EFI:-$ESP/EFI/BOOT/BOOTX64.EFI}"
LIMINE_CONF="${LIMINE_CONF:-$ESP/EFI/BOOT/limine.conf}"
UKI_DIR="${UKI_DIR:-$ESP/EFI/Linux}"
STOCK_LIMINE="${STOCK_LIMINE:-/usr/share/limine/BOOTX64.EFI}"

ENROLL_CONFIG=1
REBUILD_UKIS=1
ASSUME_YES=0
DRY_RUN=0

usage() {
	cat <<'EOF'
secureboot-limine.sh - sign Limine + UKIs for UEFI Secure Boot on vanilla Arch

Usage: sudo ./secureboot-limine.sh [options]

Options:
  --no-config-hash   don't enroll the limine.conf BLAKE2B hash (no strict mode;
                      also skips rebuilding Limine from the pristine package
                      binary)
  --no-rebuild       don't run mkinitcpio -P
  --dry-run          print commands instead of running them
  -y, --yes          don't prompt
  -h, --help         show this help

Defaults (override with env vars):
  ESP=/boot
  LIMINE_EFI=/boot/EFI/BOOT/BOOTX64.EFI
  LIMINE_CONF=/boot/EFI/BOOT/limine.conf
  UKI_DIR=/boot/EFI/Linux
  STOCK_LIMINE=/usr/share/limine/BOOTX64.EFI

By default the limine.conf hash is enrolled into Limine. This is what makes
Limine enforce strict Secure Boot policies (config checksum, no editor).
Re-running the script after editing limine.conf therefore updates the
enrolled hash automatically.
EOF
}

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

run() {
	if (( DRY_RUN )); then
		printf '+'
		printf ' %q' "$@"
		printf '\n'
	else
		"$@"
	fi
}

confirm() {
	(( ASSUME_YES )) && return 0
	local reply
	read -rp "$1 [y/N] " reply </dev/tty || return 1
	[[ $reply == [yY] || $reply == [yY][eE][sS] ]]
}

strip_ansi() {
	sed -E $'s/\x1b\\[[0-9;]*[[:alpha:]]//g'
}

orig_args=("$@")
while (($#)); do
	case "$1" in
		--config-hash)    ENROLL_CONFIG=1 ;;
		--no-config-hash) ENROLL_CONFIG=0 ;;
		--no-rebuild)     REBUILD_UKIS=0 ;;
		--dry-run)        DRY_RUN=1 ;;
		-y|--yes)         ASSUME_YES=1 ;;
		-h|--help)        usage; exit 0 ;;
		*)                usage >&2; exit 2 ;;
	esac
	shift
done

# Everything below needs root; help is handled above.
if [[ $EUID -ne 0 ]]; then
	exec sudo -- "$(readlink -f -- "$0")" "${orig_args[@]}"
fi

for cmd in sbctl findmnt; do
	command -v "$cmd" >/dev/null || die "required command not found: $cmd"
done
if (( ENROLL_CONFIG )); then
	for cmd in limine b2sum; do
		command -v "$cmd" >/dev/null || die "required command not found: $cmd"
	done
fi

findmnt -n --target "$ESP" >/dev/null 2>&1 || die "$ESP is not a mountpoint"
[[ -f $LIMINE_EFI  ]] || die "Limine binary not found: $LIMINE_EFI"
[[ -f $LIMINE_CONF ]] || die "Limine config not found: $LIMINE_CONF"

shopt -s nullglob
ukis=("$UKI_DIR"/*.efi)
shopt -u nullglob
((${#ukis[@]})) || die "no .efi UKIs found in $UKI_DIR"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

status_out=$(sbctl status 2>&1 | strip_ansi || true)
setup_mode=0
sb_enabled=0
(( $(grep -ciE '^Setup Mode:[[:space:]].*Enabled' <<<"$status_out" || true) )) && setup_mode=1
(( $(grep -ciE '^Secure Boot:[[:space:]].*Enabled' <<<"$status_out" || true) )) && sb_enabled=1
vendor=$(grep -iE '^Vendor Keys:' <<<"$status_out" | sed 's/^[^:]*:[[:space:]]*//' || true)

sbctl setup --print-state --json >"$tmpdir/state.json" 2>/dev/null || true
if grep -q '"installed"[[:space:]]*:[[:space:]]*true' "$tmpdir/state.json"; then
	have_keys=1
else
	have_keys=0
fi

if (( ! have_keys )); then
	log "No sbctl keys found; creating them"
	run sbctl create-keys
	have_keys=1
fi

if (( sb_enabled )); then
	log "Secure Boot is already enabled; skipping key enrollment"
	[[ $vendor == *microsoft* ]] || warn "Microsoft keys are not in the firmware db; the Windows entry will not boot"
elif (( setup_mode )); then
	log "Firmware is in Setup Mode"
	if confirm "Enroll sbctl keys plus Microsoft's keys into the firmware?"; then
		run sbctl enroll-keys --microsoft
	else
		die "aborted by user"
	fi
else
	log "Firmware is not in Setup Mode; skipping key enrollment"
	[[ $vendor == *microsoft* ]] || warn "Microsoft keys are not enrolled; the Windows entry will not boot under Secure Boot"
fi

builtin_count=$(grep -o 'builtin-db' <<<"$vendor" 2>/dev/null | wc -l || true)
builtin_count=${builtin_count//[!0-9]/}
builtin_count=${builtin_count:-0}
if (( builtin_count > 1 )); then
	warn "firmware db has $builtin_count 'builtin-db' entries (looks like --firmware-builtin was used)"
	warn "the CachyOS/Arch guidance is to re-enter Setup Mode (delete all Secure Boot keys"
	warn "in firmware), then re-run this script so only --microsoft is enrolled"
fi

if command -v efibootmgr >/dev/null 2>&1 && efibootmgr 2>/dev/null | grep -qi 'Windows Boot Manager'; then
	if [[ $vendor != *microsoft* ]] && (( sb_enabled )); then
		warn "Windows Boot Manager is present but Microsoft keys are not in db"
	fi
fi

if lsblk -f 2>/dev/null | grep -qi bitlocker; then
	warn "BitLocker is present; have the recovery key ready or suspend BitLocker before changing Secure Boot state"
fi

if grep -qE '^[[:space:]]*cmdline:' "$LIMINE_CONF"; then
	warn "limine.conf has cmdline: lines; for UKIs these are ignored once Secure Boot is on"
	warn "(systemd-stub uses the .cmdline embedded in the UKI, from /etc/kernel/cmdline)"
fi

if (( ENROLL_CONFIG )); then
	if grep -qE '^[[:space:]]*protocol:[[:space:]]*(linux|limine|multiboot)' "$LIMINE_CONF"; then
		die "refusing to enroll the config hash: limine.conf has non-'efi' protocol entries whose paths need '#<b2sum>' suffixes. Re-run with --no-config-hash or fix the config."
	fi
	[[ -f $STOCK_LIMINE ]] || die "pristine Limine binary not found: $STOCK_LIMINE"
fi

if (( REBUILD_UKIS )); then
	log "Regenerating UKIs (mkinitcpio -P); the sbctl post-hook signs them"
	run mkinitcpio -P
else
	log "Skipping UKI rebuild (--no-rebuild)"
fi

if (( ENROLL_CONFIG )); then
	hash=$(b2sum "$LIMINE_CONF" | awk '{print $1}')
	backup="$LIMINE_EFI.bak.$(date +%Y%m%d-%H%M%S)"
	log "Config BLAKE2B: $hash"
	log "Backing up current Limine to $backup"
	run cp -a "$LIMINE_EFI" "$backup"

	log "Building fresh Limine from $STOCK_LIMINE, enrolling config hash, signing"
	run cp -f "$STOCK_LIMINE" "$tmpdir/BOOTX64.EFI"
	run limine enroll-config "$tmpdir/BOOTX64.EFI" "$hash"
	run sbctl sign -o "$tmpdir/BOOTX64.EFI.signed" "$tmpdir/BOOTX64.EFI"
	run install -m 0644 "$tmpdir/BOOTX64.EFI.signed" "$LIMINE_EFI"
	run sbctl sign -s "$LIMINE_EFI"
else
	log "Signing Limine"
	if ! run sbctl sign -s "$LIMINE_EFI"; then
		die "could not sign $LIMINE_EFI (a stale signature gives 'incorrect digest'). Re-run with --config-hash to rebuild from the pristine binary."
	fi
fi

failed=0
for uki in "${ukis[@]}"; do
	log "Signing/registering $uki"
	if ! run sbctl sign -s "$uki"; then
		warn "failed to sign $uki"
		failed=1
	fi
done
(( failed )) && die "one or more UKIs could not be signed; try without --no-rebuild"

if (( ! DRY_RUN )); then
	log "Verifying signatures"
	failed=0
	for file in "$LIMINE_EFI" "${ukis[@]}"; do
		output=$(sbctl verify "$file" 2>&1 || true)
		if ! grep -q 'is signed' <<<"$output"; then
			warn "not verified: $file"
			failed=1
		fi
	done
	(( failed )) && die "signature verification failed"
fi

echo
log "Done."
if (( ! DRY_RUN )); then
	sbctl status || true
fi
if (( ! sb_enabled )); then
	echo
	log "Next: enable Secure Boot in firmware, then check with:"
	echo "    sbctl status"
	echo "    bootctl status"
fi