#!/usr/bin/env bash
# build_image.sh: link a compiled Silica program into a UEFI application for x86_64-pc_uefi.
#
#   build_image.sh <build-dir> <out.efi>
#
# <build-dir> holds the program's assembly units (*.sams, __silica_runtime.sams among them), as a
# `silica build` leaves them in .silica-build/<name>/. The units are assembled as ELF, linked with the
# pack's start code and OS services (board/runtime) by silica_pc_uefi.ld into a static position-
# independent executable, checked, and converted to PE32+ by objcopy (target sheet, decision D-Q3).
# Runs on a Linux host with clang and GNU binutils (decision D-Q8: nix).
set -euo pipefail

die() { echo "build_image: $*" >&2; exit 1; }

[ $# -eq 2 ] || die "usage: build_image.sh <build-dir> <out.efi>"
build_dir="$1"
out="$2"
here="$(cd "$(dirname "$0")" && pwd)"
runtime="$here/../runtime"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

shopt -s nullglob
units=("$build_dir"/*.sams)
[ ${#units[@]} -gt 0 ] || die "no .sams units in $build_dir"

objects=()
for unit in "${units[@]}"; do
  obj="$work/$(basename "${unit%.sams}").o"
  clang -c -x assembler -o "$obj" "$unit"
  objects+=("$obj")
done
for src in "$runtime"/rt_uefi_*.S; do
  obj="$work/$(basename "${src%.S}").o"
  clang -c -o "$obj" "$src"
  objects+=("$obj")
done

elf="$work/program.elf"
ld -static -pie --no-dynamic-linker -nostdlib -Bsymbolic -z norelro -z noexecstack \
   -T "$runtime/silica_pc_uefi.ld" -o "$elf" "${objects[@]}" \
  || die "link failed (an undefined symbol is a service rt_uefi_platform.S must provide or stub)"

# The start code applies only R_X86_64_RELATIVE relocations and assumes a TLS segment aligned to 64.
others="$(readelf -rW "$elf" | awk '/R_X86_64_/ && $3 != "R_X86_64_RELATIVE" {print $3}' | sort -u)"
[ -z "$others" ] || die "relocations other than R_X86_64_RELATIVE: $others"
tls_align="$(readelf -lW "$elf" | awk '$1 == "TLS" {print $NF}')"
[ -z "$tls_align" ] || [ "$tls_align" = "0x40" ] || die "TLS segment alignment is $tls_align, not 0x40"

objcopy -j .text -j .reloc -j .data -j .tdata -j .dynamic -j .rela -j .dynsym \
        --target efi-app-x86_64 --subsystem=10 "$elf" "$out"
cp "$elf" "${out%.efi}.elf"   # kept beside the image, for mapping addresses to symbols
echo "build_image: $out ($(stat -c %s "$out") bytes, $(readelf -rW "$elf" | grep -c R_X86_64_RELATIVE) relocations)"
