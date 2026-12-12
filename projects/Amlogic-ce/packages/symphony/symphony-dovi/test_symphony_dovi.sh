#!/bin/sh
# test_symphony_dovi.sh - drive scripts/symphony-dovi (the boot step that finds
# Amlogic's dovi.ko on a USB stick) against fake /storage, /proc/mounts and
# stand-in vfat devices. Run by the package build (python3 + coreutils).
# Amlogic's real module is in no image and no git tree, so the fixtures are
# minimal aarch64 ELF objects built here with the .modinfo the real one has.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
R=$T/r; FAILS=0; N=0
BIN=$T/bin; mkdir -p $BIN
cp "$HERE/scripts/symphony-dovi" $BIN/
export SYMDOVI_ROOT=$R SYMDOVI_NO_SYSTEM=1 SYMDOVI_WAIT=0

ok()  { N=$((N+1)); echo "ok   $N $*"; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL $N $*"; }
run() { python3 $BIN/symphony-dovi "$@" > $R/out 2>&1; echo $? > $R/rc; }
has() { grep -q "$1" $R/out && ok "$2" || bad "$2: wanted '$1' in: $(cat $R/out)"; }
no()  { grep -q "$1" $R/out && bad "$2: did NOT want '$1' in: $(cat $R/out)" || ok "$2"; }

# A kernel module is identified by structure, not by name, so the fixtures are
# real ELF64 aarch64 relocatables carrying a .modinfo section.
cat > $T/mkmod.py <<'PY'
import struct, sys

def mod(path, name, desc, vermagic, machine=183, etype=1):
    info = b''.join(b'%s\0' % s.encode() for s in (
        'name=' + name, 'description=' + desc, 'license=AML', 'vermagic=' + vermagic))
    names = b'\0.modinfo\0.shstrtab\0'
    shoff, shentsize, shnum = 64, 64, 3
    data = shoff + shentsize * shnum
    eh = bytearray(64)
    eh[0:7] = b'\x7fELF\x02\x01\x01'
    struct.pack_into('<HHI', eh, 16, etype, machine, 1)
    struct.pack_into('<Q', eh, 40, shoff)
    struct.pack_into('<HHH', eh, 58, shentsize, shnum, 2)

    def sh(nameoff, typ, off, size):
        b = bytearray(64)
        struct.pack_into('<II', b, 0, nameoff, typ)
        struct.pack_into('<QQ', b, 24, off, size)
        return bytes(b)

    shdrs = (sh(0, 0, 0, 0)
             + sh(names.index(b'.modinfo'), 1, data, len(info))
             + sh(names.index(b'.shstrtab'), 3, data + len(info), len(names)))
    open(path, 'wb').write(bytes(eh) + shdrs + info + names)

a = sys.argv
mod(a[1], a[2], a[3], a[4], int(a[5]) if len(a) > 5 else 183)
PY
GOOD='5.15.170-android14-11-g7f9c2d1e4b68-dirty SMP preempt mod_unload modversions aarch64'
OLD='5.15.100-android14-11-gdeadbeef SMP preempt mod_unload modversions aarch64'
mkmod() { python3 $T/mkmod.py "$@"; }
good() { mkmod "$1" dovi_gen_5_15_2026 'Amlogic Dolby Vision Driver' "$GOOD"; }

reset() {
  rm -rf $R; mkdir -p $R/storage/.config $R/proc $R/sticks/plain $R/sticks/sym/SYMPHONY $R/var/media
  : > $R/proc/mounts
}
# Stand-in devices: "<dev>=<dir>" pairs symphony-dovi reads in place of
# blkid + mount, in device order.
devs() { export SYMDOVI_DEVS="$1"; }

# --- nothing anywhere
reset; devs ""
run scan
[ "$(cat $R/rc)" = 0 ] && ok "scan exits 0 with no devices" || bad "rc $(cat $R/rc)"
has "no dovi.ko found" "scan says how to provision"
[ -e $R/storage/.config/dovi.ko ] && bad "wrote a module from nowhere" || ok "nothing captured"

# --- the root of a plain FAT32 stick
reset; good $R/sticks/plain/dovi.ko; devs "/dev/sda1=$R/sticks/plain"
run scan
has "captured" "captures from the root of a plain stick"
cmp -s $R/sticks/plain/dovi.ko $R/storage/.config/dovi.ko \
  && ok "captured bytes match the stick" || bad "captured bytes differ"

# --- a stick this step mounts itself is unmounted before the copy: the module
# has to have been read while it was mounted (it failed with ENOENT on the
# first public stick, 2026-10-26)
reset; good $R/sticks/plain/dovi.ko; cp $R/sticks/plain/dovi.ko $T/orig.ko; devs "/dev/sda1=$R/sticks/plain"
SYMDOVI_STUB_UMOUNT=1 run scan
has "captured" "captures from a stick that is unmounted before the copy"
cmp -s $T/orig.ko $R/storage/.config/dovi.ko && ok "the bytes read while mounted are the ones written" || bad "captured bytes differ or are missing: $(cat $R/out)"

# --- SYMPHONY/dovi.ko on the Symphony stick
reset; good $R/sticks/sym/SYMPHONY/dovi.ko; devs "/dev/sdb1=$R/sticks/sym"
run scan
has "SYMPHONY/dovi.ko is dovi_gen" "captures from SYMPHONY/ on the Symphony stick"
[ -s $R/storage/.config/dovi.ko ] && ok "SYMPHONY capture landed" || bad "nothing landed"

# --- SYMPHONY/ wins over the root of the same stick
reset; good $R/sticks/sym/SYMPHONY/dovi.ko
mkmod $R/sticks/sym/dovi.ko dovi_root 'Amlogic Dolby Vision Driver' "$GOOD"
devs "/dev/sdb1=$R/sticks/sym"
run scan
has "SYMPHONY/dovi.ko" "SYMPHONY/ is searched before the stick root"
no "dovi_root" "the root copy was not taken"

# --- the module under the name it was downloaded with: no rename needed
reset; good $R/sticks/plain/5.15_2.6_dovi_patched_fix_fel.ko; devs "/dev/sda1=$R/sticks/plain"
run scan
has "5.15_2.6_dovi_patched_fix_fel.ko is dovi_gen" "a module under its download name is found"
cmp -s $R/sticks/plain/5.15_2.6_dovi_patched_fix_fel.ko $R/storage/.config/dovi.ko \
  && ok "the renamed-nothing module is captured as dovi.ko" || bad "capture differs: $(cat $R/out)"

# --- a browser's double extension, upper case, a macOS AppleDouble beside it
reset; good $R/sticks/plain/DOVI.KO.KO
echo "AppleDouble resource fork" > $R/sticks/plain/._DOVI.KO.KO
devs "/dev/sda1=$R/sticks/plain"
run scan
has "captured" "DOVI.KO.KO is found"
no "._DOVI" "the ._ AppleDouble file is not even tried"

# --- dovi.ko is tried before any other .ko in the same directory
reset; good $R/sticks/plain/dovi.ko
mkmod $R/sticks/plain/a_other.ko dovi_other 'Amlogic Dolby Vision Driver' "$GOOD"
devs "/dev/sda1=$R/sticks/plain"
run scan
has "/dovi.ko is dovi_gen" "dovi.ko wins over another .ko"
no "dovi_other" "the other .ko was not taken"

# --- other .ko files that are not the module are passed over
reset; mkmod $R/sticks/plain/a_snd.ko snd_hda_intel 'Intel HDA driver' "$GOOD"
good $R/sticks/plain/z_fel.ko
devs "/dev/sda1=$R/sticks/plain"
run scan
has "a_snd.ko rejected - not the Dolby Vision driver" "an unrelated .ko is rejected"
has "z_fel.ko is dovi_gen" "and the module after it is taken"

# --- non-.ko files are ignored
reset; good $R/sticks/plain/dovi.bin; devs "/dev/sda1=$R/sticks/plain"
run scan
has "no dovi.ko found" "a module not ending .ko is not looked at"

# --- already captured: no scan at all
reset; good $R/storage/.config/dovi.ko; good $R/sticks/plain/dovi.ko
devs "/dev/sda1=$R/sticks/plain"
run scan
has "already" "a valid module in place skips the scan"
no "captured" "nothing re-copied"

# --- a module for too old a kernel is rejected, not insmod'd later
reset; mkmod $R/sticks/plain/dovi.ko dovi_gen_5_15_2026 'Amlogic Dolby Vision Driver' "$OLD"
devs "/dev/sda1=$R/sticks/plain"
run scan
has "needs at least 5.15.137" "rejects a module built for an older kernel"
[ -e $R/storage/.config/dovi.ko ] && bad "captured an old module" || ok "old module not captured"

# --- the wrong file under the right name
reset; echo "this is not a kernel module" > $R/sticks/plain/dovi.ko
devs "/dev/sda1=$R/sticks/plain"
run scan
has "not an aarch64 kernel module" "rejects a file that is not a module"
[ -e $R/storage/.config/dovi.ko ] && bad "captured a non-module" || ok "non-module not captured"

# --- some other module named dovi.ko
reset; mkmod $R/sticks/plain/dovi.ko snd_hda_intel 'Intel HDA driver' "$GOOD"
devs "/dev/sda1=$R/sticks/plain"
run scan
has "not the Dolby Vision driver" "rejects an unrelated kernel module"

# --- an x86_64 module (wrong arch: EM_X86_64 = 62)
reset; mkmod $R/sticks/plain/dovi.ko dovi_gen_5_15_2026 'Amlogic Dolby Vision Driver' "$GOOD" 62
devs "/dev/sda1=$R/sticks/plain"
run scan
has "not an aarch64 kernel module" "rejects a module for another architecture"

# --- a truncated download
reset; good $T/whole.ko; head -c 100 $T/whole.ko > $R/sticks/plain/dovi.ko
devs "/dev/sda1=$R/sticks/plain"
run scan
has "not an aarch64 kernel module" "rejects a truncated module"

# --- the partitions behind /flash and /storage are never candidates
reset; good $R/sticks/plain/dovi.ko
printf '/dev/sda1 /flash vfat ro 0 0\n' > $R/proc/mounts
devs "/dev/sda1=$R/sticks/plain"
run scan
has "no dovi.ko found" "skips the partition mounted at /flash"
reset; good $R/sticks/plain/dovi.ko
printf '/dev/mmcblk0p2 /storage ext4 rw 0 0\n/dev/sda1 /flash vfat ro 0 0\n' > $R/proc/mounts
devs "/dev/sda1=$R/sticks/plain"
run scan
has "no dovi.ko found" "skips the partition mounted at /storage"

# --- a stick udevil has ALREADY mounted is read in place, not skipped.
# This is the Symphony stick's normal state by the time this step runs.
reset; good $R/sticks/sym/SYMPHONY/dovi.ko
printf '/dev/sda1 /flash vfat ro 0 0\n/dev/sdb1 /var/media/symphony-usb vfat rw 0 0\n' > $R/proc/mounts
devs "/dev/sda1=$R/sticks/plain,/dev/sdb1=$R/sticks/sym"
run scan
has "captured" "a stick already mounted under /var/media is still searched"
[ -s $R/storage/.config/dovi.ko ] && ok "the module came off the mounted stick" || bad "nothing captured"

# --- the root of the Symphony stick works too, not just SYMPHONY/
reset; good $R/sticks/sym/dovi.ko
printf '/dev/sdb1 /var/media/symphony-usb vfat rw 0 0\n' > $R/proc/mounts
devs "/dev/sdb1=$R/sticks/sym"
run scan
has "captured" "dovi.ko in the root of the Symphony stick is found"

# --- a second device is searched when the first has nothing
reset; good $R/sticks/sym/SYMPHONY/dovi.ko
devs "/dev/sda1=$R/sticks/plain,/dev/sdb1=$R/sticks/sym"
run scan
has "captured" "falls through to the next device"

# --- notify: only when the module actually loaded
reset; good $R/storage/.config/dovi.ko
printf 'dovi 466944 0 - Live 0xffffffc008a00000 (O)\n' > $R/proc/modules
run notify
has "would notify: Driver loaded from the USB stick" "notify names the stick when we captured it"
reset; printf 'dovi 466944 0 - Live 0xffffffc008a00000 (O)\n' > $R/proc/modules
run notify
has "would notify: Driver loaded from the system" "notify says system when the module came from elsewhere"
reset; printf 'snd_hda_intel 1234 0 - Live 0x0\n' > $R/proc/modules
run notify
has "not loaded" "notify is silent when the module did not load"
[ "$(cat $R/rc)" = 0 ] && ok "notify exits 0 with no module" || bad "notify rc $(cat $R/rc)"
reset; : > $R/proc/modules
run notify
has "not loaded" "notify is silent with an empty /proc/modules"
# the toast text must survive Kodi's comma-splitting builtin
reset; good $R/storage/.config/dovi.ko
printf 'dovi_gen 466944 0 - Live 0x0\n' > $R/proc/modules
run notify
grep -q "would notify: Driver loaded from the USB stick$" $R/out \
  && ok "the toast text has no comma" || bad "toast text: $(cat $R/out)"

# --- notify is once per BOOT, not once per Kodi restart
reset; good $R/storage/.config/dovi.ko
printf 'dovi 466944 0 - Live 0x0\n' > $R/proc/modules
run notify
has "would notify" "first notify of the boot speaks"
run notify
has "already notified this boot" "a Kodi restart in the same boot stays quiet"
no "would notify" "no second toast"
[ "$(cat $R/rc)" = 0 ] && ok "the quiet notify exits 0" || bad "rc $(cat $R/rc)"
# /run is tmpfs: the next boot has no marker and speaks again
rm -f $R/run/symphony-dovi.notified
run notify
has "would notify" "the next boot speaks again"

# --- status
reset; good $R/storage/.config/dovi.ko
run status
has "dovi_module=dovi_gen_5_15_2026, kernel 5.15.170" "status names the module"
reset; run status
has "dovi_why=absent" "status says when there is none"

# --- nothing is ever written back to a stick
reset; good $R/sticks/sym/SYMPHONY/dovi.ko
before="$(ls -lR $R/sticks | sha256sum)"
devs "/dev/sdb1=$R/sticks/sym"
run scan
has "captured" "captured from the stick"
[ "$(ls -lR $R/sticks | sha256sum)" = "$before" ] \
  && ok "the sticks were left untouched" || bad "something was written to a stick"
[ -e $R/sticks/sym/dovi.ko ] && bad "a copy appeared in the stick root" || ok "no copy made in the stick root"

# --- corrections: a corrected copy in /run for dovi-loader, the original untouched
# A module WITH a symbol table and the two functions the corrections look in.
cat > $T/mkfull.py <<'PY'
import struct, sys
NOP = 0xd503201f
L2PQ = [NOP, 0x937efd08, 0x0b080128, NOP]
CTC = [NOP, 0x11200008, NOP, 0x11000808, NOP, 0x11200008, 0x11000808, 0x11200008, 0x11000808,
       NOP, 0x1140098c, 0x12103d8d, 0x53107d8c, NOP]

def mod(path, variant, declared=None):
    ctc = list(CTC)
    l2pq = list(L2PQ)
    if variant == 'fixed':                  # the corrected instructions already in place
        l2pq[1] = 0x9362fd08
        ctc = [NOP, 0x11400808, NOP, 0x11400808, NOP, 0x11400808, 0x11000808, 0x11400808, 0x11000808,
               NOP, 0x1140218c, 0x12103d8d, 0x53107d8c, NOP]
    if variant == 'context':
        ctc[11] = NOP                       # not the instruction that must follow
    if variant == 'count':
        ctc += [0x11200008]                 # a fourth occurrence
    text = struct.pack('<%dI' % (len(l2pq) + len(ctc)), *(l2pq + ctc))
    info = b''.join(b'%s\0' % s.encode() for s in (
        'name=dovi_gen_5_15_2026', 'description=Amlogic Dolby Vision Driver', 'license=AML',
        'vermagic=5.15.170-android14-11-g7f9c2d1e4b68-dirty SMP preempt mod_unload modversions aarch64')
        + (('dovi_corrections=' + declared,) if declared is not None else ()))
    names = b'\0.modinfo\0.shstrtab\0.text\0.symtab\0.strtab\0'
    strtab = b'\0L2PQXLut\0CreateToneCurve\0'
    info += b'\0' * (-(len(info) + len(names)) % 4)   # .text stays word-aligned in the file: words() compares by word
    funcs = [] if variant == 'stripped' else [(1, 0, len(L2PQ) * 4), (10, len(L2PQ) * 4, len(ctc) * 4)]
    symtab = bytes(24) + b''.join(struct.pack('<IBBHQQ', n, 0x12, 0, 3, v, sz) for n, v, sz in funcs)
    shnum = 6
    data = 64 + 64 * shnum
    offs, pos = [], data
    for blob in (info, names, text, symtab, strtab):
        offs.append(pos); pos += len(blob)
    eh = bytearray(64)
    eh[0:7] = b'\x7fELF\x02\x01\x01'
    struct.pack_into('<HHI', eh, 16, 1, 183, 1)
    struct.pack_into('<Q', eh, 40, 64)
    struct.pack_into('<HHH', eh, 58, 64, shnum, 2)

    def sh(name, typ, off, size, link=0):
        return struct.pack('<IIQQQQIIQQ', names.index(name) if name else 0, typ, 0, 0, off, size, link, 0, 0, 0)

    shdrs = (sh(None, 0, 0, 0) + sh(b'.modinfo', 1, offs[0], len(info)) + sh(b'.shstrtab', 3, offs[1], len(names))
             + sh(b'.text', 1, offs[2], len(text)) + sh(b'.symtab', 2, offs[3], len(symtab), 5)
             + sh(b'.strtab', 3, offs[4], len(strtab)))
    open(path, 'wb').write(bytes(eh) + shdrs + info + names + text + symtab + strtab)

mod(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else '', sys.argv[3] if len(sys.argv) > 3 else None)
PY
full() { python3 $T/mkfull.py "$@"; }
# how many 4-byte words differ between two files of the same size
words() { python3 -c "
import sys
a,b=open(sys.argv[1],'rb').read(),open(sys.argv[2],'rb').read()
print(-1 if len(a)!=len(b) else sum(a[i:i+4]!=b[i:i+4] for i in range(0,len(a),4)))" "$1" "$2"; }
P=$R/run/symphony/dovi.ko

reset; full $R/storage/.config/dovi.ko; cp $R/storage/.config/dovi.ko $T/orig.ko; devs ""
run scan
[ "$(cat $R/rc)" = 0 ] && ok "scan exits 0 after correcting" || bad "rc $(cat $R/rc)"
has "correction hlg_ootf: applied" "the HLG correction is logged"
has "correction tone_lut_rounding: applied" "the tone rounding correction is logged"
has "correction sat_lut_rounding: applied" "the saturation rounding correction is logged"
[ -f $P ] && ok "a corrected copy is in /run/symphony" || bad "no corrected copy"
cmp -s $R/storage/.config/dovi.ko $T/orig.ko && ok "the module on /storage is untouched" || bad "the captured module was modified"
[ "$(words $T/orig.ko $P)" = 5 ] && ok "exactly the 5 expected instructions differ" || bad "$(words $T/orig.ko $P) words differ"
python3 - $P <<'PY' && ok "the corrected words are the intended ones, and only in the first branch" || bad "wrong words in the corrected copy"
import struct, sys
b = open(sys.argv[1], 'rb').read()
i = b.index(struct.pack('<I', 0x9362fd08))                 # the corrected asr
w = struct.unpack_from('<18I', b, i - 4)
NOP = 0xd503201f
want = [NOP, 0x9362fd08, 0x0b080128, NOP,
        NOP, 0x11400808, NOP, 0x11400808, NOP, 0x11400808, 0x11000808, 0x11200008, 0x11000808,
        NOP, 0x1140218c, 0x12103d8d, 0x53107d8c, NOP]
sys.exit(0 if list(w) == want else 1)
PY
run status
has "dovi_corrections=hlg_ootf,sat_lut_rounding,tone_lut_rounding" "status lists the corrections in the loaded copy"
has "^dovi_uncorrected=$" "status has nothing left uncorrected"

# --- a captured module is corrected in the same boot
reset; full $R/sticks/plain/dovi.ko; devs "/dev/sda1=$R/sticks/plain"
run scan
has "captured" "captured from the stick"
[ -f $P ] && ok "and corrected in the same boot" || bad "no corrected copy after a capture"

# --- a module the corrections do not match loads as it is
reset; good $R/storage/.config/dovi.ko; devs ""
run scan
has "no function L2PQXLut" "a module without the function is reported"
[ -e $P ] && bad "a corrected copy was written with nothing corrected" || ok "no corrected copy: the loader takes the original"
run status
has "^dovi_corrections=$" "status shows no corrections"
has "dovi_uncorrected=.*tone_lut_rounding: no function CreateToneCurve" "status says why"

reset; full $R/storage/.config/dovi.ko stripped; devs ""
run scan
[ -e $P ] && bad "corrected a module with no symbols" || ok "a module with no function symbols is left alone"

# --- one correction that does not match is skipped; the others are made
reset; full $R/storage/.config/dovi.ko context; cp $R/storage/.config/dovi.ko $T/orig.ko; devs ""
run scan
has "correction tone_lut_rounding: CreateToneCurve: expected 1140098c 1 time(s), found 0" "a different following instruction skips that correction"
has "correction hlg_ootf: applied" "the others are still made"
[ "$(words $T/orig.ko $P)" = 4 ] && ok "4 instructions differ without it" || bad "$(words $T/orig.ko $P) words differ"

reset; full $R/storage/.config/dovi.ko count; cp $R/storage/.config/dovi.ko $T/orig.ko; devs ""
run scan
has "correction sat_lut_rounding: CreateToneCurve: expected 11200008 3 time(s), found 4" "an unexpected number of occurrences skips that correction"
[ "$(words $T/orig.ko $P)" = 2 ] && ok "none of its sites were changed" || bad "$(words $T/orig.ko $P) words differ"

# --- the switch: empty = load the module as supplied
reset; full $R/storage/.config/dovi.ko; : > $R/storage/.config/dovi.nopatch; devs ""
run scan
has "loading .*dovi.ko uncorrected" "an empty dovi.nopatch is logged"
[ -e $P ] && bad "a corrected copy exists with dovi.nopatch" || ok "no corrected copy with an empty dovi.nopatch"
run status
has "dovi_uncorrected=.*hlg_ootf: switched off" "status says they are switched off"

# --- the switch: names = leave those out
reset; full $R/storage/.config/dovi.ko; cp $R/storage/.config/dovi.ko $T/orig.ko
printf 'sat_lut_rounding\nhlg_ootf\n' > $R/storage/.config/dovi.nopatch; devs ""
run scan
has "correction sat_lut_rounding: switched off" "a named correction is left out"
has "correction tone_lut_rounding: applied" "the unnamed one is made"
[ "$(words $T/orig.ko $P)" = 1 ] && ok "only the tone correction's instruction differs" || bad "$(words $T/orig.ko $P) words differ"
run status
has "^dovi_corrections=tone_lut_rounding$" "status lists only what was applied"

# --- a corrected copy from an earlier run does not outlive its module or its switch
reset; full $R/storage/.config/dovi.ko; devs ""
run scan
[ -f $P ] && ok "corrected" || bad "no corrected copy"
: > $R/storage/.config/dovi.nopatch
run scan
[ -e $P ] && bad "the old corrected copy survived the switch" || ok "switching off removes the corrected copy"
rm $R/storage/.config/dovi.nopatch $R/storage/.config/dovi.ko
run scan
[ -e $P ] && bad "a corrected copy with no module" || ok "no module, no corrected copy"

# --- the copy is made from the module dovi-loader would load: the slot's own first
reset; full $R/storage/.config/dovi.ko; mkdir -p $R/flash; good $R/flash/dovi_B.ko
echo 'BOOT_IMAGE=kernel.img SYSTEM_IMAGE=SYSTEM_B quiet' > $R/proc/cmdline; devs ""
run scan
has "no function L2PQXLut" "the booted slot's module is the one examined"
[ -e $P ] && bad "corrected the wrong module" || ok "no copy of the captured module while a slot module wins"
echo 'BOOT_IMAGE=kernel.img SYSTEM_IMAGE=SYSTEM_A quiet' > $R/proc/cmdline
run scan
[ -f $P ] && ok "the other slot's module is not considered" || bad "no corrected copy on slot A"

# --- a module that says it already carries corrections
reset; full $R/storage/.config/dovi.ko fixed 'hlg_ootf,sat_lut_rounding,tone_lut_rounding'; devs ""
run scan
has "correction hlg_ootf: built in" "a declared correction is logged as built in"
no "expected" "nothing is looked for in a module that declares all three"
[ -e $P ] && bad "a corrected copy of a module with everything built in" || ok "no corrected copy: the module loads as it is"
run status
has "^dovi_corrections=hlg_ootf,sat_lut_rounding,tone_lut_rounding$" "status counts the built-in corrections"
has "^dovi_built_in=hlg_ootf,sat_lut_rounding,tone_lut_rounding$" "and says they are the module's own"
has "^dovi_uncorrected=$" "nothing is reported as uncorrected"

# declared, though the instructions the correction looks for are there: left alone
reset; full $R/storage/.config/dovi.ko '' 'hlg_ootf'; cp $R/storage/.config/dovi.ko $T/orig.ko; devs ""
run scan
[ "$(words $T/orig.ko $P)" = 4 ] && ok "a declared correction's site is not touched; the other two are made" || bad "$(words $T/orig.ko $P) words differ"
run status
has "^dovi_corrections=hlg_ootf,sat_lut_rounding,tone_lut_rounding$" "status lists built-in and applied together"
has "^dovi_built_in=hlg_ootf$" "only the declared one is the module's own"

# the switch does not undo what is in the module
reset; full $R/storage/.config/dovi.ko '' 'hlg_ootf tone_lut_rounding'; : > $R/storage/.config/dovi.nopatch; devs ""
run scan
[ -e $P ] && bad "a corrected copy with dovi.nopatch" || ok "no corrected copy with dovi.nopatch and built-in corrections"
run status
has "^dovi_corrections=hlg_ootf,tone_lut_rounding$" "built-in corrections stay in force with dovi.nopatch"
has "sat_lut_rounding: switched off" "the one that is not built in is switched off"

# a name this script does not know, and an undeclared module's status line
reset; full $R/storage/.config/dovi.ko fixed 'hlg_ootf, other_fix'; devs ""
run scan
has "correction other_fix: built in" "an unknown declared name is reported, not refused"
run status
has "^dovi_built_in=hlg_ootf,other_fix$" "status lists it"
has "tone_lut_rounding: CreateToneCurve: expected" "an undeclared correction is still looked for"
reset; full $R/storage/.config/dovi.ko; devs ""
run scan; run status
has "^dovi_built_in=$" "a module that declares nothing has none built in"

echo
[ $FAILS = 0 ] && echo "all $N ok" || echo "$FAILS of $N FAILED"
exit $([ $FAILS = 0 ] && echo 0 || echo 1)
