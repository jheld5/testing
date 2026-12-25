#!/usr/bin/env bash
set -euo pipefail

kernel_root=$(pwd -P)
module_root="$(dirname "$kernel_root")/virtual-device"
goldfish_dir="$kernel_root/drivers/platform/goldfish"

[[ -f "$kernel_root/Makefile" && -d "$kernel_root/fs/proc" ]] || {
    printf 'Run this script from the kernel source root.\n' >&2
    exit 2
}

# Keep the patched source tree from adding a dirty suffix to uname -r.
touch "$kernel_root/.scmversion"

python3 - "$kernel_root/scripts/mkcompile_h" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
replacement = '#define LINUX_COMPILER\t\t"Android (14043575, +pgo, +bolt, +lto, +mlgo, based on r536225) clang version 19.0.1 (https://android.googlesource.com/toolchain/llvm-project 422e258b7bc5b7c083127988071170a835761389), LLD 19.0.1"'
pattern = re.compile(r"^#define LINUX_COMPILER\s+.*$", re.M)
if replacement not in source:
    source, count = pattern.subn(lambda _: replacement, source)
    if count != 1:
        raise SystemExit(f"Expected one compiler version definition, found {count}")
path.write_text(source)
PY

python3 - "$kernel_root" <<'PY'
from pathlib import Path
import sys

kernel_root = Path(sys.argv[1])
candidates = [
    kernel_root / "init/version-timestamp.c",
    kernel_root / "init/version.c",
]
sources = {}
for path in candidates:
    if path.is_file():
        source = path.read_bytes().decode("utf-8")
        if "linux_proc_banner" in source or "LINUX_COMPILE_HOST" in source:
            sources[path] = source

if any('"#" LINUX_COMPILE_HOST' in source for source in sources.values()):
    raise SystemExit(0)

replacements = (
    ('"@" LINUX_COMPILE_HOST', '"#" LINUX_COMPILE_HOST'),
    ("(%s@%s)", "(%s#%s)"),
)
match_count = sum(
    source.count(old)
    for source in sources.values()
    for old, _ in replacements
)
if match_count != 1:
    raise SystemExit(f"Expected one compile host separator, found {match_count}")

for path, source in sources.items():
    updated = source
    for old, new in replacements:
        updated = updated.replace(old, new)
    if updated != source:
        path.write_bytes(updated.encode("utf-8"))
PY

python3 - "$kernel_root/arch/arm64/kernel/cpuinfo.c" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
new = 'seq_puts(m, "BogoMIPS\\t: 49.15\\n");'
if new not in source:
    source, count = re.subn(
        r'seq_printf\(m, "BogoMIPS\\t: %lu\.%02lu\\n",\s*loops_per_jiffy / \(500000UL/HZ\),\s*loops_per_jiffy / \(5000UL/HZ\) % 100\);',
        lambda _: new, source)
    if count != 1:
        raise SystemExit(f"Expected one BogoMIPS format call, found {count}")
if "#include <linux/armer_vfs_rules.h>" not in source:
    source, count = re.subn(r"(#include <linux/[^>]+>\n)", r"\1#include <linux/armer_vfs_rules.h>\n", source, count=1)
    if count != 1:
        raise SystemExit("Could not add armer_vfs_rules.h include to cpuinfo.c")
per_cpu_c_show = 'int cpu = m->index;' in source
if per_cpu_c_show:
    insert = (
        'trace_android_rvh_cpuinfo_c_show(m);\n'
        '\tif (cpu == cpumask_last(cpu_online_mask))\n'
        '\t\tseq_printf(m, "Hardware\\t: %s\\n", armer_soc_model_name());'
    )
else:
    insert = 'trace_android_rvh_cpuinfo_c_show(m);\n\tseq_printf(m, "Hardware\\t: %s\\n", armer_soc_model_name());'
old_uncond = 'trace_android_rvh_cpuinfo_c_show(m);\n\tseq_printf(m, "Hardware\\t: %s\\n", armer_soc_model_name());'
legacy_insert = 'trace_android_rvh_cpuinfo_c_show(m);\n\tseq_puts(m, "Hardware\\t: Tensor G4\\n");'
if insert not in source:
    if old_uncond in source:
        source = source.replace(old_uncond, insert, 1)
    elif legacy_insert in source:
        source = source.replace(legacy_insert, insert, 1)
    else:
        anchor = 'trace_android_rvh_cpuinfo_c_show(m);'
        if source.count(anchor) != 1:
            raise SystemExit(f"Expected one cpuinfo trace hook, found {source.count(anchor)}")
        source = source.replace(anchor, insert, 1)
path.write_text(source)
PY

python3 - "$kernel_root/security/selinux/ss/policydb.c" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
if "POLICYDB_CONFIG_ANDROID_NETLINK_ROUTE" not in source and "android_netlink_route" not in source:
    raise SystemExit(0)
replacement = "\tp->android_netlink_route = 1;\n\tp->android_netlink_getneigh = 1;"
if replacement not in source:
    pattern = re.compile(r"\tif \(\(le32_to_cpu\(buf\[1\]\) & POLICYDB_CONFIG_ANDROID_NETLINK_ROUTE\)\) \{\n\t\tp->android_netlink_route = 1;\n\t\}\n\n\tif \(\(le32_to_cpu\(buf\[1\]\) & POLICYDB_CONFIG_ANDROID_NETLINK_GETNEIGH\)\) \{\n\t\tp->android_netlink_getneigh = 1;\n\t\}")
    source, count = pattern.subn(lambda _: replacement, source)
    if count != 1:
        raise SystemExit(f"Expected one pair of netlink policy blocks, found {count}")
path.write_text(source)
PY

setlocalversion="$kernel_root/scripts/setlocalversion"
if [[ -f "$setlocalversion" ]]; then
    python3 - "$setlocalversion" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
# The '+' emitted here marks a dirty git tree. Keep the surrounding check,
# but make its output empty for reproducible kernel release strings.
source = re.sub(
    r"printf\s+(['\"])%s\1\s+(['\"])\+\2",
    ":",
    source,
)
path.write_text(source)
PY
fi

virt_wifi="$kernel_root/drivers/net/wireless/virtual/virt_wifi.c"
if [[ ! -f "$virt_wifi" ]]; then
    virt_wifi="$kernel_root/drivers/net/wireless/virt_wifi.c"
fi
if [[ ! -f "$virt_wifi" ]]; then
    printf 'Could not find virt_wifi.c under drivers/net/wireless/virtual/ or drivers/net/wireless/.\n' >&2
    exit 2
fi
python3 - "$virt_wifi" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
# Preserve the rtnetlink type so users can continue creating type virt_wifi.
kind_pattern = re.compile(r"(\.kind\s*=\s*)\"virt_wifi\"")
source = kind_pattern.sub(r'\1"__ARMER_VIRT_WIFI_KIND__"', source)
source = source.replace('"virt_wifi"', '"gs_wlan"')
source = source.replace('"__ARMER_VIRT_WIFI_KIND__"', '"virt_wifi"')
path.write_text(source)
PY

mkdir -p "$goldfish_dir"
source_dir="$module_root/goldfish_drivers"
touch "$goldfish_dir/Kconfig" "$goldfish_dir/Makefile"

# Copy every driver source/header without replacing kernel-side files.
if [[ -d "$source_dir" ]]; then
    while IFS= read -r -d '' source_file; do
        target_file="$goldfish_dir/$(basename "$source_file")"
        [[ -e "$target_file" ]] || cp -a "$source_file" "$target_file"
    done < <(find "$source_dir" -type f \( -name '*.c' -o -name '*.h' \) -print0)
fi

printf '/* built-in driver configuration */\n' > "$goldfish_dir/defconfig_test.h"

# Copy all uapi headers while preserving their relative paths.
if [[ -d "$module_root/uapi" ]]; then
    while IFS= read -r -d '' source_file; do
        relative_path="${source_file#"$module_root/uapi/"}"
        target_file="$goldfish_dir/uapi/$relative_path"
        mkdir -p "$(dirname "$target_file")"
        [[ -e "$target_file" ]] || cp -a "$source_file" "$target_file"
    done < <(find "$module_root/uapi" -type f -name '*.h' -print0)
fi

python3 - "$kernel_root" "$source_dir/Kconfig" "$goldfish_dir/Kconfig" <<'PY'
from pathlib import Path
import re
import sys

kernel_root, source_name, target_name = map(Path, sys.argv[1:])
symbols = ("GOLDFISH_PIPE", "GOLDFISH_ADDRESS_SPACE", "GOLDFISH_SYNC")
target_text = target_name.read_text()
source_path = Path(source_name)
source_text = source_path.read_text() if source_path.is_file() else ""
source_blocks = {}
lines = source_text.splitlines(keepends=True)
for i, line in enumerate(lines):
    match = re.match(r"^config\s+(\w+)\s*$", line)
    if not match:
        continue
    j = i + 1
    while j < len(lines) and (not lines[j].strip() or lines[j][0].isspace()):
        j += 1
    source_blocks[match.group(1)] = "".join(lines[i:j]).rstrip() + "\n"

for symbol in symbols:
    defined = any(re.search(rf"^\s*config\s+{symbol}\b", p.read_text(errors="replace"), re.M)
                  for p in (kernel_root / "drivers").rglob("Kconfig*") if p.is_file())
    if defined or re.search(rf"^\s*config\s+{symbol}\b", target_text, re.M):
        continue
    driver = symbol.removeprefix("GOLDFISH_").lower()
    block = source_blocks.get(symbol, f'config {symbol}\n\tbool "goldfish {driver} driver"\n\tdepends on GOLDFISH\n')
    target_text = target_text.rstrip() + "\n\n" + block.rstrip() + "\n"
target_name.write_text(target_text)
PY

if [[ -f "$source_dir/Makefile" ]]; then
    python3 - "$source_dir/Makefile" "$goldfish_dir/Makefile" <<'PY'
from pathlib import Path
import re
import sys

source, target = map(Path, sys.argv[1:])
text = target.read_text()
for line in source.read_text().splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith("#") or stripped.startswith("ccflags-y"):
        continue
    if re.match(r"^(?:goldfish_pipe|goldfish_address_space|goldfish_sync)-(?:y|objs)\s*[:+?]?=", stripped):
        selected = line
    elif re.match(r"^obj-[^\s]+\s*[:+?]?=", stripped) and re.search(r"\b(?:goldfish_pipe|goldfish_address_space|goldfish_sync)(?:\.o)?\b", stripped):
        object_name = re.search(r"\b(goldfish_pipe|goldfish_address_space|goldfish_sync)(?:\.o)?\b", stripped).group(1)
        symbol = {
            "goldfish_pipe": "GOLDFISH_PIPE",
            "goldfish_address_space": "GOLDFISH_ADDRESS_SPACE",
            "goldfish_sync": "GOLDFISH_SYNC",
        }[object_name]
        selected = re.sub(r"^obj-m(?=\s*[:+?]?=)", lambda _: rf"obj-$(CONFIG_{symbol})", line)
    else:
        continue
    if selected not in text.splitlines():
        text = text.rstrip() + "\n" + selected + "\n"
include_flags = "ccflags-y += -I$(src) -I$(src)/uapi"
text = "\n".join(line for line in text.splitlines() if not line.strip().startswith("ccflags-y"))
text = text.rstrip() + "\n" + include_flags + "\n"
target.write_text(text)
PY

else
    for driver in goldfish_pipe goldfish_address_space goldfish_sync; do
        case "$driver" in
            goldfish_pipe) symbol=GOLDFISH_PIPE ;;
            goldfish_address_space) symbol=GOLDFISH_ADDRESS_SPACE ;;
            goldfish_sync) symbol=GOLDFISH_SYNC ;;
        esac
        make_entry="obj-\$(CONFIG_${symbol}) += ${driver}.o"
        grep -Fqx -- "$make_entry" "$goldfish_dir/Makefile" || printf '%s\n' "$make_entry" >> "$goldfish_dir/Makefile"
    done
    include_flags='ccflags-y += -I$(src) -I$(src)/uapi'
    grep -Fqx -- "$include_flags" "$goldfish_dir/Makefile" || printf '%s\n' "$include_flags" >> "$goldfish_dir/Makefile"
fi

python3 - "$kernel_root/fs/namei.c" "$kernel_root/fs/readdir.c" <<'PY'
from pathlib import Path
import re
import sys

namei_path, readdir_path = map(Path, sys.argv[1:])
LEGACY_BOARD = bytes.fromhex("72616e636875").decode()

def ensure_linux_includes(path, source, headers):
    for header in headers:
        include = f"#include <linux/{header}>\n"
        pattern = re.compile(rf"^#include\s+<linux/{re.escape(header)}>\s*$", re.M)
        if not pattern.search(source):
            source, count = re.subn(
                r"(#include <linux/[^>]+>\n)",
                lambda match: match.group(1) + include,
                source,
                count=1,
            )
            if count != 1:
                raise SystemExit(f"Could not add {header} include to {path}")
    return source

namei = ensure_linux_includes(namei_path, namei_path.read_text(), ("cred.h", "uidgid.h", "string.h", "err.h", "armer_vfs_rules.h"))
namei_helper = r'''static inline bool armer_mask_has(u64 lo, u64 hi, u64 rlo, u64 rhi)
{
	return (lo & rlo) == rlo && (hi & rhi) == rhi;
}

static inline void armer_path_ascii_mask(const char *s, size_t len, u64 *lo, u64 *hi)
{
	size_t i;

	*lo = 0;
	*hi = 0;
	for (i = 0; i < len; i++) {
		unsigned char c = (unsigned char)s[i];

		if (c < 64)
			*lo |= 1ULL << c;
		else if (c < 128)
			*hi |= 1ULL << (c - 64);
	}
}

static bool armer_hide_path(const char *path)
{
	const char *base;
	size_t base_len;
	u64 lo, hi, req_lo, req_hi;

	if (!path || !*path || current_uid().val < 10000)
		return false;
	if ((path[0] == '/' || unlikely(READ_ONCE(armer_path_nonroot_or_substr))) && armer_vfs_match_path(path))
		return true;
	if (path[0] == '/') {
		switch (path[1]) {
		case 'v':
			if (!strncmp(path, "/vendor/", 8) &&
			    (!strcmp(path + 8, "bin/qemu-props") || !strcmp(path + 8, "bin/qemud") ||
			     !strncmp(path + 8, "etc/permissions/goldfish_", 25) ||
			     !strncmp(path + 8, "etc/config/emu_camera_", 22) ||
			     ((!strncmp(path + 8, "etc/init/", 9) || !strncmp(path + 8, "etc/vintf/manifest/", 19) || !strncmp(path + 8, "bin/", 4)) &&
			      (strstr(path + 8, "__LEGACY_BOARD__") || strstr(path + 8, "goldfish"))) ||
			     !strcmp(path + 8, "etc/fstab.__LEGACY_BOARD__") ||
			     !strcmp(path + 8, "etc/init/hw/init.__LEGACY_BOARD__.rc") ||
			     !strcmp(path + 8, "lib64/hw/android.hardware.sensors@2.1-impl.__LEGACY_BOARD__.so") ||
			     !strcmp(path + 8, "lib64/hw/mapper.__LEGACY_BOARD__.so") ||
			     (!strncmp(path + 8, "lib/modules/", 12) && (strstr(path + 8, "goldfish") || strstr(path + 8, "virtio") || strstr(path + 8, "hwsim"))) ||
			     (!strncmp(path + 8, "usr/idc/", 8) && (strstr(path + 8, "virtio") || strstr(path + 8, "Virtio") || strstr(path + 8, "QEMU"))) ||
			     !strncmp(path + 8, "lib64/libqemupipe", 17) ||
			     !strncmp(path + 8, "lib64/hw/android.hardware.audio", 31) ||
			     strstr(path + 8, "simulation-rcp")))
				return true;
			break;
		case 's':
			if (!strncmp(path, "/sys/", 5)) {
				if ((!strncmp(path + 5, "devices/platform/", 17) &&
				     (strstr(path + 5, ".pipe") || strstr(path + 5, "virtio") || strstr(path + 5, "goldfish"))) ||
				    !strncmp(path + 5, "bus/virtio", 10) || strstr(path + 5, "mac80211_hwsim") ||
				    strstr(path + 5, "armer,hide-rules") || strstr(path + 5, "armer,init-rc") ||
				    !strcmp(path + 5, "class/net/hwsim0") || !strcmp(path + 5, "class/net/eth0") ||
				    !strcmp(path + 5, "class/net/gretap0") || !strcmp(path + 5, "class/net/erspan0") ||
				    !strcmp(path + 5, "class/net/gre0") || !strcmp(path + 5, "class/net/sit0") ||
				    !strcmp(path + 5, "class/net/tunl0") || !strcmp(path + 5, "class/net/ip6tnl0") ||
				    !strcmp(path + 5, "class/net/ip6gre0") || !strcmp(path + 5, "class/net/ip_vti0") ||
				    !strcmp(path + 5, "class/net/ip6_vti0") ||
				    !strncmp(path + 5, "dev/block/254:", 14) ||
				    !strcmp(path + 5, "dev/char/10:196") ||
				    !strcmp(path + 5, "dev/char/10:241") || !strcmp(path + 5, "dev/char/10:260") ||
				    !strcmp(path + 5, "dev/char/10:261") || !strcmp(path + 5, "dev/char/204:64") ||
				    !strcmp(path + 5, "dev/char/236:1") ||
				    !strcmp(path + 5, "class/misc/vfio") || !strcmp(path + 5, "class/vfio-dev") ||
				    !strncmp(path + 5, "module/vfio", 11))
					return true;
			} else if (!strncmp(path, "/system/", 8) &&
				   (!strcmp(path + 8, "bin/qemu-props") || !strcmp(path + 8, "bin/qemud"))) {
				return true;
			}
			break;
		case 'd':
			if (!strncmp(path, "/dev/", 5) &&
			    ((!strncmp(path + 5, "pts/", 4) && path[9] >= '0' && path[9] <= '9') ||
			     !strncmp(path + 5, "goldfish_", 9) || !strncmp(path + 5, "vport", 5) ||
			     !strcmp(path + 5, "vfio") || !strncmp(path + 5, "vfio/", 5) ||
			     !strcmp(path + 5, ".armer_ovl") || !strncmp(path + 5, ".armer_ovl/", 11)))
				return true;
			break;
		case 'a':
			if (!strcmp(path, "/adb_keys") ||
			    (!strncmp(path, "/apex/", 6) && strstr(path + 6, "simulation-rcp")))
				return true;
			break;
		case 't':
			if (!strcmp(path, "/tmp"))
				return true;
			break;
		case 'p':
			if (!strcmp(path, "/proc/config.gz") ||
			    (!strncmp(path, "/proc/device-tree/", 18) &&
			     (strstr(path + 18, "armer,hide-rules") || strstr(path + 18, "armer,init-rc"))))
				return true;
			break;
		}
	}

	if (path[0] != '/') {
		const char *p = path;

		base = path;
		base_len = 0;
		while (*p) {
			if (*p == '/') {
				base = p + 1;
				base_len = 0;
			} else {
				base_len++;
				if (base == path && base_len > 80)
					return false;
			}
			p++;
		}
	} else {
		base = strrchr(path, '/');
		base = base ? base + 1 : path;
		base_len = strnlen(base, 81);
	}
	if (base_len < 3 || base_len > 80)
		return false;
	armer_path_ascii_mask(base, base_len, &lo, &hi);
	if (armer_vfs_match_dirent_mask(base, (int)base_len, lo, hi))
        return true;
	switch (base[0]) {
	case 'q':
		if (!strcmp(base, "qemu-props") || !strcmp(base, "qemud"))
			return true;
		break;
	case 'h':
		if (!strcmp(base, "hwsim0"))
			return true;
		break;
	case 'g':
		if (!strcmp(base, "goldfish_pipe") || !strcmp(base, "goldfish_pipe_dprctd") ||
		    !strcmp(base, "goldfish_sync") || !strcmp(base, "goldfish_address_space"))
			return true;
		break;
	case 'v':
		if (!strcmp(base, "vport0p1"))
			return true;
		break;
	case 'f':
		if (!strcmp(base, "fstab.__LEGACY_BOARD__"))
			return true;
		break;
	case 'i':
		if (!strcmp(base, "init.__LEGACY_BOARD__.rc"))
			return true;
		break;
	}
	armer_path_ascii_mask("QEMU", 4, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "QEMU"))
		return true;
	armer_path_ascii_mask("Virtio", 6, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "Virtio"))
		return true;
	armer_path_ascii_mask("qemupipe", 8, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "qemupipe"))
		return true;
	armer_path_ascii_mask("simulation-rcp", 14, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "simulation-rcp"))
		return true;
	armer_path_ascii_mask("mac80211_hwsim", 14, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "mac80211_hwsim"))
		return true;
	armer_path_ascii_mask("armer,hide-rules", 16, &req_lo, &req_hi);
	if (armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "armer,hide-rules"))
		return true;
	armer_path_ascii_mask("armer,init-rc", 13, &req_lo, &req_hi);
	return armer_mask_has(lo, hi, req_lo, req_hi) && strstr(base, "armer,init-rc");
}'''.replace("__LEGACY_BOARD__", LEGACY_BOARD)
if "static bool armer_hide_path(" not in namei:
    namei, count = re.subn(
        r"(?=int filename_lookup\(int dfd, struct filename \*name, unsigned flags,)",
        lambda _: namei_helper + "\n\n",
        namei,
        count=1,
    )
    if count != 1:
        raise SystemExit("Could not locate Linux 6.12 filename_lookup in fs/namei.c")
lookup_pattern = re.compile(
    r"(int filename_lookup\(int dfd, struct filename \*name, unsigned flags,\n"
    r"\s*struct path \*path, (?:const )?struct path \*root\)\n\{\n"
    r"\s*int retval;\n\s*struct nameidata nd;\n)"
)
namei = namei.replace(
    "if (name && name->name && armer_hide_path(name->name))",
    "if (!IS_ERR_OR_NULL(name) && name->name && armer_hide_path(name->name))",
    1,
)
if ("if (!IS_ERR_OR_NULL(name) && name->name && armer_hide_path(name->name))" not in namei and
        'armer_trace_path("stat"' not in namei):
    namei, count = lookup_pattern.subn(
        lambda match: match.group(1) +
        "\tif (!IS_ERR_OR_NULL(name) && name->name && armer_hide_path(name->name))\n"
        "\t\treturn -ENOENT;\n",
        namei,
        count=1,
    )
    if count != 1:
        raise SystemExit("Could not insert path filter after filename_lookup declarations")
lookup_trace = '''\tif (!IS_ERR_OR_NULL(name) && name->name) {
\t\tbool armer_hidden = armer_hide_path(name->name);

\t\tif (armer_trace_enabled())\n\t\t\tarmer_trace_path("stat", dfd, name->name, armer_hidden);
\t\tif (armer_hidden)
\t\t\treturn -ENOENT;
\t}'''
lookup_old = "\tif (!IS_ERR_OR_NULL(name) && name->name && armer_hide_path(name->name))\n\t\treturn -ENOENT;"
if lookup_trace not in namei and 'armer_trace_path("stat"' not in namei:
    if namei.count(lookup_old) != 1:
        raise SystemExit("Could not locate filename_lookup path filter")
    namei = namei.replace(lookup_old, lookup_trace, 1)
namei_path.write_text(namei)

readdir = ensure_linux_includes(readdir_path, readdir_path.read_text(), ("cred.h", "uidgid.h", "string.h", "armer_vfs_rules.h"))
dirent_helper = r'''static inline bool armer_dirent_mask_has(u64 lo, u64 hi, u64 rlo, u64 rhi)
{
	return (lo & rlo) == rlo && (hi & rhi) == rhi;
}

static inline void armer_dirent_ascii_mask(const char *s, size_t len, u64 *lo, u64 *hi)
{
	size_t i;

	*lo = 0;
	*hi = 0;
	for (i = 0; i < len; i++) {
		unsigned char c = (unsigned char)s[i];

		if (c < 64)
			*lo |= 1ULL << c;
		else if (c < 128)
			*hi |= 1ULL << (c - 64);
	}
}

static bool armer_hide_dirent(const char *name, int namlen)
{
	u64 lo, hi, req_lo, req_hi;

	if (!name || namlen <= 0 || current_uid().val < 10000)
		return false;
	if (namlen > 80)
		return false;
	armer_dirent_ascii_mask(name, namlen, &lo, &hi);
	if (armer_vfs_match_dirent_mask(name, namlen, lo, hi))
		return true;
	if (armer_vfs_match_readdir_only(name, namlen))
		return true;

    switch (name[0]) {
    case '.':
        if (namlen == 10 && !memcmp(name, ".armer_ovl", 10))
            return true;
        break;
    case 'c':
        if (namlen == 9 && !memcmp(name, "config.gz", 9))
            return true;
        break;
    case '1':
        if ((namlen == 6 && !memcmp(name, "10:196", 6)) ||
            (namlen == 6 && !memcmp(name, "10:241", 6)) ||
            (namlen == 6 && !memcmp(name, "10:260", 6)) ||
            (namlen == 6 && !memcmp(name, "10:261", 6)))
            return true;
        break;
    case '2':
        if ((namlen == 6 && !memcmp(name, "204:64", 6)) ||
            (namlen == 5 && !memcmp(name, "236:1", 5)) ||
            (namlen >= 5 && !memcmp(name, "254:", 4)))
            return true;
        break;
    case 'q':
        if ((namlen == 10 && !memcmp(name, "qemu-props", 10)) ||
            (namlen == 5 && !memcmp(name, "qemud", 5)))
            return true;
        break;
    case 'a':
        if (namlen == 8 && !memcmp(name, "adb_keys", 8))
            return true;
        break;
    case 'h':
        if (namlen == 6 && !memcmp(name, "hwsim0", 6))
            return true;
        break;
    case '9':
        if (namlen == 12 && !memcmp(name, "9020000.pipe", 12))
            return true;
        break;
    case 'g':
        if ((namlen == 7 && !memcmp(name, "gretap0", 7)) ||
            (namlen == 4 && !memcmp(name, "gre0", 4)))
            return true;
        break;
    case 'e':
        if ((namlen == 7 && !memcmp(name, "erspan0", 7)) ||
            (namlen == 4 && !memcmp(name, "eth0", 4)))
            return true;
        break;
    case 's':
        if (namlen == 4 && !memcmp(name, "sit0", 4))
            return true;
        break;
    case 't':
        if (namlen == 5 && !memcmp(name, "tunl0", 5))
            return true;
        break;
    case 'i':
        if ((namlen == 7 && !memcmp(name, "ip6tnl0", 7)) ||
            (namlen == 7 && !memcmp(name, "ip6gre0", 7)) ||
            (namlen == 7 && !memcmp(name, "ip_vti0", 7)) ||
            (namlen == 8 && !memcmp(name, "ip6_vti0", 8)))
            return true;
        break;
    case 'v':
        if ((namlen == 4 && !memcmp(name, "vfio", 4)) ||
            (namlen == 8 && !memcmp(name, "vfio-dev", 8)) ||
            (namlen == 16 && !memcmp(name, "vfio_iommu_type1", 16)) ||
            (namlen == 13 && !memcmp(name, "vfio_platform", 13)) ||
            (namlen == 18 && !memcmp(name, "vfio_platform_base", 18)))
            return true;
        break;
    }

    armer_dirent_ascii_mask("armer,hide-rules", 16, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "armer,hide-rules", namlen))
        return true;
    armer_dirent_ascii_mask("armer,init-rc", 13, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "armer,init-rc", namlen))
        return true;
    armer_dirent_ascii_mask("mac80211_hwsim", 14, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "mac80211_hwsim", namlen))
        return true;
    armer_dirent_ascii_mask("QEMU", 4, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "QEMU", namlen))
        return true;
    armer_dirent_ascii_mask("Virtio", 6, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "Virtio", namlen))
        return true;
    armer_dirent_ascii_mask("qemupipe", 8, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "qemupipe", namlen))
        return true;
    armer_dirent_ascii_mask("simulation-rcp", 14, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "simulation-rcp", namlen))
        return true;
    armer_dirent_ascii_mask("__LEGACY_BOARD__", 6, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "__LEGACY_BOARD__", namlen))
        return true;
    armer_dirent_ascii_mask("goldfish", 8, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "goldfish", namlen))
        return true;
    armer_dirent_ascii_mask("virtio", 6, &req_lo, &req_hi);
    if (armer_dirent_mask_has(lo, hi, req_lo, req_hi) && strnstr(name, "virtio", namlen))
        return true;

    return (namlen >= 11 && !strncmp(name, "emu_camera_", 11)) ||
           (namlen >= 6 && !strncmp(name, "vport0", 6));
}'''.replace("__LEGACY_BOARD__", LEGACY_BOARD)
if "static bool armer_hide_dirent(" not in readdir:
    readdir, count = re.subn(
        r"(?=static bool filldir64\(struct dir_context \*ctx, const char \*name, int namlen,)",
        lambda _: dirent_helper + "\n\n",
        readdir,
        count=1,
    )
    if count != 1:
        raise SystemExit("Could not locate filldir64 in fs/readdir.c")
filldir_pattern = re.compile(
    r"(static bool filldir64\(struct dir_context \*ctx, const char \*name, int namlen,\n"
    r"\s*loff_t offset, u64 ino, unsigned int d_type\)\n\{\n"
    r"\s*struct linux_dirent64 __user \*dirent, \*prev;\n"
    r"\s*struct getdents_callback64 \*buf =\n"
    r"\s*container_of\(ctx, struct getdents_callback64, ctx\);\n"
    r"\s*int reclen = ALIGN\(offsetof\(struct linux_dirent64, d_name\) \+ namlen \+ 1,\n"
    r"\s*sizeof\(u64\)\);\n"
    r"\s*int prev_reclen;\n)"
)
if "if (armer_hide_dirent(name, namlen))" not in readdir:
    readdir, count = filldir_pattern.subn(
        lambda match: match.group(1) +
        "\tif (armer_hide_dirent(name, namlen))\n"
        "\t\treturn true;\n",
        readdir,
        count=1,
    )
    if count != 1:
        raise SystemExit("Could not insert dirent filter after filldir64 declarations")
readdir = readdir.replace(
    "if (armer_hide_dirent(name, namlen))\n\t\treturn true;",
    "if (armer_hide_dirent(name, namlen)) {\n\t\tif (armer_trace_enabled())\n\t\t\tarmer_trace_dirent(name, namlen);\n\t\treturn true;\n\t}",
    1,
)
readdir_path.write_text(readdir)
PY

python3 - "$kernel_root/fs/namei.c" "$kernel_root/drivers/char/misc.c" "$kernel_root/fs/filesystems.c" <<'PY'
from pathlib import Path
import re
import sys

namei_path, misc_path, filesystems_path = map(Path, sys.argv[1:])

def ensure_linux_includes(path, source):
    for header in ("cred.h", "uidgid.h", "string.h"):
        include = f"#include <linux/{header}>\n"
        pattern = re.compile(rf"^#include\s+<linux/{re.escape(header)}>\s*$", re.M)
        if not pattern.search(source):
            source, count = re.subn(
                r"(#include <linux/[^>]+>\n)",
                lambda match: match.group(1) + include,
                source,
                count=1,
            )
            if count != 1:
                raise SystemExit(f"Could not add {header} include to {path}")
    return source

misc = ensure_linux_includes(misc_path, misc_path.read_text())
misc_func = re.search(
    r"misc_seq_show\s*\(\s*struct\s+seq_file\s*\*\s*seq\s*,\s*void\s*\*\s*v\s*\)\s*\{",
    misc,
)
if not misc_func:
    raise SystemExit("Could not locate Linux 6.12 misc_seq_show in drivers/char/misc.c")
misc_body = misc_func.end()
misc_anchor = re.search(
    r"\s*const\s+struct\s+miscdevice\s*\*\s*p\s*=\s*list_entry\s*\(\s*v\s*,\s*struct\s+miscdevice\s*,\s*list\s*\)\s*;",
    misc[misc_body:],
)
if not misc_anchor:
    raise SystemExit("Could not locate misc_seq_show device declaration")
misc_insert_at = misc_body + misc_anchor.end()
misc_filter = '\n\tif (current_uid().val >= 10000 && p->name &&\n\t    (strstr(p->name, "goldfish") || strstr(p->name, "vport") || strstr(p->name, "vsock") || !strcmp(p->name, "vfio")))\n\t\treturn 0;'
if '!strcmp(p->name, "vfio")' not in misc:
    prev_misc_filter = '\n\tif (current_uid().val >= 10000 && p->name &&\n\t    (strstr(p->name, "goldfish") || strstr(p->name, "vport") || strstr(p->name, "vsock")))\n\t\treturn 0;'
    legacy_misc_filter = '\n\tif (current_uid().val >= 10000 && p->name &&\n\t    (strstr(p->name, "goldfish") || strstr(p->name, "vport")))\n\t\treturn 0;'
    if prev_misc_filter in misc:
        misc = misc.replace(prev_misc_filter, misc_filter, 1)
    elif legacy_misc_filter in misc:
        misc = misc.replace(legacy_misc_filter, misc_filter, 1)
    else:
        misc = misc[:misc_insert_at] + misc_filter + misc[misc_insert_at:]
misc_path.write_text(misc)

filesystems = ensure_linux_includes(filesystems_path, filesystems_path.read_text())
filesystems_func = re.search(
    r"filesystems_proc_show\s*\(\s*struct\s+seq_file\s*\*\s*m\s*,\s*void\s*\*\s*v\s*\)\s*\{",
    filesystems,
)
if not filesystems_func:
    raise SystemExit("Could not locate filesystems_proc_show in fs/filesystems.c")
if 'current_uid().val >= 10000 && tmp->name && !strcmp(tmp->name, "virtiofs")' not in filesystems:
    loop = re.search(r"while\s*\(\s*tmp\s*\)\s*\{", filesystems[filesystems_func.end():])
    if not loop:
        raise SystemExit("Could not locate filesystems_proc_show tmp loop")
    loop_end = filesystems_func.end() + loop.end()
    seq_call = re.search(r"\bseq_printf\s*\(", filesystems[loop_end:])
    loop_close = re.search(r"\n\s*}\s*", filesystems[loop_end:])
    if not seq_call or (loop_close and loop_close.start() < seq_call.start()):
        raise SystemExit("Could not locate seq_printf inside filesystems_proc_show tmp loop")
    insert_at = loop_end + seq_call.start()
    filesystems = (filesystems[:insert_at] +
        'if (current_uid().val >= 10000 && tmp->name && !strcmp(tmp->name, "virtiofs")) {\n'
        '\t\ttmp = tmp->next;\n\t\tcontinue;\n\t}\n\t\t' + filesystems[insert_at:])
filesystems_path.write_text(filesystems)

namei = namei_path.read_text()
readlink_re = re.compile(
    r"readlink_copy\s*\(\s*char\s+__user\s*\*\s*buffer\s*,\s*int\s+buflen\s*,\s*const\s+char\s*\*\s*link(?P<linklen>\s*,\s*int\s+linklen)?\s*\)\s*\{"
)
readlink = readlink_re.search(namei)
if not readlink:
    raise SystemExit("Could not locate readlink_copy in fs/namei.c")
has_linklen = bool(readlink.group("linklen"))
readlink_body = readlink.end()
readlink_filter = ('\n\tif (current_uid().val >= 10000 && link && strstr(link, "mac80211_hwsim"))\n'
    '\t\tlink = "../../devices/platform/14520000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/net/wlan0";\n'
    '\telse if (current_uid().val >= 10000 && link && strstr(link, "hwsim0"))\n'
    '\t\tlink = "../../../0001:01:00.0";')
readlink_legacy_filter = ('\n\tif (current_uid().val >= 10000 && link && strstr(link, "mac80211_hwsim"))\n'
    '\t\tlink = "../../devices/platform/14520000.pcie/pci0001:00/0001:00:00.0/0001:01:00.0/net/wlan0";')
if readlink_filter not in namei:
    if readlink_legacy_filter in namei:
        namei = namei.replace(readlink_legacy_filter, readlink_filter, 1)
    elif has_linklen:
        copylen_anchor = "\n\tcopylen = linklen;"
        copylen_pos = namei.find(copylen_anchor, readlink_body)
        if copylen_pos < 0:
            raise SystemExit("Could not locate readlink_copy copylen anchor in fs/namei.c")
        namei = namei[:copylen_pos] + readlink_filter + namei[copylen_pos:]
    else:
        readlink_anchor = re.search(r"\n\tif \(IS_ERR\(link\)\)\n\s*goto out;\n\n\tlen = strlen\(link\);", namei[readlink_body:])
        if not readlink_anchor:
            raise SystemExit("Could not locate readlink_copy error check and strlen in fs/namei.c")
        anchor_start = readlink_body + readlink_anchor.start()
        strlen_start = namei.index("\n\tlen = strlen(link);", anchor_start)
        namei = namei[:strlen_start] + readlink_filter + namei[strlen_start:]
readlink = readlink_re.search(namei)
if not readlink:
    raise SystemExit("Could not locate readlink_copy for trace hook")
orig_decl = "\n\tconst char *orig_link = link;"
if "const char *orig_link" not in namei[readlink.end():readlink.end() + 160]:
    namei = namei[:readlink.end()] + orig_decl + namei[readlink.end():]
len_anchor = "\n\tcopylen = linklen;" if has_linklen else "\n\tlen = strlen(link);"
len_pos = namei.index(len_anchor, readlink.end())
depth = 1
readlink_close = None
for pos in range(readlink.end(), len(namei)):
    if namei[pos] == "{":
        depth += 1
    elif namei[pos] == "}":
        depth -= 1
        if depth == 0:
            readlink_close = pos
            break
if readlink_close is None or len_pos >= readlink_close:
    raise SystemExit("Could not locate readlink_copy length anchor before its closing brace")
if "armer_trace_readlink(" not in namei[readlink.end():len_pos]:
    hook = "\n\tif (armer_trace_enabled())\n\t\tarmer_trace_readlink(orig_link, link != orig_link);"
    if has_linklen:
        hook += "\n\tif (link != orig_link)\n\t\tlinklen = strlen(link);"
    namei = namei[:len_pos] + hook + namei[len_pos:]
filp_anchor = re.compile(
    r"(struct file \*do_filp_open\(int dfd, struct filename \*pathname,\n"
    r"\s*const struct open_flags \*op\)\n\{\n"
    r"\s*struct nameidata nd;\n"
    r"\s*int flags = op->lookup_flags;\n"
    r"\s*struct file \*filp;\n)"
)
filp_guard = "\tif (!IS_ERR_OR_NULL(pathname) && pathname->name && armer_hide_path(pathname->name))\n\t\treturn ERR_PTR(-ENOENT);\n"
if filp_guard not in namei and 'armer_trace_path("open"' not in namei:
    namei, count = filp_anchor.subn(lambda match: match.group(1) + filp_guard, namei, count=1)
    if count != 1:
        raise SystemExit("Could not locate Linux 6.12 do_filp_open declarations")
filp_trace = '''\tif (!IS_ERR_OR_NULL(pathname) && pathname->name) {
\t\tbool armer_hidden = armer_hide_path(pathname->name);

\t\tif (armer_trace_enabled())\n\t\t\tarmer_trace_path("open", dfd, pathname->name, armer_hidden);
\t\tif (armer_hidden)
\t\t\treturn ERR_PTR(-ENOENT);
\t}
'''
if filp_trace not in namei and 'armer_trace_path("open"' not in namei:
    namei = namei.replace(filp_guard, filp_trace, 1)
namei_path.write_text(namei)
PY

python3 - "$kernel_root" <<'PY'
from pathlib import Path
import re
import sys

kernel_root = Path(sys.argv[1])
header_path = kernel_root / "include/linux/armer_vfs_rules.h"
source_path = kernel_root / "kernel/armer_vfs_rules.c"
makefile_path = kernel_root / "kernel/Makefile"

header = r'''#ifndef _LINUX_ARMER_VFS_RULES_H
#define _LINUX_ARMER_VFS_RULES_H

#include <linux/types.h>
#include <linux/atomic.h>
#include <linux/compiler.h>

#define PR_ARMER_VFS_RULE 0x41524d01
#define PR_ARMER_TRACE 0x41524d02

#define ARMER_RULE_STR 192

#define ARMER_TRACE_SET_UID 1
#define ARMER_TRACE_GET_UID 2
#define ARMER_TRACE_CLEAR 3
#define ARMER_TRACE_READ 4

struct filename;
struct sockaddr;

extern unsigned int armer_path_nonroot_or_substr;
extern unsigned int armer_redir_rule_count;
bool armer_vfs_match_path(const char *path);
bool armer_vfs_match_dirent(const char *name, int namlen);
bool armer_vfs_match_dirent_mask(const char *name, int namlen, u64 lo, u64 hi);
bool armer_vfs_match_readdir_only(const char *name, int namlen);
struct filename *armer_vfs_redirect_filename(const char *path);
bool armer_vfs_unredirect_link(const char *link, char *out, size_t out_sz);
extern atomic_t armer_trace_uid;
static inline bool armer_trace_enabled(void)
{
	return unlikely(atomic_read(&armer_trace_uid) > 0);
}
bool armer_vfs_rewrite_link(const char *link, char *out, size_t out_sz);
bool armer_vfs_rewrite_map(const char *path, char *out, size_t out_sz);
long armer_vfs_prctl(unsigned long arg2, unsigned long arg3);
long armer_trace_prctl(unsigned long arg2, unsigned long arg3, unsigned long arg4);
void armer_trace_path(const char *op, int dfd, const char *path, bool hidden);
void armer_trace_readlink(const char *target, bool spoofed);
void armer_trace_dirent(const char *name, int namlen);
void armer_trace_prctl_call(int option, unsigned long arg2);
void armer_trace_netlink(const char *ifname, bool hidden);
void armer_trace_simple(const char *op);
void armer_trace_kv(const char *op, const char *key, const char *val);
void armer_trace_statfs(unsigned long magic, const char *path);
void armer_trace_ioctl(unsigned int fd, unsigned int cmd);
void armer_trace_connect(const struct sockaddr *sa, int addrlen);
void armer_trace_exec(const char *path, const char *args);
void armer_trace_binder(u32 code, const void __user *ubuf, size_t data_size);
void armer_trace_mrs(u32 sysreg, u64 val);
const char *armer_soc_model_name(void);

#endif
'''
implementation = r'''#include <linux/armer_vfs_rules.h>

#include <linux/atomic.h>
#include <linux/cred.h>
#include <linux/errno.h>
#include <linux/fs.h>
#include <linux/in.h>
#include <linux/in6.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/limits.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/rcupdate.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/socket.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/uaccess.h>
#include <linux/uidgid.h>
#include <linux/un.h>

#define ARMER_MAX_RULES 1024

enum { ARMER_RULE_PATH = 1, ARMER_RULE_PREFIX = 2, ARMER_RULE_SUBSTR = 3, ARMER_RULE_DIRENT = 4, ARMER_RULE_DIRENT_SUBSTR = 5, ARMER_RULE_READLINK = 6, ARMER_RULE_MAP = 7, ARMER_RULE_REDIRECT = 8, ARMER_RULE_REDIRECT_PREFIX = 9, ARMER_RULE_READDIR_ONLY = 10 };

struct armer_vfs_rule {
	u8 kind;
	u16 a_len;
	u16 b_len;
	u64 req_lo;
	u64 req_hi;
	char a[ARMER_RULE_STR];
	char b[ARMER_RULE_STR];
};

static struct armer_vfs_rule armer_rules[ARMER_MAX_RULES];
static unsigned int armer_rule_count;
static u16 armer_path_idx[ARMER_MAX_RULES];
static unsigned int armer_path_idx_count;
static u64 armer_path_c1_mask[4];
static unsigned int armer_path_nonroot_count;
unsigned int armer_path_nonroot_or_substr;
static u16 armer_substr_idx[ARMER_MAX_RULES];
static unsigned int armer_substr_idx_count;
static u16 armer_dirent_idx[ARMER_MAX_RULES];
static unsigned int armer_dirent_idx_count;
static u64 armer_dirent_len_mask;
static unsigned int armer_dirent_long_count;
static u64 armer_dirent_c0_mask[4];
static u16 armer_dirent_substr_idx[ARMER_MAX_RULES];
static unsigned int armer_dirent_substr_idx_count;
static u16 armer_readdir_only_idx[ARMER_MAX_RULES];
static unsigned int armer_readdir_only_idx_count;
static u64 armer_readdir_only_len_mask;
static unsigned int armer_readdir_only_long_count;
static u64 armer_readdir_only_c0_mask[4];
static u16 armer_redir_idx[ARMER_MAX_RULES];
static unsigned int armer_redir_idx_count;
static u64 armer_redir_c1_mask[4];
unsigned int armer_redir_rule_count;
static DEFINE_SPINLOCK(armer_rule_lock);
static DEFINE_MUTEX(armer_rule_update_lock);
atomic_t armer_trace_uid = ATOMIC_INIT(0);
static char armer_trace_ring[262144];
static size_t armer_trace_head;
static size_t armer_trace_tail;
static size_t armer_trace_len;
static u64 armer_trace_gen;
static u64 armer_trace_tail_seq;
static DEFINE_SPINLOCK(armer_trace_lock);
static DEFINE_MUTEX(armer_trace_read_lock);

static inline void armer_ascii_mask(const char *s, size_t len, u64 *lo, u64 *hi)
{
	u64 l = 0, h = 0;
	size_t i;

	for (i = 0; i < len; i++) {
		unsigned char c = (unsigned char)s[i];
		if (c < 64)
			l |= 1ULL << c;
		else if (c < 128)
			h |= 1ULL << (c - 64);
	}
	*lo = l;
	*hi = h;
}

static inline bool armer_trace_should_log(void)
{
	int target = atomic_read(&armer_trace_uid);

	return unlikely(target > 0 && (int)current_uid().val == target);
}

static void armer_trace_push(const char *line, size_t n)
{
	unsigned long flags;
	size_t i;

	spin_lock_irqsave(&armer_trace_lock, flags);
	if (!armer_trace_should_log()) {
		spin_unlock_irqrestore(&armer_trace_lock, flags);
		return;
	}
	for (i = 0; i < n; i++) {
		armer_trace_ring[armer_trace_head] = line[i];
		armer_trace_head = (armer_trace_head + 1) % sizeof(armer_trace_ring);
		if (armer_trace_len == sizeof(armer_trace_ring)) {
			armer_trace_tail = (armer_trace_tail + 1) % sizeof(armer_trace_ring);
			armer_trace_tail_seq++;
		} else {
			armer_trace_len++;
		}
	}
	spin_unlock_irqrestore(&armer_trace_lock, flags);
}

static void armer_trace_emit(char *line, size_t cap, int count)
{
	if (count < 0 || !cap)
		return;
	if ((size_t)count >= cap)
		count = (int)(cap - 1);
	line[count++] = '\n';
	armer_trace_push(line, (size_t)count);
}

void armer_trace_path(const char *op, int dfd, const char *path, bool hidden)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=%s dfd=%d res=%s path=%s",
			  current->pid, current->comm, op, dfd, hidden ? "HIDE" : "PASS", path ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_readlink(const char *target, bool spoofed)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=readlink res=%s target=%s",
			  current->pid, current->comm, spoofed ? "SPOOF" : "PASS", target ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_dirent(const char *name, int namlen)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=dirent res=HIDE name=%.*s",
			  current->pid, current->comm, max(namlen, 0), name ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_prctl_call(int option, unsigned long arg2)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=prctl opt=0x%x arg2=0x%lx",
			  current->pid, current->comm, option, arg2);
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_netlink(const char *ifname, bool hidden)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=netlink res=%s if=%s",
			  current->pid, current->comm, hidden ? "HIDE" : "PASS", ifname ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_simple(const char *op)
{
	char line[160];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=%s",
			  current->pid, current->comm, op ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_kv(const char *op, const char *key, const char *val)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=%s %s=%s",
			  current->pid, current->comm, op ?: "", key ?: "k", val ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_statfs(unsigned long magic, const char *path)
{
	char line[320];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=statfs magic=0x%lx path=%s",
			  current->pid, current->comm, magic, path ?: "");
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_ioctl(unsigned int fd, unsigned int cmd)
{
	char line[160];
	int count;

	if (!armer_trace_should_log())
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=ioctl fd=%u cmd=0x%x",
			  current->pid, current->comm, fd, cmd);
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_connect(const struct sockaddr *sa, int addrlen)
{
	char line[320];
	int count = 0;

	if (!armer_trace_should_log() || !sa || addrlen < (int)sizeof(sa->sa_family))
		return;
	if (sa->sa_family == AF_UNIX) {
		const struct sockaddr_un *un = (const struct sockaddr_un *)sa;
		int plen = addrlen - (int)offsetof(struct sockaddr_un, sun_path);

		if (plen <= 0)
			return;
		if (plen > (int)sizeof(un->sun_path))
			plen = sizeof(un->sun_path);
		if (un->sun_path[0] == '\0') {
			int alen = plen - 1;
			if (alen < 0)
				alen = 0;
			count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=connect fam=unix path=@%.*s",
					  current->pid, current->comm, alen, un->sun_path + 1);
		} else {
			count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=connect fam=unix path=%.*s",
					  current->pid, current->comm, (int)strnlen(un->sun_path, plen), un->sun_path);
		}
	} else if (sa->sa_family == AF_INET && addrlen >= (int)sizeof(struct sockaddr_in)) {
		const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
		count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=connect fam=inet addr=%pI4:%u",
				  current->pid, current->comm, &sin->sin_addr, (unsigned int)be16_to_cpu(sin->sin_port));
	} else if (sa->sa_family == AF_INET6 && addrlen >= (int)sizeof(struct sockaddr_in6)) {
		const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
		count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=connect fam=inet6 addr=[%pI6c]:%u",
				  current->pid, current->comm, &sin6->sin6_addr, (unsigned int)be16_to_cpu(sin6->sin6_port));
	} else if (sa->sa_family == 40) {
		count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=connect fam=vsock",
				  current->pid, current->comm);
	} else {
		return;
	}
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_exec(const char *path, const char *args)
{
	char line[320];
	char clean[192];
	size_t i = 0;
	int count;

	if (!armer_trace_should_log())
		return;
	if (args) {
		while (args[i] && i < sizeof(clean) - 1) {
			unsigned char c = (unsigned char)args[i];
			clean[i] = (c < 0x20 || c > 0x7e) ? ' ' : (char)c;
			i++;
		}
	}
	clean[i] = '\0';
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=exec path=%s args=%s",
			  current->pid, current->comm, path ?: "", clean);
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_binder(u32 code, const void __user *ubuf, size_t data_size)
{
	u8 raw[192];
	char iface[96];
	char line[320];
	size_t copy_len, off = 0, i, n = 0;
	u32 hdr, slen = 0;
	int count;

	if (!armer_trace_should_log() || !ubuf || data_size < 16)
		return;
	copy_len = min_t(size_t, data_size, sizeof(raw));
	if (copy_from_user(raw, ubuf, copy_len))
		return;
	/* Android 11+ Parcel::writeInterfaceToken: strict(0), work_source(4), 'SYSH'(8), len(12), utf16(16) */
	hdr = (u32)raw[8] | ((u32)raw[9] << 8) | ((u32)raw[10] << 16) | ((u32)raw[11] << 24);
	if (hdr == 0x53595348U && copy_len >= 18) {
		slen = (u32)raw[12] | ((u32)raw[13] << 8) | ((u32)raw[14] << 16) | ((u32)raw[15] << 24);
		off = 16;
	} else {
		/* Legacy writeInterfaceToken: strict(0), len(4), utf16(8) */
		slen = (u32)raw[4] | ((u32)raw[5] << 8) | ((u32)raw[6] << 16) | ((u32)raw[7] << 24);
		off = 8;
	}
	if (!slen || slen > 88 || off + slen * 2 > copy_len)
		return;
	for (i = 0; i < slen && n < sizeof(iface) - 1; i++) {
		u16 ch = (u16)raw[off + i * 2] | ((u16)raw[off + i * 2 + 1] << 8);
		if (ch < 0x20 || ch > 0x7e)
			return;
		iface[n++] = (char)ch;
	}
	iface[n] = '\0';
	if (!strchr(iface, '.'))
		return;
	/* Skip high-frequency frame-render transactions to keep trace ring focused. */
	if (!strncmp(iface, "android.gui.", 12) ||
	    !strncmp(iface, "android.ui.", 11) ||
	    !strcmp(iface, "android.view.IWindowSession") ||
	    !strcmp(iface, "android.view.IWindow") ||
	    !strncmp(iface, "android.hardware.graphics.bufferqueue", 37) ||
	    !strncmp(iface, "android.hardware.graphics.composer", 34))
		return;
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=binder code=%u iface=%s",
			  current->pid, current->comm, code, iface);
	armer_trace_emit(line, sizeof(line), count);
}

void armer_trace_mrs(u32 sysreg, u64 val)
{
	char line[200];
	char namebuf[24];
	const char *rname = NULL;
	unsigned int op0 = (sysreg >> 19) & 3;
	unsigned int op1 = (sysreg >> 16) & 7;
	unsigned int crn = (sysreg >> 12) & 15;
	unsigned int crm = (sysreg >> 8) & 15;
	unsigned int op2 = (sysreg >> 5) & 7;
	int count;

	if (!armer_trace_should_log())
		return;
	if (op0 == 3 && op1 == 0 && crn == 0) {
		if (crm == 0 && op2 == 0) rname = "MIDR_EL1";
		else if (crm == 0 && op2 == 6) rname = "REVIDR_EL1";
		else if (crm == 4 && op2 == 0) rname = "ID_AA64PFR0_EL1";
		else if (crm == 4 && op2 == 1) rname = "ID_AA64PFR1_EL1";
		else if (crm == 4 && op2 == 4) rname = "ID_AA64ZFR0_EL1";
		else if (crm == 4 && op2 == 5) rname = "ID_AA64SMFR0_EL1";
		else if (crm == 5 && op2 == 0) rname = "ID_AA64DFR0_EL1";
		else if (crm == 6 && op2 == 0) rname = "ID_AA64ISAR0_EL1";
		else if (crm == 6 && op2 == 1) rname = "ID_AA64ISAR1_EL1";
		else if (crm == 6 && op2 == 2) rname = "ID_AA64ISAR2_EL1";
		else if (crm == 7 && op2 == 0) rname = "ID_AA64MMFR0_EL1";
		else if (crm == 7 && op2 == 1) rname = "ID_AA64MMFR1_EL1";
		else if (crm == 7 && op2 == 2) rname = "ID_AA64MMFR2_EL1";
	}
	if (!rname) {
		scnprintf(namebuf, sizeof(namebuf), "S%u_%u_C%u_C%u_%u", op0, op1, crn, crm, op2);
		rname = namebuf;
	}
	count = scnprintf(line, sizeof(line), "pid=%d comm=%.16s op=mrs reg=%s val=0x%llx",
			  current->pid, current->comm, rname, (unsigned long long)val);
	armer_trace_emit(line, sizeof(line), count);
}

long armer_trace_prctl(unsigned long cmd, unsigned long arg3, unsigned long arg4)
{
	unsigned long flags;
	size_t want, got, first;
	u64 gen, tail_seq;
	char *tmp;
	int uid;

	if (!uid_eq(current_uid(), GLOBAL_ROOT_UID))
		return -EINVAL;
	switch (cmd) {
	case ARMER_TRACE_SET_UID:
		if (arg3 > INT_MAX)
			return -EINVAL;
		uid = (int)arg3;
		spin_lock_irqsave(&armer_trace_lock, flags);
		if (uid > 0) {
			armer_trace_head = 0;
			armer_trace_tail = 0;
			armer_trace_len = 0;
			armer_trace_gen++;
		}
		atomic_set(&armer_trace_uid, uid);
		spin_unlock_irqrestore(&armer_trace_lock, flags);
		return 0;
	case ARMER_TRACE_GET_UID:
		return atomic_read(&armer_trace_uid);
	case ARMER_TRACE_CLEAR:
		spin_lock_irqsave(&armer_trace_lock, flags);
		armer_trace_head = 0;
		armer_trace_tail = 0;
		armer_trace_len = 0;
		armer_trace_gen++;
		spin_unlock_irqrestore(&armer_trace_lock, flags);
		return 0;
	case ARMER_TRACE_READ:
		if (!arg3 || !arg4)
			return -EINVAL;
		want = min_t(size_t, arg4, 16384);
		if (!access_ok((void __user *)arg3, want))
			return -EFAULT;
		tmp = kmalloc(want, GFP_KERNEL);
		if (!tmp)
			return -ENOMEM;
		if (mutex_lock_interruptible(&armer_trace_read_lock)) {
			kfree(tmp);
			return -ERESTARTSYS;
		}
		spin_lock_irqsave(&armer_trace_lock, flags);
		gen = armer_trace_gen;
		tail_seq = armer_trace_tail_seq;
		got = min(want, armer_trace_len);
		first = min(got, sizeof(armer_trace_ring) - armer_trace_tail);
		memcpy(tmp, armer_trace_ring + armer_trace_tail, first);
		if (got > first)
			memcpy(tmp + first, armer_trace_ring, got - first);
		spin_unlock_irqrestore(&armer_trace_lock, flags);
		if (got > 0 && copy_to_user((void __user *)arg3, tmp, got)) {
			mutex_unlock(&armer_trace_read_lock);
			kfree(tmp);
			return -EFAULT;
		}
		if (got > 0) {
			spin_lock_irqsave(&armer_trace_lock, flags);
			if (armer_trace_gen == gen) {
				u64 overwritten = armer_trace_tail_seq - tail_seq;

				if (overwritten < got) {
					size_t advance = min_t(size_t, (size_t)(got - overwritten),
							       armer_trace_len);

					armer_trace_tail = (armer_trace_tail + advance) %
							   sizeof(armer_trace_ring);
					armer_trace_len -= advance;
					armer_trace_tail_seq += advance;
				}
			}
			spin_unlock_irqrestore(&armer_trace_lock, flags);
		}
		mutex_unlock(&armer_trace_read_lock);
		kfree(tmp);
		return got;
	default:
		return -EINVAL;
	}
}

static int armer_vfs_apply_line(const char *line)
{
	struct armer_vfs_rule rule = {};
	unsigned long flags;
	char text[ARMER_RULE_STR * 2 + 8];
	char *start, *end, *value, *split;
	size_t len;
	int error = 0;

	if (!line)
		return -EINVAL;
	len = strnlen(line, sizeof(text));
	if (len == sizeof(text))
		return -EINVAL;
	memcpy(text, line, len + 1);
	start = text;
	while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n')
		start++;
	end = start + strlen(start);
	while (end > start && (end[-1] == ' ' || end[-1] == '\t' ||
			end[-1] == '\r' || end[-1] == '\n'))
		*--end = '\0';
	if (!*start || *start == '#')
		return 0;
	if (!strcmp(start, "clear")) {
		mutex_lock(&armer_rule_update_lock);
		spin_lock_irqsave(&armer_rule_lock, flags);
		smp_store_release(&armer_rule_count, 0);
		smp_store_release(&armer_path_idx_count, 0);
		smp_store_release(&armer_substr_idx_count, 0);
		smp_store_release(&armer_dirent_idx_count, 0);
		smp_store_release(&armer_dirent_substr_idx_count, 0);
		smp_store_release(&armer_readdir_only_idx_count, 0);
		smp_store_release(&armer_redir_idx_count, 0);
		WRITE_ONCE(armer_redir_rule_count, 0);
		spin_unlock_irqrestore(&armer_rule_lock, flags);
		synchronize_rcu();
		spin_lock_irqsave(&armer_rule_lock, flags);
		for (len = 0; len < ARRAY_SIZE(armer_path_c1_mask); len++) {
			WRITE_ONCE(armer_path_c1_mask[len], 0);
			WRITE_ONCE(armer_dirent_c0_mask[len], 0);
			WRITE_ONCE(armer_readdir_only_c0_mask[len], 0);
			WRITE_ONCE(armer_redir_c1_mask[len], 0);
		}
		WRITE_ONCE(armer_path_nonroot_count, 0);
		WRITE_ONCE(armer_path_nonroot_or_substr, 0);
		WRITE_ONCE(armer_dirent_len_mask, 0);
		WRITE_ONCE(armer_dirent_long_count, 0);
		WRITE_ONCE(armer_readdir_only_len_mask, 0);
		WRITE_ONCE(armer_readdir_only_long_count, 0);
		spin_unlock_irqrestore(&armer_rule_lock, flags);
		mutex_unlock(&armer_rule_update_lock);
		return 0;
	}
	value = strchr(start, ':');
	if (!value || value == start || !value[1])
		return -EINVAL;
	*value++ = '\0';
	if (!strcmp(start, "path"))
		rule.kind = ARMER_RULE_PATH;
	else if (!strcmp(start, "prefix"))
		rule.kind = ARMER_RULE_PREFIX;
	else if (!strcmp(start, "substr"))
		rule.kind = ARMER_RULE_SUBSTR;
	else if (!strcmp(start, "dirent"))
		rule.kind = ARMER_RULE_DIRENT;
	else if (!strcmp(start, "dirent_substr"))
		rule.kind = ARMER_RULE_DIRENT_SUBSTR;
	else if (!strcmp(start, "readlink"))
		rule.kind = ARMER_RULE_READLINK;
	else if (!strcmp(start, "map"))
		rule.kind = ARMER_RULE_MAP;
	else if (!strcmp(start, "redirect"))
		rule.kind = ARMER_RULE_REDIRECT;
	else if (!strcmp(start, "redirect_prefix"))
		rule.kind = ARMER_RULE_REDIRECT_PREFIX;
	else if (!strcmp(start, "readdir_only"))
		rule.kind = ARMER_RULE_READDIR_ONLY;
	else
		return -EINVAL;
	if (rule.kind == ARMER_RULE_READLINK || rule.kind == ARMER_RULE_MAP ||
	    rule.kind == ARMER_RULE_REDIRECT || rule.kind == ARMER_RULE_REDIRECT_PREFIX) {
		size_t b_len;

		split = strstr(value, "=>");
		if (!split)
			return -EINVAL;
		*split = '\0';
		split += 2;
		b_len = strlen(split);
		if (!*value || !b_len || b_len >= ARMER_RULE_STR)
			return -EINVAL;
		if (rule.kind == ARMER_RULE_REDIRECT || rule.kind == ARMER_RULE_REDIRECT_PREFIX) {
			if (value[0] != '/' || split[0] != '/')
				return -EINVAL;
			if (rule.kind == ARMER_RULE_REDIRECT_PREFIX) {
				size_t a_trim = strlen(value);

				while (a_trim > 1 && value[a_trim - 1] == '/')
					value[--a_trim] = '\0';
				while (b_len > 1 && split[b_len - 1] == '/')
					split[--b_len] = '\0';
			}
			if (strlen(value) < 2 || b_len < 2 || !strcmp(value, split))
				return -EINVAL;
		}
		rule.b_len = b_len;
		strscpy(rule.b, split, sizeof(rule.b));
	}
	len = strlen(value);
	if (!len || len >= ARMER_RULE_STR)
		return -EINVAL;
	rule.a_len = len;
	strscpy(rule.a, value, sizeof(rule.a));
	armer_ascii_mask(rule.a, rule.a_len, &rule.req_lo, &rule.req_hi);
	mutex_lock(&armer_rule_update_lock);
	spin_lock_irqsave(&armer_rule_lock, flags);
	if (smp_load_acquire(&armer_rule_count) >= ARMER_MAX_RULES) {
		error = -ENOSPC;
	} else {
		unsigned int count = smp_load_acquire(&armer_rule_count);

		armer_rules[count] = rule;
		if (rule.kind == ARMER_RULE_PATH || rule.kind == ARMER_RULE_PREFIX) {
			unsigned char c1 = (unsigned char)rule.a[1];

			armer_path_idx[armer_path_idx_count] = (u16)count;
			if (rule.a[0] == '/' && rule.a_len >= 2)
				WRITE_ONCE(armer_path_c1_mask[c1 >> 6], armer_path_c1_mask[c1 >> 6] | (1ULL << (c1 & 63)));
			else
				WRITE_ONCE(armer_path_nonroot_count, armer_path_nonroot_count + 1);
			smp_store_release(&armer_path_idx_count, armer_path_idx_count + 1);
		} else if (rule.kind == ARMER_RULE_SUBSTR) {
			armer_substr_idx[armer_substr_idx_count] = (u16)count;
			smp_store_release(&armer_substr_idx_count, armer_substr_idx_count + 1);
		}
		if (rule.kind == ARMER_RULE_PATH || rule.kind == ARMER_RULE_PREFIX ||
		    rule.kind == ARMER_RULE_SUBSTR)
			WRITE_ONCE(armer_path_nonroot_or_substr,
				   armer_path_nonroot_count + armer_substr_idx_count);
		if (rule.kind == ARMER_RULE_DIRENT) {
			unsigned char c0 = (unsigned char)rule.a[0];

			armer_dirent_idx[armer_dirent_idx_count] = (u16)count;
			if (rule.a_len < 64)
				WRITE_ONCE(armer_dirent_len_mask, armer_dirent_len_mask | (1ULL << rule.a_len));
			else
				WRITE_ONCE(armer_dirent_long_count, armer_dirent_long_count + 1);
			WRITE_ONCE(armer_dirent_c0_mask[c0 >> 6], armer_dirent_c0_mask[c0 >> 6] | (1ULL << (c0 & 63)));
			smp_store_release(&armer_dirent_idx_count, armer_dirent_idx_count + 1);
		} else if (rule.kind == ARMER_RULE_DIRENT_SUBSTR) {
			armer_dirent_substr_idx[armer_dirent_substr_idx_count] = (u16)count;
			smp_store_release(&armer_dirent_substr_idx_count, armer_dirent_substr_idx_count + 1);
		} else if (rule.kind == ARMER_RULE_READDIR_ONLY) {
			unsigned char c0 = (unsigned char)rule.a[0];

			armer_readdir_only_idx[armer_readdir_only_idx_count] = (u16)count;
			if (rule.a_len < 64)
				WRITE_ONCE(armer_readdir_only_len_mask, armer_readdir_only_len_mask | (1ULL << rule.a_len));
			else
				WRITE_ONCE(armer_readdir_only_long_count, armer_readdir_only_long_count + 1);
			WRITE_ONCE(armer_readdir_only_c0_mask[c0 >> 6], armer_readdir_only_c0_mask[c0 >> 6] | (1ULL << (c0 & 63)));
			smp_store_release(&armer_readdir_only_idx_count, armer_readdir_only_idx_count + 1);
		} else if (rule.kind == ARMER_RULE_REDIRECT || rule.kind == ARMER_RULE_REDIRECT_PREFIX) {
			unsigned char c1 = (unsigned char)rule.a[1];

			armer_redir_idx[armer_redir_idx_count] = (u16)count;
			WRITE_ONCE(armer_redir_c1_mask[c1 >> 6], armer_redir_c1_mask[c1 >> 6] | (1ULL << (c1 & 63)));
			smp_store_release(&armer_redir_idx_count, armer_redir_idx_count + 1);
			WRITE_ONCE(armer_redir_rule_count, armer_redir_idx_count);
		}
		smp_store_release(&armer_rule_count, count + 1);
	}
	spin_unlock_irqrestore(&armer_rule_lock, flags);
	mutex_unlock(&armer_rule_update_lock);
	return error;
}

bool armer_vfs_match_path(const char *path)
{
	unsigned int i, count;
	unsigned int sc;
	unsigned char c1 = 0;
	bool try_path;
	bool matched = false;

	if (!path || !*path || !smp_load_acquire(&armer_rule_count))
		return false;
	sc = smp_load_acquire(&armer_substr_idx_count);
	if (path[0] == '/') {
		c1 = (unsigned char)path[1];

		try_path = (((READ_ONCE(armer_path_c1_mask[c1 >> 6]) >> (c1 & 63)) & 1ULL) != 0) ||
			READ_ONCE(armer_path_nonroot_count) != 0;
	} else {
		try_path = READ_ONCE(armer_path_nonroot_count) != 0;
	}
	if (!try_path && !sc)
		return false;
	rcu_read_lock();
	if (try_path) {
		count = smp_load_acquire(&armer_path_idx_count);
		for (i = 0; i < count; i++) {
			struct armer_vfs_rule *r = &armer_rules[armer_path_idx[i]];

			if (path[0] == '/' && r->a[0] == '/' && (unsigned char)r->a[1] != c1)
				continue;
			if (r->kind == ARMER_RULE_PATH ? !strcmp(path, r->a) :
			    !strncmp(path, r->a, r->a_len)) {
				matched = true;
				break;
			}
		}
	}
	if (!matched && sc) {
		u64 lo, hi;

		armer_ascii_mask(path, strlen(path), &lo, &hi);
		count = smp_load_acquire(&armer_substr_idx_count);
		for (i = 0; i < count; i++) {
			struct armer_vfs_rule *r = &armer_rules[armer_substr_idx[i]];

			if ((lo & r->req_lo) == r->req_lo && (hi & r->req_hi) == r->req_hi && strstr(path, r->a)) {
				matched = true;
				break;
			}
		}
	}
	rcu_read_unlock();
	return matched;
}

bool armer_vfs_match_dirent_mask(const char *name, int namlen, u64 lo, u64 hi)
{
	unsigned int i, count;
	unsigned int dsc;
	unsigned char c0;
	bool try_exact;
	bool matched = false;

	if (!name || namlen <= 0 || !smp_load_acquire(&armer_rule_count))
		return false;
	c0 = (unsigned char)name[0];
	try_exact = (((namlen < 64 && ((READ_ONCE(armer_dirent_len_mask) >> namlen) & 1ULL)) ||
		      READ_ONCE(armer_dirent_long_count) != 0) &&
		     (((READ_ONCE(armer_dirent_c0_mask[c0 >> 6]) >> (c0 & 63)) & 1ULL) != 0));
	dsc = smp_load_acquire(&armer_dirent_substr_idx_count);
	if (!try_exact && !dsc)
		return false;
	rcu_read_lock();
	if (try_exact) {
		count = smp_load_acquire(&armer_dirent_idx_count);
		for (i = 0; i < count; i++) {
			struct armer_vfs_rule *r = &armer_rules[armer_dirent_idx[i]];

			if (namlen == r->a_len && !memcmp(name, r->a, namlen)) {
				matched = true;
				break;
			}
		}
	}
	if (!matched && dsc) {
		count = smp_load_acquire(&armer_dirent_substr_idx_count);
		for (i = 0; i < count; i++) {
			struct armer_vfs_rule *r = &armer_rules[armer_dirent_substr_idx[i]];

			if (namlen >= r->a_len && (lo & r->req_lo) == r->req_lo &&
			    (hi & r->req_hi) == r->req_hi && strnstr(name, r->a, namlen)) {
				matched = true;
				break;
			}
		}
	}
	rcu_read_unlock();
	return matched;
}

bool armer_vfs_match_dirent(const char *name, int namlen)
{
	u64 lo, hi;

	if (!name || namlen <= 0)
		return false;
	armer_ascii_mask(name, namlen, &lo, &hi);
	return armer_vfs_match_dirent_mask(name, namlen, lo, hi);
}

bool armer_vfs_match_readdir_only(const char *name, int namlen)
{
	unsigned int i, count;
	unsigned char c0;
	bool matched = false;

	if (!name || namlen <= 0 || !smp_load_acquire(&armer_readdir_only_idx_count))
		return false;
	c0 = (unsigned char)name[0];
	if (!(((namlen < 64 && ((READ_ONCE(armer_readdir_only_len_mask) >> namlen) & 1ULL)) ||
	       READ_ONCE(armer_readdir_only_long_count) != 0) &&
	      (((READ_ONCE(armer_readdir_only_c0_mask[c0 >> 6]) >> (c0 & 63)) & 1ULL) != 0)))
		return false;
	rcu_read_lock();
	count = smp_load_acquire(&armer_readdir_only_idx_count);
	for (i = 0; i < count; i++) {
		struct armer_vfs_rule *r = &armer_rules[armer_readdir_only_idx[i]];

		if (namlen == r->a_len && !memcmp(name, r->a, namlen)) {
			matched = true;
			break;
		}
	}
	rcu_read_unlock();
	return matched;
}

bool armer_vfs_rewrite_link(const char *link, char *out, size_t out_sz)
{
	unsigned int i, count;
	bool matched = false;

	if (!link || !out || !out_sz || !smp_load_acquire(&armer_rule_count))
		return false;
	rcu_read_lock();
	count = smp_load_acquire(&armer_rule_count);
	for (i = 0; i < count; i++) {
		struct armer_vfs_rule *r = &armer_rules[i];

		if (r->kind == ARMER_RULE_READLINK && strstr(link, r->a) &&
		    r->b_len < out_sz) {
			memcpy(out, r->b, r->b_len);
			out[r->b_len] = '\0';
			matched = true;
			break;
		}
	}
	rcu_read_unlock();
	return matched;
}

bool armer_vfs_rewrite_map(const char *path, char *out, size_t out_sz)
{
	unsigned int i, count;
	bool matched = false;

	if (!path || !out || !out_sz || !smp_load_acquire(&armer_rule_count))
		return false;
	rcu_read_lock();
	count = smp_load_acquire(&armer_rule_count);
	for (i = 0; i < count; i++) {
		struct armer_vfs_rule *r = &armer_rules[i];

		if (r->kind == ARMER_RULE_MAP && strstr(path, r->a) &&
		    r->b_len < out_sz) {
			memcpy(out, r->b, r->b_len);
			out[r->b_len] = '\0';
			matched = true;
			break;
		}
	}
	rcu_read_unlock();
	return matched;
}

noinline struct filename *armer_vfs_redirect_filename(const char *path)
{
	char buf[512];
	unsigned int i, count;
	unsigned char c1;
	bool matched = false;
	struct filename *res;

	if (!path || path[0] != '/' || !path[1] || !READ_ONCE(armer_redir_rule_count))
		return NULL;
	c1 = (unsigned char)path[1];
	if (((READ_ONCE(armer_redir_c1_mask[c1 >> 6]) >> (c1 & 63)) & 1ULL) == 0)
		return NULL;
	rcu_read_lock();
	count = smp_load_acquire(&armer_redir_idx_count);
	i = count;
	while (i-- > 0) {
		struct armer_vfs_rule *r = &armer_rules[armer_redir_idx[i]];

		if ((unsigned char)r->a[1] != c1)
			continue;
		if (r->kind == ARMER_RULE_REDIRECT) {
			if (!strcmp(path, r->a) && r->b_len < sizeof(buf)) {
				memcpy(buf, r->b, r->b_len + 1);
				matched = true;
				break;
			}
		} else if (r->kind == ARMER_RULE_REDIRECT_PREFIX) {
			if (!strncmp(path, r->a, r->a_len) &&
			    (path[r->a_len] == '\0' || path[r->a_len] == '/')) {
				const char *suffix = path + r->a_len;
				size_t suffix_len = strlen(suffix);

				if (r->b_len + suffix_len < sizeof(buf)) {
					memcpy(buf, r->b, r->b_len);
					memcpy(buf + r->b_len, suffix, suffix_len + 1);
					matched = true;
					break;
				}
			}
		}
	}
	rcu_read_unlock();
	if (!matched)
		return NULL;
	res = getname_kernel(buf);
	return IS_ERR(res) ? NULL : res;
}

noinline bool armer_vfs_unredirect_link(const char *link, char *out, size_t out_sz)
{
	unsigned int i, count;
	bool matched = false;

	if (!link || link[0] != '/' || !out || !out_sz || !READ_ONCE(armer_redir_rule_count))
		return false;
	rcu_read_lock();
	count = smp_load_acquire(&armer_redir_idx_count);
	i = count;
	while (i-- > 0) {
		struct armer_vfs_rule *r = &armer_rules[armer_redir_idx[i]];

		if (r->kind == ARMER_RULE_REDIRECT) {
			if (!strcmp(link, r->b) && r->a_len < out_sz) {
				memcpy(out, r->a, r->a_len + 1);
				matched = true;
				break;
			}
		} else if (r->kind == ARMER_RULE_REDIRECT_PREFIX) {
			if (!strncmp(link, r->b, r->b_len) &&
			    (link[r->b_len] == '\0' || link[r->b_len] == '/')) {
				const char *suffix = link + r->b_len;
				size_t suffix_len = strlen(suffix);

				if (r->a_len + suffix_len < out_sz) {
					memcpy(out, r->a, r->a_len);
					memcpy(out + r->a_len, suffix, suffix_len + 1);
					matched = true;
					break;
				}
			}
		}
	}
	rcu_read_unlock();
	return matched;
}

long armer_vfs_prctl(unsigned long arg2, unsigned long arg3)
{
	char buf[384];

	if (!uid_eq(current_uid(), GLOBAL_ROOT_UID))
		return -EINVAL;
	if (!arg2 || !arg3 || arg3 >= sizeof(buf))
		return -EINVAL;
	if (copy_from_user(buf, (const char __user *)arg2, arg3))
		return -EFAULT;
	buf[arg3] = '\0';
	return armer_vfs_apply_line(buf);
}

static int __init armer_vfs_rules_init(void)
{
#ifdef CONFIG_OF
	struct device_node *np;
	const char *rules;
	char line[384];
	int len, i, start = 0;

	np = of_find_node_by_path("/chosen");
	if (!np)
		return 0;
	rules = of_get_property(np, "armer,hide-rules", &len);
	if (rules) {
		for (i = 0; i <= len; i++) {
			if (i != len && rules[i] != '\n' && rules[i] != '\0')
				continue;
			if (i - start >= sizeof(line)) {
				pr_warn("armer_vfs_rules: rejected device tree rule\n");
			} else {
				memcpy(line, rules + start, i - start);
				line[i - start] = '\0';
				if (armer_vfs_apply_line(line))
					pr_warn("armer_vfs_rules: rejected device tree rule\n");
			}
			start = i + 1;
		}
	}
	of_node_put(np);
#endif
	return 0;
}
late_initcall(armer_vfs_rules_init);
'''

if header_path.exists():
    existing_header = header_path.read_text()
    if existing_header != header and (
        "_LINUX_ARMER_VFS_RULES_H" not in existing_header
        or "PR_ARMER_VFS_RULE" not in existing_header
    ):
        raise SystemExit(f"Unexpected existing file: {header_path}")
if source_path.exists():
    existing_source = source_path.read_text()
    if existing_source != implementation and (
        "#include <linux/armer_vfs_rules.h>" not in existing_source
        or "armer_vfs_match_path" not in existing_source
    ):
        raise SystemExit(f"Unexpected existing file: {source_path}")
header_path.parent.mkdir(parents=True, exist_ok=True)
source_path.parent.mkdir(parents=True, exist_ok=True)
header_path.write_text(header)
source_path.write_text(implementation)

makefile = makefile_path.read_text()
entry = "obj-y += armer_vfs_rules.o"
if entry not in makefile.splitlines():
    makefile = makefile.rstrip() + "\n" + entry + "\n"
    makefile_path.write_text(makefile)

def ensure_include(path):
    source = path.read_text()
    include = "#include <linux/armer_vfs_rules.h>\n"
    if include.rstrip() not in source:
        source, count = re.subn(r"(#include <linux/[^>]+>\n)",
                                lambda match: match.group(1) + include,
                                source, count=1)
        if count != 1:
            raise SystemExit(f"Could not add VFS rule include to {path}")
    path.write_text(source)

namei_path = kernel_root / "fs/namei.c"
namei = namei_path.read_text()
ensure_include(namei_path)
namei = namei_path.read_text()
readlink_anchor = '\tif (current_uid().val >= 10000 && link && strstr(link, "mac80211_hwsim"))'
readlink_buf_decl = '\n\tconst char *orig_link = link;\n\tchar armer_unredir[384];\n\tchar armer_rewritten[ARMER_RULE_STR];'
if "char armer_rewritten[ARMER_RULE_STR];" not in namei:
    prev_buf_decl = '\n\tconst char *orig_link = link;\n\tchar armer_unredir[384];'
    orig_link_decl = '\n\tconst char *orig_link = link;'
    if namei.count(prev_buf_decl) == 1:
        namei = namei.replace(prev_buf_decl, readlink_buf_decl, 1)
    elif namei.count(orig_link_decl) == 1:
        namei = namei.replace(orig_link_decl, readlink_buf_decl, 1)
    else:
        raise SystemExit("Could not locate orig_link declaration in readlink_copy")
readlink_new = '''\tif (current_uid().val >= 10000 && link) {
\t\tif (unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t\t    armer_vfs_unredirect_link(link, armer_unredir, sizeof(armer_unredir)))
\t\t\tlink = armer_unredir;
\t\tif (armer_vfs_rewrite_link(link, armer_rewritten, sizeof(armer_rewritten)))
\t\t\tlink = armer_rewritten;
\t}
''' + readlink_anchor
if "armer_vfs_rewrite_link(link, armer_rewritten" not in namei:
    prev_rewrite = '''\tif (current_uid().val >= 10000 && link) {
\t\tconst char *rewritten;

\t\tif (unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t\t    armer_vfs_unredirect_link(link, armer_unredir, sizeof(armer_unredir)))
\t\t\tlink = armer_unredir;
\t\trewritten = armer_vfs_rewrite_link(link);
\t\tif (rewritten)
\t\t\tlink = rewritten;
\t}
''' + readlink_anchor
    old_rewrite = '''\tif (current_uid().val >= 10000 && link) {
\t\tconst char *rewritten = armer_vfs_rewrite_link(link);

\t\tif (rewritten)
\t\t\tlink = rewritten;
\t}
''' + readlink_anchor
    if prev_rewrite in namei:
        namei = namei.replace(prev_rewrite, readlink_new, 1)
    elif old_rewrite in namei:
        namei = namei.replace(old_rewrite, readlink_new, 1)
    elif namei.count(readlink_anchor) == 1:
        namei = namei.replace(readlink_anchor, readlink_new, 1)
    else:
        raise SystemExit("Could not locate readlink rewrite anchor")

def patch_namei_fn(src, sig, decl_anchor, hidden_anchor, ret_anchor, ptr_var, trace_op):
    m = re.search(sig, src)
    if not m:
        raise SystemExit(f"Could not locate {trace_op} function in fs/namei.c")
    open_brace = src.find("{", m.end())
    depth = 1
    pos = open_brace + 1
    while pos < len(src) and depth:
        if src[pos] == "{":
            depth += 1
        elif src[pos] == "}":
            depth -= 1
        pos += 1
    if depth:
        raise SystemExit(f"Could not locate end of {trace_op} function in fs/namei.c")
    fn = src[m.start():pos]
    if "armer_vfs_redirect_filename(" not in fn:
        decl_new = decl_anchor + "\n\tstruct filename *armer_redir = NULL;"
        if fn.count(decl_anchor) != 1:
            raise SystemExit(f"Could not locate declarations in {trace_op}")
        fn = fn.replace(decl_anchor, decl_new, 1)
        redir_block = f'''{hidden_anchor}
\t\tif (unlikely(READ_ONCE(armer_redir_rule_count)) && current_uid().val >= 10000) {{
\t\t\tarmer_redir = armer_vfs_redirect_filename({ptr_var}->name);
\t\t\tif (armer_redir) {{
\t\t\t\tif (armer_trace_enabled())
\t\t\t\t\tarmer_trace_path("{trace_op}", dfd, armer_redir->name, false);
\t\t\t\t{ptr_var} = armer_redir;
\t\t\t\tdfd = AT_FDCWD;
\t\t\t}}
\t\t}}'''
        if fn.count(hidden_anchor) != 1:
            raise SystemExit(f"Could not locate hidden guard in {trace_op}")
        fn = fn.replace(hidden_anchor, redir_block, 1)
        ret_new = "\tif (unlikely(armer_redir))\n\t\tputname(armer_redir);\n" + ret_anchor
        if fn.count(ret_anchor) != 1:
            raise SystemExit(f"Could not locate return anchor in {trace_op}")
        fn = fn.replace(ret_anchor, ret_new, 1)
        src = src[:m.start()] + fn + src[pos:]
    return src

namei = patch_namei_fn(
    namei,
    r"int filename_lookup\(int dfd, struct filename \*name, unsigned flags,",
    "\tstruct nameidata nd;",
    "\t\tif (armer_hidden)\n\t\t\treturn -ENOENT;",
    "\treturn retval;",
    "name",
    "stat-redir",
)
namei = patch_namei_fn(
    namei,
    r"struct file \*do_filp_open\(int dfd, struct filename \*pathname,",
    "\tstruct file *filp;",
    "\t\tif (armer_hidden)\n\t\t\treturn ERR_PTR(-ENOENT);",
    "\treturn filp;",
    "pathname",
    "open-redir",
)
namei_path.write_text(namei)

readdir_path = kernel_root / "fs/readdir.c"
ensure_include(readdir_path)

sys_path = kernel_root / "kernel/sys.c"
ensure_include(sys_path)
sys_source = sys_path.read_text()
prctl_fn = re.search(r"SYSCALL_DEFINE5\s*\(\s*prctl\b", sys_source)
if not prctl_fn:
    raise SystemExit("Could not locate SYSCALL_DEFINE5(prctl) in kernel/sys.c")
sys_trace_anchor = "\terror = 0;\n\tswitch (option) {"
sys_trace_call = "\tif (armer_trace_enabled())\n\t\tarmer_trace_prctl_call(option, arg2);\n"
prctl_open = sys_source.find("{", prctl_fn.end())
if prctl_open < 0:
    raise SystemExit("Could not locate prctl function body in kernel/sys.c")
depth = 1
prctl_close = None
for pos in range(prctl_open + 1, len(sys_source)):
    if sys_source[pos] == "{":
        depth += 1
    elif sys_source[pos] == "}":
        depth -= 1
        if depth == 0:
            prctl_close = pos
            break
if prctl_close is None:
    raise SystemExit("Could not locate closing brace for prctl in kernel/sys.c")
prctl_source = sys_source[prctl_fn.end():prctl_close]
if sys_trace_call not in prctl_source:
    trace_pos = prctl_source.find(sys_trace_anchor)
    if trace_pos < 0:
        raise SystemExit("Could not locate prctl switch anchor inside SYSCALL_DEFINE5(prctl)")
    prctl_source = prctl_source[:trace_pos] + sys_trace_call + prctl_source[trace_pos:]
    sys_source = sys_source[:prctl_fn.end()] + prctl_source + sys_source[prctl_close:]
sys_anchors = (
    "\tdefault:\n\t\terror = -EINVAL;\n\t\tbreak;",
    "\tdefault:\n\t\ttrace_task_prctl_unknown(option, arg2, arg3, arg4, arg5);\n\t\terror = -EINVAL;\n\t\tbreak;",
)
sys_cases = "\tcase PR_ARMER_VFS_RULE:\n\t\terror = armer_vfs_prctl(arg2, arg3);\n\t\tbreak;\n\tcase PR_ARMER_TRACE:\n\t\terror = armer_trace_prctl(arg2, arg3, arg4);\n\t\tbreak;\n"
if "case PR_ARMER_VFS_RULE:" not in sys_source:
    matched_sys = False
    for sys_anchor in sys_anchors:
        if sys_source.count(sys_anchor) == 1:
            sys_source = sys_source.replace(sys_anchor, sys_cases + sys_anchor, 1)
            matched_sys = True
            break
    if not matched_sys:
        raise SystemExit("Could not locate prctl default case")
else:
    if "case PR_ARMER_TRACE:" not in sys_source:
        sys_source = sys_source.replace("\tcase PR_ARMER_VFS_RULE:\n\t\terror = armer_vfs_prctl(arg2, arg3);\n\t\tbreak;\n", "\tcase PR_ARMER_VFS_RULE:\n\t\terror = armer_vfs_prctl(arg2, arg3);\n\t\tbreak;\n\tcase PR_ARMER_TRACE:\n\t\terror = armer_trace_prctl(arg2, arg3, arg4);\n\t\tbreak;\n", 1)
if "armer_trace_simple(\"uname\")" not in sys_source:
    uname_anchor = "SYSCALL_DEFINE1(newuname, struct new_utsname __user *, name)\n{\n\tstruct new_utsname tmp;\n"
    if sys_source.count(uname_anchor) != 1:
        raise SystemExit("Could not locate SYSCALL_DEFINE1(newuname) in kernel/sys.c")
    sys_source = sys_source.replace(
        uname_anchor,
        uname_anchor + "\n\tif (armer_trace_enabled())\n\t\tarmer_trace_simple(\"uname\");\n",
        1,
    )
if "armer_trace_simple(\"sysinfo\")" not in sys_source:
    sysinfo_anchor = "\tmemset(info, 0, sizeof(struct sysinfo));\n"
    if sys_source.count(sysinfo_anchor) != 1:
        raise SystemExit("Could not locate do_sysinfo memset anchor in kernel/sys.c")
    sys_source = sys_source.replace(
        sysinfo_anchor,
        sysinfo_anchor + "\tif (armer_trace_enabled())\n\t\tarmer_trace_simple(\"sysinfo\");\n",
        1,
    )
sys_path.write_text(sys_source)
PY

platform_kconfig="$kernel_root/drivers/platform/Kconfig"
platform_makefile="$kernel_root/drivers/platform/Makefile"
touch "$platform_kconfig" "$platform_makefile"
grep -Fqx -- 'source "drivers/platform/goldfish/Kconfig"' "$platform_kconfig" || \
    printf '\nsource "drivers/platform/goldfish/Kconfig"\n' >> "$platform_kconfig"
grep -Fqx -- 'obj-$(CONFIG_GOLDFISH) += goldfish/' "$platform_makefile" || \
    printf 'obj-$(CONFIG_GOLDFISH) += goldfish/\n' >> "$platform_makefile"

python3 - "$kernel_root/fs/proc/cmdline.c" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
for header in ("errno.h", "slab.h"):
    source = re.sub(rf"^#include\s+<linux/{re.escape(header)}>\s*\n", "", source, flags=re.M)
for header in ("cred.h", "string.h", "uidgid.h"):
    include = f"#include <linux/{header}>\n"
    include_pattern = re.compile(rf"^#include\s+<linux/{re.escape(header)}>\s*$", re.M)
    if not include_pattern.search(source):
        source, count = re.subn(
            r"(#include <linux/seq_file.h>\n)",
            lambda match: match.group(1) + include,
            source,
            count=1,
        )
        if count != 1:
            raise SystemExit(f"Could not add {header} include to {path}")
helper = r'''static bool armer_tok_has(const char *tok, size_t len, const char *needle)
{
	size_t nlen = strlen(needle);
	size_t i, j;

	if (!nlen || len < nlen)
		return false;
	for (i = 0; i <= len - nlen; i++) {
		for (j = 0; j < nlen; j++) {
			unsigned char a = (unsigned char)tok[i + j];
			unsigned char b = (unsigned char)needle[j];

			if (a >= 'A' && a <= 'Z')
				a = (unsigned char)(a + ('a' - 'A'));
			if (b >= 'A' && b <= 'Z')
				b = (unsigned char)(b + ('a' - 'A'));
			if (a != b)
				break;
		}
		if (j == nlen)
			return true;
	}
	return false;
}

static bool armer_tok_prefix(const char *tok, size_t len, const char *prefix)
{
	size_t plen = strlen(prefix);

	return len >= plen && !memcmp(tok, prefix, plen);
}

static bool armer_tok_eq(const char *tok, size_t len, const char *s)
{
	size_t slen = strlen(s);

	return len == slen && !memcmp(tok, s, slen);
}

static bool armer_cmdline_skip_token(const char *tok, size_t len)
{
	return armer_tok_prefix(tok, len, "console=") ||
	       armer_tok_prefix(tok, len, "earlycon=") ||
	       armer_tok_prefix(tok, len, "loglevel=") ||
	       armer_tok_prefix(tok, len, "printk.devkmsg=") ||
	       armer_tok_prefix(tok, len, "audit=") ||
	       armer_tok_prefix(tok, len, "kpti=") ||
	       armer_tok_prefix(tok, len, "mitigations=") ||
	       armer_tok_prefix(tok, len, "init_on_alloc=") ||
	       armer_tok_eq(tok, len, "norandmaps") ||
	       armer_tok_eq(tok, len, "nokaslr") ||
	       armer_tok_prefix(tok, len, "selinux=") ||
	       armer_tok_prefix(tok, len, "root=/dev/vd") ||
	       armer_tok_prefix(tok, len, "rcupdate.rcu_expedited=") ||
	       armer_tok_prefix(tok, len, "androidboot.console=") ||
	       armer_tok_prefix(tok, len, "androidboot.logcat=") ||
	       armer_tok_prefix(tok, len, "androidboot.init_rc=") ||
	       armer_tok_prefix(tok, len, "androidboot.debug.") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.gralloc=") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.gltransport=") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.hwcomposer") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.egl=") ||
	       armer_tok_prefix(tok, len, "androidboot.hardwareegl=") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.vulkan=") ||
	       armer_tok_prefix(tok, len, "androidboot.hardware.angle_") ||
	       armer_tok_prefix(tok, len, "androidboot.opengles.version=") ||
	       armer_tok_prefix(tok, len, "androidboot.qemu") ||
	       armer_tok_eq(tok, len, "androidboot.selinux=permissive") ||
	       armer_tok_has(tok, len, "virtio") ||
	       armer_tok_has(tok, len, "goldfish") ||
	       armer_tok_has(tok, len, "ranchu") ||
	       armer_tok_has(tok, len, "armer") ||
	       armer_tok_has(tok, len, "minigbm") ||
	       armer_tok_has(tok, len, "qemu");
}'''
pattern = re.compile(
    r"(?:static bool armer_tok_has\(.*?static bool armer_cmdline_skip_token\(.*?\n\}\s+)?"
    r"static int cmdline_proc_show\(struct seq_file \*m, void \*v\)\s*\{.*?\n\}",
    re.S,
)
replacement = helper + "\n\n" + r'''static int cmdline_proc_show(struct seq_file *m, void *v)
{
	const char *p;
	bool has_hardware = false;
	bool has_boot_devices = false;
	bool has_avb_ver = false;
	bool has_dtbo = false;
	bool has_dtb = false;
	bool has_loop_max_part = false;

	if (uid_eq(current_uid(), GLOBAL_ROOT_UID)) {
		seq_puts(m, saved_command_line);
		seq_putc(m, '\n');
		return 0;
	}

	seq_puts(m, "console=ttySAC0,115200n8 androidboot.console=ttySAC0");
	p = saved_command_line;
	while (p && *p) {
		const char *tok;
		size_t tlen;
		bool in_quote = false;

		while (*p == ' ' || *p == '\t')
			p++;
		if (!*p)
			break;
		tok = p;
		while (*p && (in_quote || (*p != ' ' && *p != '\t'))) {
			if (*p == '"')
				in_quote = !in_quote;
			p++;
		}
		tlen = (size_t)(p - tok);
		if (armer_tok_prefix(tok, tlen, "androidboot.boot_devices=")) {
			if (!has_boot_devices) {
				seq_puts(m, " androidboot.boot_devices=14700000.ufs");
				has_boot_devices = true;
			}
			continue;
		}
		if (armer_cmdline_skip_token(tok, tlen))
			continue;
		if (armer_tok_prefix(tok, tlen, "androidboot.hardware=")) {
			if (tlen > sizeof("androidboot.hardware=") - 1)
				has_hardware = true;
			else
				continue;
		} else if (armer_tok_prefix(tok, tlen, "androidboot.vbmeta.avb_version=")) {
			has_avb_ver = true;
		} else if (armer_tok_prefix(tok, tlen, "androidboot.dtbo_idx=")) {
			has_dtbo = true;
		} else if (armer_tok_prefix(tok, tlen, "androidboot.dtb_idx=")) {
			has_dtb = true;
		} else if (armer_tok_prefix(tok, tlen, "loop.max_part=")) {
			has_loop_max_part = true;
		}
		seq_printf(m, " %.*s", (int)tlen, tok);
	}
	if (!has_hardware)
		seq_puts(m, " androidboot.hardware=tensor");
	if (!has_avb_ver)
		seq_puts(m, " androidboot.vbmeta.avb_version=1.4");
	if (!has_boot_devices)
		seq_puts(m, " androidboot.boot_devices=14700000.ufs");
	if (!has_dtbo)
		seq_puts(m, " androidboot.dtbo_idx=0");
	if (!has_dtb)
		seq_puts(m, " androidboot.dtb_idx=0");
	if (!has_loop_max_part)
		seq_puts(m, " loop.max_part=7");
	seq_putc(m, '\n');
	return 0;
}'''
if replacement not in source:
    source, count = pattern.subn(lambda _: replacement, source, count=1)
    if count != 1:
        raise SystemExit(f"Expected one cmdline_proc_show function, found {count}")
path.write_text(source)
PY

python3 - "$kernel_root/net/core/rtnetlink.c" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
for header in ("armer_vfs_rules.h", "cred.h", "uidgid.h", "string.h"):
    include = f"#include <linux/{header}>\n"
    if not re.search(rf"^#include\s+<linux/{re.escape(header)}>\s*$", source, re.M):
        source, count = re.subn(
            r"(#include <linux/[^>]+>\n)",
            lambda match: match.group(1) + include,
            source,
            count=1,
        )
        if count != 1:
            raise SystemExit(f"Could not add {header} include to {path}")
anchor = "\tfor_each_netdev_dump(tgt_net, dev, ctx->ifindex) {"
filter_line = '''		if (current_uid().val >= 10000) {
			bool armer_hidden = (!strcmp(dev->name, "hwsim0") || !strcmp(dev->name, "eth0"));

			if (armer_trace_enabled())
				armer_trace_netlink(dev->name, armer_hidden);
			if (armer_hidden)
				continue;
		}'''
legacy_filter_line = filter_line.replace(
    '(!strcmp(dev->name, "hwsim0") || !strcmp(dev->name, "eth0"))',
    '!strcmp(dev->name, "hwsim0")')
old_filter = '\t\tif (current_uid().val >= 10000 && !strcmp(dev->name, "hwsim0"))\n\t\t\tcontinue;'
if legacy_filter_line in source:
    source = source.replace(legacy_filter_line, filter_line, 1)
elif old_filter in source:
    source = source.replace(old_filter, filter_line, 1)
elif filter_line not in source:
    if source.count(anchor) != 1:
        raise SystemExit("Could not locate rtnl_dump_ifinfo netdev dump loop")
    source = source.replace(anchor, anchor + "\n" + filter_line, 1)
path.write_text(source)
PY

python3 - "$kernel_root/fs/open.c" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
include = "#include <linux/user_namespace.h>"
if include not in source:
    anchor = "#include <linux/capability.h>"
    if source.count(anchor) != 1:
        raise SystemExit("Could not locate fs/open.c include anchor")
    source = source.replace(anchor, anchor + "\n" + include, 1)

old = "\tcred = current_cred();"
fast = """\tcred = current_cred();
	if (likely(uid_eq(cred->fsuid, cred->uid) &&
		   gid_eq(cred->fsgid, cred->gid) &&
		   cap_isclear(cred->cap_effective) &&
		   cred->user_ns == &init_user_ns &&
		   !uid_eq(cred->uid, GLOBAL_ROOT_UID)))
		return false;"""
if fast not in source:
    if source.count(old) != 1:
        raise SystemExit("Could not locate access_need_override_creds credential anchor")
    source = source.replace(old, fast, 1)

start = -1
for sig in ("static long do_faccessat(", "static int do_faccessat("):
    start = source.find(sig)
    if start >= 0:
        break
end = source.find("\nSYSCALL_DEFINE3(faccessat,", start) if start >= 0 else -1
if start < 0 or end < 0:
    raise SystemExit("Could not locate do_faccessat function")
block = source[start:end]
if "filename_lookup(dfd, name, lookup_flags, &path, NULL)" not in block:
    old_decls = """\tstruct path path;
	struct inode *inode;
	int res;
	unsigned int lookup_flags = LOOKUP_FOLLOW;"""
    new_decls = """\tstruct path path;
	struct inode *inode;
	struct filename *name;
	int res;
	unsigned int lookup_flags = LOOKUP_FOLLOW;"""
    if block.count(old_decls) != 1:
        raise SystemExit("Could not locate do_faccessat local declarations")
    block = block.replace(old_decls, new_decls, 1)
    old_order = """\tif (access_need_override_creds(flags)) {
		old_cred = access_override_creds();
		if (!old_cred)
			return -ENOMEM;
	}

retry:
	res = user_path_at(dfd, filename, lookup_flags, &path);"""
    new_order = """\tname = getname_flags(filename, lookup_flags);
	if (IS_ERR(name))
		return PTR_ERR(name);

	if (access_need_override_creds(flags)) {
		old_cred = access_override_creds();
		if (!old_cred) {
			putname(name);
			return -ENOMEM;
		}
	}

retry:
	res = filename_lookup(dfd, name, lookup_flags, &path, NULL);"""
    if block.count(old_order) != 1:
        raise SystemExit("Could not match exact do_faccessat lookup sequence")
    block = block.replace(old_order, new_order, 1)
    matched_out = False
    for revert_stmt in ("revert_creds(old_cred);", "put_cred(revert_creds(old_cred));"):
        old_out = f"""out:
	if (old_cred)
		{revert_stmt}

	return res;"""
        new_out = f"""out:
	if (old_cred)
		{revert_stmt}
	putname(name);

	return res;"""
        if block.count(old_out) == 1:
            block = block.replace(old_out, new_out, 1)
            matched_out = True
            break
    if not matched_out:
        raise SystemExit("Could not locate do_faccessat cleanup label")
    source = source[:start] + block + source[end:]
path.write_text(source)
PY

python3 - "$kernel_root/fs/stat.c" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
old_name_612 = "\tname = getname_flags(filename, getname_statx_lookup_flags(statx_flags));\n"
old_name_618 = "\tint statx_flags = flags | AT_NO_AUTOMOUNT;\n\tstruct filename *name = getname_maybe_null(filename, flags);\n"
is_618_stat = old_name_618 in source
old_name = old_name_618 if is_618_stat else old_name_612
new_name = old_name + "\tif (IS_ERR(name))\n\t\treturn PTR_ERR(name);\n"
if new_name not in source:
    if source.count(old_name) != 1:
        raise SystemExit("Could not locate vfs_fstatat getname anchor")
    source = source.replace(old_name, new_name, 1)

helpers = '''static noinline int armer_do_newfstatat_empty(int dfd, struct stat __user *statbuf)
{
	struct kstat stat;
	int error = vfs_fstat(dfd, &stat);
	return error ? error : cp_new_stat(&stat, statbuf);
}

static noinline int armer_do_newfstatat_name(int dfd, struct filename *name,
					     struct stat __user *statbuf, int statx_flags)
{
	struct kstat stat;
	int error = vfs_statx(dfd, name, statx_flags, &stat, STATX_BASIC_STATS);
	return error ? error : cp_new_stat(&stat, statbuf);
}

'''
old_syscall_612 = """SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,
		struct stat __user *, statbuf, int, flag)
{
	struct kstat stat;
	int error;

	error = vfs_fstatat(dfd, filename, &stat, flag);
	if (error)
		return error;
	return cp_new_stat(&stat, statbuf);
}"""
old_syscall_618 = """SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,
		struct stat __user *, statbuf, int, flag)
{
	struct kstat stat;
	int error;

	error = vfs_fstatat(dfd, filename, &stat, flag);
	if (unlikely(error))
		return error;

	return cp_new_stat(&stat, statbuf);
}"""
replacement_612 = '''SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,
		struct stat __user *, statbuf, int, flag)
{
	int statx_flags = flag | AT_NO_AUTOMOUNT;
	struct filename *name;
	int error;

	if (flag == AT_EMPTY_PATH && vfs_empty_path(dfd, filename))
		return armer_do_newfstatat_empty(dfd, statbuf);

	name = getname_flags(filename, getname_statx_lookup_flags(statx_flags));
	if (IS_ERR(name))
		return PTR_ERR(name);
	error = armer_do_newfstatat_name(dfd, name, statbuf, statx_flags);
	putname(name);
	return error;
}'''
replacement_618 = '''SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,
		struct stat __user *, statbuf, int, flag)
{
	int statx_flags = flag | AT_NO_AUTOMOUNT;
	struct filename *name = getname_maybe_null(filename, flag);
	int error;

	if (!name && dfd >= 0)
		return armer_do_newfstatat_empty(dfd, statbuf);
	if (IS_ERR(name))
		return PTR_ERR(name);
	error = armer_do_newfstatat_name(dfd, name, statbuf, statx_flags);
	putname(name);
	return error;
}'''
if "static noinline int armer_do_newfstatat_empty" not in source:
    if is_618_stat and source.count(old_syscall_618) == 1:
        source = source.replace(old_syscall_618, helpers + replacement_618, 1)
    elif source.count(old_syscall_612) == 1:
        source = source.replace(old_syscall_612, helpers + replacement_612, 1)
    else:
        raise SystemExit("Could not locate guarded newfstatat insertion point")
elif "error = armer_do_newfstatat_name(dfd, name, statbuf, statx_flags);" not in source:
    raise SystemExit("Found incomplete newfstatat helper patch")
path.write_text(source)
PY

python3 - "$kernel_root" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])

def include(source, names, path):
    for name in names:
        line = f"#include <linux/{name}>"
        if not re.search(rf"^{re.escape(line)}\s*$", source, re.M):
            source, count = re.subn(r"(#include <linux/[^>]+>\n)",
                                    lambda m: m.group(1) + line + "\n", source, count=1)
            if count != 1:
                raise SystemExit(f"Could not add {name} include to {path}")
    return source

def function_span(source, name):
    match = re.search(rf"(?:static\s+)?(?:int|ssize_t|void)\s+{name}\s*\([^;]*?\)\s*\{{", source, re.S)
    if not match:
        raise SystemExit(f"Could not locate {name}")
    depth = 1
    pos = match.end()
    while pos < len(source) and depth:
        if source[pos] == "{":
            depth += 1
        elif source[pos] == "}":
            depth -= 1
        pos += 1
    if depth:
        raise SystemExit(f"Could not locate end of {name}")
    return match.start(), pos

def add_helper(source, marker, helper, anchor, path):
    if marker not in source:
        if source.count(anchor) != 1:
            raise SystemExit(f"Could not locate helper insertion point in {path}")
        source = source.replace(anchor, helper + "\n\n" + anchor, 1)
    return source

# Add built-in Pixel hardware presentation.
hw_path = root / "kernel/armer_pixel_hw.c"
hw_source = r'''#include <linux/cpufreq.h>
#include <linux/cpumask.h>
#include <linux/percpu.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/sys_soc.h>
#include <linux/slab.h>
#include <linux/thermal.h>
#include <linux/jiffies.h>
#include <linux/err.h>
#include <linux/version.h>
#include <linux/of.h>
#include <linux/string.h>
#include <linux/armer_vfs_rules.h>

static char armer_dt_soc_model[64] = "Tensor G4";
static char armer_dt_soc_machine[96] = "Google Tensor G4";
static char armer_dt_soc_family[32] = "Tensor";
static char armer_dt_soc_id[32] = "GS401";
static char armer_dt_soc_serial[32] = "0000000039ad8c54";

static bool armer_extract_conf_val(const char *conf, size_t conf_len, const char *key,
				   char *out, size_t out_sz)
{
	size_t klen = strlen(key);
	const char *p = conf;
	const char *end = conf + conf_len;

	while (p < end) {
		const char *line_end = p;
		size_t llen;

		while (line_end < end && *line_end != '\n' && *line_end != '\0')
			line_end++;
		llen = (size_t)(line_end - p);
		if (llen > klen + 1 && !memcmp(p, key, klen) && p[klen] == '=') {
			const char *v = p + klen + 1;
			size_t vlen = (size_t)(line_end - v);

			while (vlen > 0 && (v[vlen - 1] == '\r' || v[vlen - 1] == ' ' || v[vlen - 1] == '\t'))
				vlen--;
			if (vlen >= 2 && ((v[0] == '\'' && v[vlen - 1] == '\'') ||
					  (v[0] == '"' && v[vlen - 1] == '"'))) {
				v++;
				vlen -= 2;
			}
			if (vlen > 0) {
				size_t copy = min_t(size_t, vlen, out_sz - 1);

				memcpy(out, v, copy);
				out[copy] = '\0';
				return true;
			}
		}
		p = line_end + 1;
	}
	return false;
}

static void __init armer_parse_profile_soc(void)
{
#ifdef CONFIG_OF
	struct device_node *np;
	const char *conf;
	int len = 0;
	char mfr[32] = "Google";
	char plat[32] = "";
	char model[64] = "";

	np = of_find_node_by_path("/chosen");
	if (!np)
		return;
	conf = of_get_property(np, "armer,profile-conf", &len);
	if (conf && len > 0) {
		armer_extract_conf_val(conf, (size_t)len, "ARMER_SOC_MANUFACTURER", mfr, sizeof(mfr));
		armer_extract_conf_val(conf, (size_t)len, "ARMER_PLATFORM", plat, sizeof(plat));
		if (armer_extract_conf_val(conf, (size_t)len, "ARMER_SOC_MODEL", model, sizeof(model)))
			strscpy(armer_dt_soc_model, model, sizeof(armer_dt_soc_model));
		if (strstr(armer_dt_soc_model, "Tensor"))
			strscpy(armer_dt_soc_family, "Tensor", sizeof(armer_dt_soc_family));
		else if (strstr(armer_dt_soc_model, "Snapdragon"))
			strscpy(armer_dt_soc_family, "Snapdragon", sizeof(armer_dt_soc_family));
		else if (strstr(armer_dt_soc_model, "Exynos"))
			strscpy(armer_dt_soc_family, "Exynos", sizeof(armer_dt_soc_family));
		else if (strstr(armer_dt_soc_model, "Dimensity"))
			strscpy(armer_dt_soc_family, "Dimensity", sizeof(armer_dt_soc_family));
		else if (mfr[0])
			strscpy(armer_dt_soc_family, mfr, sizeof(armer_dt_soc_family));
		if (mfr[0] && strncmp(armer_dt_soc_model, mfr, strlen(mfr)))
			snprintf(armer_dt_soc_machine, sizeof(armer_dt_soc_machine), "%s %s", mfr, armer_dt_soc_model);
		else
			strscpy(armer_dt_soc_machine, armer_dt_soc_model, sizeof(armer_dt_soc_machine));
		if (!strcmp(plat, "malibu") || !strncmp(armer_dt_soc_model, "Tensor G6", 9))
			strscpy(armer_dt_soc_id, "GS601", sizeof(armer_dt_soc_id));
		else if (!strcmp(plat, "laguna") || !strncmp(armer_dt_soc_model, "Tensor G5", 9))
			strscpy(armer_dt_soc_id, "GS501", sizeof(armer_dt_soc_id));
		else if (!strcmp(plat, "zumapro") || !strncmp(armer_dt_soc_model, "Tensor G4", 9))
			strscpy(armer_dt_soc_id, "GS401", sizeof(armer_dt_soc_id));
		else if (!strcmp(plat, "zuma") || !strncmp(armer_dt_soc_model, "Tensor G3", 9))
			strscpy(armer_dt_soc_id, "GS301", sizeof(armer_dt_soc_id));
		else if (!strcmp(plat, "gs201") || !strncmp(armer_dt_soc_model, "Tensor G2", 9))
			strscpy(armer_dt_soc_id, "GS201", sizeof(armer_dt_soc_id));
		else if (!strcmp(plat, "gs101") || !strcmp(armer_dt_soc_model, "Tensor"))
			strscpy(armer_dt_soc_id, "GS101", sizeof(armer_dt_soc_id));
		else if (plat[0])
			strscpy(armer_dt_soc_id, plat, sizeof(armer_dt_soc_id));
	}
	conf = of_get_property(np, "bootargs", &len);
	if (conf && len > 0) {
		const char *s = strnstr(conf, "androidboot.serialno=", (size_t)len);

		if (s) {
			char ser[9];
			size_t n = 0;

			s += 21;
			while (n < 8 && (s - conf) < len && *s && *s != ' ' && *s != '\t' && *s != '\n') {
				char ch = *s++;

				if (ch >= 'A' && ch <= 'F')
					ch = (char)(ch - 'A' + 'a');
				ser[n++] = ch;
			}
			if (n > 0) {
				ser[n] = '\0';
				snprintf(armer_dt_soc_serial, sizeof(armer_dt_soc_serial), "00000000%s", ser);
			}
		}
	}
	of_node_put(np);
#endif
}

const char *armer_soc_model_name(void)
{
	return armer_dt_soc_model;
}

static struct cpufreq_frequency_table armer_little_freqs[] = {
	{ .frequency = 820000 }, { .frequency = 955000 },
	{ .frequency = 1098000 }, { .frequency = 1197000 },
	{ .frequency = 1328000 }, { .frequency = 1425000 },
	{ .frequency = 1548000 }, { .frequency = 1696000 },
	{ .frequency = 1849000 }, { .frequency = 1950000 },
	{ .frequency = CPUFREQ_TABLE_END },
};

static struct cpufreq_frequency_table armer_big_freqs[] = {
	{ .frequency = 946000 }, { .frequency = 1197000 },
	{ .frequency = 1425000 }, { .frequency = 1696000 },
	{ .frequency = 1950000 }, { .frequency = 2245000 },
	{ .frequency = 2556000 }, { .frequency = 2850000 },
	{ .frequency = 3105000 }, { .frequency = CPUFREQ_TABLE_END },
};

static struct cpufreq_frequency_table armer_mid_freqs[] = {
	{ .frequency = 946000 }, { .frequency = 1197000 },
	{ .frequency = 1425000 }, { .frequency = 1696000 },
	{ .frequency = 1950000 }, { .frequency = 2245000 },
	{ .frequency = 2401000 }, { .frequency = 2600000 },
	{ .frequency = CPUFREQ_TABLE_END },
};

static DEFINE_PER_CPU(unsigned int, armer_cpu_freq);

static int armer_cpufreq_init(struct cpufreq_policy *policy)
{
	struct cpufreq_frequency_table *table;
	unsigned int ncpus = num_possible_cpus();
	unsigned int start, end, cpu;

	if (ncpus >= 8) {
		if (policy->cpu < 4) {
			table = armer_little_freqs;
			start = 0;
			end = 4;
		} else if (policy->cpu < 7) {
			table = armer_mid_freqs;
			start = 4;
			end = 7;
		} else {
			table = armer_big_freqs;
			start = 7;
			end = ncpus;
		}
	} else if (ncpus == 4) {
		if (policy->cpu < 2) {
			table = armer_little_freqs;
			start = 0;
			end = 2;
		} else if (policy->cpu == 2) {
			table = armer_mid_freqs;
			start = 2;
			end = 3;
		} else {
			table = armer_big_freqs;
			start = 3;
			end = 4;
		}
	} else if (ncpus >= 2 && policy->cpu < ncpus / 2) {
		table = armer_little_freqs;
		start = 0;
		end = ncpus / 2;
	} else {
		table = armer_big_freqs;
		start = ncpus >= 2 ? ncpus / 2 : 0;
		end = ncpus;
	}
	for (cpu = start; cpu < end; cpu++) {
		if (cpu_possible(cpu)) {
			cpumask_set_cpu(cpu, policy->cpus);
			per_cpu(armer_cpu_freq, cpu) = table[3].frequency;
		}
	}
	policy->freq_table = table;
	policy->cpuinfo.transition_latency = 50000;
	return 0;
}

static int armer_cpufreq_target_index(struct cpufreq_policy *policy,
				      unsigned int index)
{
	unsigned int cpu;
	unsigned int freq = policy->freq_table[index].frequency;

	for_each_cpu(cpu, policy->cpus)
		per_cpu(armer_cpu_freq, cpu) = freq;
	return 0;
}

static unsigned int armer_cpufreq_get(unsigned int cpu)
{
	return per_cpu(armer_cpu_freq, cpu) ?: 1425000;
}

static struct cpufreq_driver armer_cpufreq_driver = {
	.name = "gs-cpufreq",
	.flags = CPUFREQ_CONST_LOOPS,
	.verify = cpufreq_generic_frequency_table_verify,
	.target_index = armer_cpufreq_target_index,
	.get = armer_cpufreq_get,
	.init = armer_cpufreq_init,
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 13, 0)
	.attr = cpufreq_generic_attr,
#endif
};

static const struct armer_thermal_spec {
	int id;
	const char *name;
	int base_mc;
	int step_mc;
} armer_thermal_specs[] = {
	{ 0, "BIG", 39200, 120 }, { 1, "MID", 37100, 90 },
	{ 2, "LITTLE", 35400, 70 }, { 3, "G3D", 37800, 110 },
	{ 4, "TPU", 34900, 60 }, { 5, "ISP", 34200, 50 },
	{ 6, "battery", 31200, 30 }, { 7, "quiet_therm", 32400, 40 },
	{ 8, "neutral_therm", 33100, 40 }, { 9, "disp_therm", 33800, 50 },
};

static int armer_thermal_get_temp(struct thermal_zone_device *tz, int *temp)
{
	const struct armer_thermal_spec *s = thermal_zone_device_priv(tz);
	unsigned long phase = ((jiffies / (HZ * 4UL)) + (unsigned long)s->id * 5UL) % 16UL;
	unsigned long wave = phase <= 8UL ? phase : 16UL - phase;

	*temp = s->base_mc + (int)wave * s->step_mc;
	return 0;
}

static const struct thermal_zone_device_ops armer_thermal_ops = {
	.get_temp = armer_thermal_get_temp,
};

static const struct thermal_trip armer_trip = {
	.temperature = 95000,
	.hysteresis = 2000,
	.type = THERMAL_TRIP_PASSIVE,
};

static int __init armer_register_cpufreq(void)
{
	return cpufreq_register_driver(&armer_cpufreq_driver);
}

static int __init armer_register_soc(void)
{
	struct soc_device_attribute *attr;
	struct soc_device *soc;

	attr = kzalloc(sizeof(*attr), GFP_KERNEL);
	if (!attr)
		return -ENOMEM;
	attr->machine = armer_dt_soc_machine;
	attr->family = armer_dt_soc_family;
	attr->soc_id = armer_dt_soc_id;
	attr->revision = "1.0";
	attr->serial_number = armer_dt_soc_serial;
	soc = soc_device_register(attr);
	if (IS_ERR(soc)) {
		kfree(attr);
		return PTR_ERR(soc);
	}
	return 0;
}

static int __init armer_register_thermal(void)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(armer_thermal_specs); i++) {
		const struct armer_thermal_spec *s = &armer_thermal_specs[i];
		struct thermal_zone_device *tz;

		if (!strcmp(s->name, "battery") &&
		    !IS_ERR(thermal_zone_get_zone_by_name("battery")))
			continue;
		tz = thermal_zone_device_register_with_trips(s->name, &armer_trip, 1,
							      (void *)s,
							      &armer_thermal_ops,
							      NULL, 0, 0);
		if (!IS_ERR(tz))
			thermal_zone_device_enable(tz);
	}
	return 0;
}

static int __init armer_pixel_hw_init(void)
{
	int ret;

	armer_parse_profile_soc();
	ret = armer_register_cpufreq();
	if (ret)
		pr_warn("armer: cpufreq registration failed: %d\n", ret);
	ret = armer_register_soc();
	if (ret)
		pr_warn("armer: soc registration failed: %d\n", ret);
	ret = armer_register_thermal();
	if (ret)
		pr_warn("armer: thermal registration failed: %d\n", ret);
	return 0;
}
late_initcall(armer_pixel_hw_init);
'''
if not hw_path.exists() or hw_path.read_text() != hw_source:
    hw_path.write_text(hw_source)
mk = root / "kernel/Makefile"
mk_text = mk.read_text()
if "obj-y += armer_pixel_hw.o" not in mk_text.splitlines():
    mk.write_text(mk_text.rstrip() + "\nobj-y += armer_pixel_hw.o\n")

# Rewrite map paths in proc map listings for app processes.
mmu = root / "fs/proc/task_mmu.c"
src = include(mmu.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h", "dcache.h"), mmu)
start, end = function_span(src, "show_map_vma")
body = src[start:end]
call = 'seq_path(m, path, "\\n");'
path_arg = "path"
if call not in body:
    call = 'seq_path(m, file_user_path(file), "\\n");'
    path_arg = "file_user_path(file)"
if call not in body:
    call = 'seq_file_path(m, file, "\\n");'
    path_arg = "&file->f_path"
wrapped = f'''if (current_uid().val >= 10000) {{
		char armer_pathbuf[256];
		char armer_rep[ARMER_RULE_STR];
		char *armer_p = d_path({path_arg}, armer_pathbuf, sizeof(armer_pathbuf));

		if (!IS_ERR(armer_p) &&
		    armer_vfs_rewrite_map(armer_p, armer_rep, sizeof(armer_rep)))
			seq_puts(m, armer_rep);
		else
			{call}
	}} else {{
		{call}
	}}'''
prev_wrapped = f'''if (current_uid().val >= 10000) {{
		char armer_pathbuf[256];
		char *armer_p = d_path({path_arg}, armer_pathbuf, sizeof(armer_pathbuf));
		const char *armer_rep = NULL;

		if (!IS_ERR(armer_p))
			armer_rep = armer_vfs_rewrite_map(armer_p);
		if (armer_rep)
			seq_puts(m, armer_rep);
		else
			{call}
	}} else {{
		{call}
	}}'''
if wrapped not in body:
    if prev_wrapped in body:
        body = body.replace(prev_wrapped, wrapped, 1)
    elif body.count(call) == 1:
        body = body.replace(call, wrapped, 1)
    else:
        raise SystemExit("Could not locate supported path call in show_map_vma")
    src = src[:start] + body + src[end:]
if "static int show_numa_map(" in src:
    start, end = function_span(src, "show_numa_map")
    body = src[start:end]
    numa_call = 'seq_path(m, file_user_path(file), "\\n\\t= ");'
    numa_wrapped = f'''if (current_uid().val >= 10000) {{
		char armer_pathbuf[256];
		char armer_rep[ARMER_RULE_STR];
		char *armer_p = d_path(file_user_path(file), armer_pathbuf, sizeof(armer_pathbuf));

		if (!IS_ERR(armer_p) &&
		    armer_vfs_rewrite_map(armer_p, armer_rep, sizeof(armer_rep)))
			seq_puts(m, armer_rep);
		else
			{numa_call}
	}} else {{
		{numa_call}
	}}'''
    prev_numa_wrapped = f'''if (current_uid().val >= 10000) {{
		char armer_pathbuf[256];
		char *armer_p = d_path(file_user_path(file), armer_pathbuf, sizeof(armer_pathbuf));
		const char *armer_rep = NULL;

		if (!IS_ERR(armer_p))
			armer_rep = armer_vfs_rewrite_map(armer_p);
		if (armer_rep)
			seq_puts(m, armer_rep);
		else
			{numa_call}
	}} else {{
		{numa_call}
	}}'''
    if numa_wrapped not in body:
        if prev_numa_wrapped in body:
            body = body.replace(prev_numa_wrapped, numa_wrapped, 1)
            src = src[:start] + body + src[end:]
        elif body.count(numa_call) == 1:
            body = body.replace(numa_call, numa_wrapped, 1)
            src = src[:start] + body + src[end:]
mmu.write_text(src)

# Give the primary display connector its panel bus name.
drm = root / "drivers/gpu/drm/virtio/virtgpu_display.c"
src = drm.read_text()
start, end = function_span(src, "virtio_gpu_display_create") if re.search(r"virtio_gpu_display_create\s*\(", src) else (0, len(src))
body = src[start:end]
body, count = re.subn(r"(drm_connector_init\s*\([^;]*?,\s*)DRM_MODE_CONNECTOR_[A-Z0-9_]+", r"\1DRM_MODE_CONNECTOR_DSI", body, count=1, flags=re.S)
if count == 0 and "DRM_MODE_CONNECTOR_DSI" not in body:
    raise SystemExit("Could not locate connector type in virtgpu_display.c")
src = src[:start] + body + src[end:]
drm.write_text(src)

# IRQ display names shown to app processes.
irq = root / "kernel/irq/proc.c"
src = include(irq.read_text(), ("cred.h", "uidgid.h", "string.h"), irq)
irq_helper = r'''static const char *armer_irq_display_name(const char *name)
{
	if (!name || current_uid().val < 10000)
		return name;
	if (!strcmp(name, "uart-pl011") || strstr(name, "pl011")) return "10870000.uart";
	if (!strcmp(name, "goldfish_pipe")) return "14520000.gsc";
	if (!strcmp(name, "goldfish_battery") || strstr(name, ".battery")) return "max77759-fg";
	if (!strcmp(name, "goldfish_rtc") || !strcmp(name, "goldfish-rtc") || strstr(name, ".rtc")) return "10060000.rtc";
	if (strstr(name, "goldfish")) return "14520000.gsc";
	if (!strcmp(name, "virtio0")) return "14520000.pcie";
	if (!strcmp(name, "virtio1")) return "13200000.ufshcd";
	if (!strcmp(name, "virtio2")) return "13200000.ufshcd";
	if (!strcmp(name, "virtio3")) return "1c500000.mali";
	if (!strcmp(name, "virtio4")) return "10880000.i2c";
	if (!strcmp(name, "virtio5")) return "fts_ts";
	if (!strcmp(name, "virtio6")) return "wlan0";
	if (!strcmp(name, "virtio7")) return "14530000.pcie";
	if (!strcmp(name, "virtio8")) return "175b0000.audiobox";
	if (!strcmp(name, "virtio9")) return "max77759-irq";
	if (strstr(name, "hwsim")) return "wlan0";
	if (!strncmp(name, "virtio", 6) || strstr(name, "virtio")) return "10890000.soc-irq";
	return name;
}'''
if "static const char *armer_irq_display_name(" not in src:
    irq_anchor = re.search(r"(?:static\s+)?int\s+show_interrupts\s*\(", src)
    if not irq_anchor:
        raise SystemExit(f"Could not locate show_interrupts in {irq}")
    src = src[:irq_anchor.start()] + irq_helper + "\n\n" + src[irq_anchor.start():]
start, end = function_span(src, "show_interrupts")
body = src[start:end]
body = re.sub(r"(?<!armer_irq_display_name\()action->name",
              "armer_irq_display_name(action->name)", body)
src = src[:start] + body + src[end:]
irq.write_text(src)

# Character and block device names.
chrdev = root / "fs/char_dev.c"
src = include(chrdev.read_text(), ("cred.h", "uidgid.h", "string.h"), chrdev)
chr_helper = r'''static const char *armer_chrdev_display_name(const char *name)
{
	if (current_uid().val >= 10000 && name) {
		if (!strcmp(name, "ttyAMA")) return "ttySAC";
		if (!strcmp(name, "virtio-portsdev")) return "ttyGS";
		if (!strcmp(name, "vfio")) return NULL;
	}
	return name;
}'''
if 'if (!strcmp(name, "vfio")) return NULL;' not in src:
    legacy_chr_helper = r'''static const char *armer_chrdev_display_name(const char *name)
{
	if (current_uid().val >= 10000 && name) {
		if (!strcmp(name, "ttyAMA")) return "ttySAC";
		if (!strcmp(name, "virtio-portsdev")) return "ttyGS";
	}
	return name;
}'''
    if legacy_chr_helper in src:
        src = src.replace(legacy_chr_helper, chr_helper, 1)
    else:
        chr_start, _ = function_span(src, "chrdev_show")
        src = src[:chr_start] + chr_helper + "\n\n" + src[chr_start:]
start, end = function_span(src, "chrdev_show")
body = src[start:end]
if "const char *armer_cname =" not in body:
    chr_old_1 = '\t\tif (cd->major == offset)\n\t\t\tseq_printf(f, "%3d %s\\n", cd->major, cd->name);'
    chr_old_2 = '\t\tif (cd->major == offset)\n\t\t\tseq_printf(f, "%3d %s\\n", cd->major, armer_chrdev_display_name(cd->name));'
    chr_new = '\t\tif (cd->major == offset) {\n\t\t\tconst char *armer_cname = armer_chrdev_display_name(cd->name);\n\t\t\tif (armer_cname)\n\t\t\t\tseq_printf(f, "%3d %s\\n", cd->major, armer_cname);\n\t\t}'
    if chr_old_1 in body:
        body = body.replace(chr_old_1, chr_new, 1)
    elif chr_old_2 in body:
        body = body.replace(chr_old_2, chr_new, 1)
    else:
        raise SystemExit("Could not locate chrdev seq_printf in chrdev_show")
src = src[:start] + body + src[end:]
chrdev.write_text(src)

genhd = root / "block/genhd.c"
src = include(genhd.read_text(), ("cred.h", "uidgid.h", "string.h"), genhd)
blk_helper = r'''static const char *armer_blkdev_display_name(const char *name)
{
	if (current_uid().val >= 10000 && name && !strcmp(name, "virtblk"))
		return NULL;
	return name;
}

static unsigned int armer_bdev_major(struct block_device *bdev)
{
	if (current_uid().val >= 10000 && bdev && bdev->bd_disk &&
	    bdev->bd_disk->disk_name[0] == 'v' && bdev->bd_disk->disk_name[1] == 'd' &&
	    bdev->bd_disk->disk_name[2] >= 'a' && bdev->bd_disk->disk_name[2] <= 'z')
		return 8;
	return MAJOR(bdev->bd_dev);
}

static void armer_format_bdev_name(struct block_device *bdev, char *buf, size_t sz)
{
	snprintf(buf, sz, "%pg", bdev);
	if (current_uid().val >= 10000 && buf[0] == 'v' && buf[1] == 'd' &&
	    buf[2] >= 'a' && buf[2] <= 'z')
		buf[0] = 's';
}'''
if 'if (current_uid().val >= 10000 && name && !strcmp(name, "virtblk"))\n\t\treturn NULL;' not in src:
    prev_blk_fn = 'static const char *armer_blkdev_display_name(const char *name)\n{\n\tif (current_uid().val >= 10000 && name && !strcmp(name, "virtblk"))\n\t\treturn "sd";\n\treturn name;\n}'
    new_blk_fn = 'static const char *armer_blkdev_display_name(const char *name)\n{\n\tif (current_uid().val >= 10000 && name && !strcmp(name, "virtblk"))\n\t\treturn NULL;\n\treturn name;\n}'
    if prev_blk_fn in src:
        src = src.replace(prev_blk_fn, new_blk_fn, 1)
    if "static unsigned int armer_bdev_major(" not in src:
        if new_blk_fn in src:
            src = src.replace(new_blk_fn, blk_helper, 1)
        else:
            blk_start, _ = function_span(src, "blkdev_show")
            src = src[:blk_start] + blk_helper + "\n\n" + src[blk_start:]
start, end = function_span(src, "blkdev_show")
body = src[start:end]
if "const char *armer_bname =" not in body:
    blk_old_1 = '\t\tif (dp->major == offset)\n\t\t\tseq_printf(seqf, "%3d %s\\n", dp->major, dp->name);'
    blk_old_2 = '\t\tif (dp->major == offset)\n\t\t\tseq_printf(seqf, "%3d %s\\n", dp->major, armer_blkdev_display_name(dp->name));'
    blk_new = '\t\tif (dp->major == offset) {\n\t\t\tconst char *armer_bname = armer_blkdev_display_name(dp->name);\n\t\t\tif (armer_bname)\n\t\t\t\tseq_printf(seqf, "%3d %s\\n", dp->major, armer_bname);\n\t\t}'
    if blk_old_1 in body:
        body = body.replace(blk_old_1, blk_new, 1)
    elif blk_old_2 in body:
        body = body.replace(blk_old_2, blk_new, 1)
    else:
        raise SystemExit("Could not locate block seq_printf in blkdev_show")
src = src[:start] + body + src[end:]
start, end = function_span(src, "show_partition")
body = src[start:end]
if "armer_format_bdev_name(" not in body:
    part_old = '''\t\tseq_printf(seqf, "%4d  %7d %10llu %pg\\n",
\t\t\t   MAJOR(part->bd_dev), MINOR(part->bd_dev),
\t\t\t   bdev_nr_sectors(part) >> 1, part);'''
    part_new = '''\t\t{
\t\t\tchar armer_bname[32];

\t\t\tarmer_format_bdev_name(part, armer_bname, sizeof(armer_bname));
\t\t\tseq_printf(seqf, "%4d  %7d %10llu %s\\n",
\t\t\t\t   armer_bdev_major(part), MINOR(part->bd_dev),
\t\t\t\t   bdev_nr_sectors(part) >> 1, armer_bname);
\t\t}'''
    if body.count(part_old) != 1:
        raise SystemExit("Could not locate partition format call in show_partition")
    body = body.replace(part_old, part_new, 1)
    src = src[:start] + body + src[end:]
start, end = function_span(src, "diskstats_show")
body = src[start:end]
if "armer_format_bdev_name(" not in body:
    ds_618_old = '''\t\tseq_put_decimal_ull_width(seqf, "",  MAJOR(hd->bd_dev), 4);
\t\tseq_put_decimal_ull_width(seqf, " ", MINOR(hd->bd_dev), 7);
\t\tseq_printf(seqf, " %pg", hd);'''
    ds_618_new = '''\t\t{
\t\t\tchar armer_bname[32];

\t\t\tarmer_format_bdev_name(hd, armer_bname, sizeof(armer_bname));
\t\t\tseq_put_decimal_ull_width(seqf, "",  armer_bdev_major(hd), 4);
\t\t\tseq_put_decimal_ull_width(seqf, " ", MINOR(hd->bd_dev), 7);
\t\t\tseq_printf(seqf, " %s", armer_bname);
\t\t}'''
    ds_612_old = '''\t\tseq_printf(seqf, "%4d %7d %pg "'''
    ds_612_args_old = '''\t\t\t   MAJOR(hd->bd_dev), MINOR(hd->bd_dev), hd,'''
    if body.count(ds_618_old) == 1:
        body = body.replace(ds_618_old, ds_618_new, 1)
    elif body.count(ds_612_old) == 1 and body.count(ds_612_args_old) == 1:
        body = body.replace(
            ds_612_old,
            '\t\t{\n\t\t\tchar armer_bname[32];\n\t\t\tarmer_format_bdev_name(hd, armer_bname, sizeof(armer_bname));\n\t\t\tseq_printf(seqf, "%4d %7d %s "',
            1,
        )
        body = body.replace(
            ds_612_args_old,
            '\t\t\t   armer_bdev_major(hd), MINOR(hd->bd_dev), armer_bname,',
            1,
        )
        # close the inner block right after the seq_printf statement
        m_end = re.search(r"armer_bdev_major\(hd\).*?;\n", body, re.S)
        if not m_end:
            raise SystemExit("Could not locate end of 6.12 diskstats seq_printf")
        body = body[:m_end.end()] + "\t\t}\n" + body[m_end.end():]
    else:
        raise SystemExit("Could not locate diskstats output in diskstats_show")
    src = src[:start] + body + src[end:]
genhd.write_text(src)

# Hide cellular Ethernet ARP/neighbor entries for rmnet* from app UIDs (>= 10000);
# stock cellular interfaces use raw-IP/NOARP and do not populate ARP or ip neigh.
arp_c = root / "net/ipv4/arp.c"
if arp_c.exists():
    src = include(arp_c.read_text(), ("cred.h", "uidgid.h", "string.h"), arp_c)
    start, end = function_span(src, "arp_format_neigh_entry")
    body = src[start:end]
    if 'strncmp(dev->name, "rmnet", 5)' not in body:
        arp_old = "\tstruct net_device *dev = n->dev;\n\tint hatype = dev->type;\n"
        arp_new = (
            "\tstruct net_device *dev = n->dev;\n"
            "\tint hatype = dev->type;\n\n"
            '\tif (current_uid().val >= 10000 && dev && !strncmp(dev->name, "rmnet", 5))\n'
            "\t\treturn;\n"
        )
        if body.count(arp_old) != 1:
            raise SystemExit("Could not locate dev init in arp_format_neigh_entry")
        body = body.replace(arp_old, arp_new, 1)
        src = src[:start] + body + src[end:]
    arp_c.write_text(src)

neigh_c = root / "net/core/neighbour.c"
if neigh_c.exists():
    src = include(neigh_c.read_text(), ("cred.h", "uidgid.h", "string.h"), neigh_c)
    for fn_name in ("neigh_dump_table", "pneigh_dump_table"):
        start, end = function_span(src, fn_name)
        body = src[start:end]
        if 'strncmp(n->dev->name, "rmnet", 5)' not in body:
            nd_old = (
                "\t\t\tif (neigh_ifindex_filtered(n->dev, filter->dev_idx) ||\n"
                "\t\t\t    neigh_master_filtered(n->dev, filter->master_idx))\n"
                "\t\t\t\tgoto next;\n"
            )
            nd_new = (
                nd_old
                + '\t\t\tif (current_uid().val >= 10000 && n->dev && !strncmp(n->dev->name, "rmnet", 5))\n'
                + "\t\t\t\tgoto next;\n"
            )
            if body.count(nd_old) != 1:
                raise SystemExit(f"Could not locate filter check in {fn_name}")
            body = body.replace(nd_old, nd_new, 1)
            src = src[:start] + body + src[end:]
    neigh_c.write_text(src)

# Mount source naming and /tmp mount filtering.
ns = root / "fs/proc_namespace.c"
src = include(ns.read_text(), ("cred.h", "uidgid.h", "string.h", "dcache.h", "magic.h"), ns)
mount_helper = r'''static void armer_mangle_devname(struct seq_file *m, const char *devname)
{
	if (current_uid().val >= 10000 && devname &&
	    !strncmp(devname, "/dev/block/vd", 13)) {
		char armer_dev[64];

		snprintf(armer_dev, sizeof(armer_dev), "/dev/block/sd%s", devname + 13);
		mangle(m, armer_dev);
		return;
	}
	mangle(m, devname ? devname : "none");
}

static bool armer_hide_mount_entry(struct path *mnt_path, struct super_block *sb)
{
	if (current_uid().val >= 10000 && sb && sb->s_magic == TMPFS_MAGIC) {
		char mp[32];
		char *p = d_path(mnt_path, mp, sizeof(mp));

		if (!IS_ERR(p) && !strcmp(p, "/tmp"))
			return true;
	}
	return false;
}'''
if "static bool armer_hide_mount_entry(" not in src:
    legacy_mount_helper = r'''static void armer_mangle_devname(struct seq_file *m, const char *devname)
{
	if (current_uid().val >= 10000 && devname &&
	    !strncmp(devname, "/dev/block/vd", 13)) {
		char armer_dev[64];

		snprintf(armer_dev, sizeof(armer_dev), "/dev/block/sd%s", devname + 13);
		mangle(m, armer_dev);
		return;
	}
	mangle(m, devname ? devname : "none");
}'''
    if legacy_mount_helper in src:
        src = src.replace(legacy_mount_helper, mount_helper, 1)
    else:
        helper_anchor, _ = function_span(src, "show_vfsmnt")
        src = src[:helper_anchor] + mount_helper + "\n\n" + src[helper_anchor:]
old = 'mangle(m, r->mnt_devname ? r->mnt_devname : "none");'
wrapped = 'armer_mangle_devname(m, r->mnt_devname ? r->mnt_devname : "none");'
old_vfsstat = 'mangle(m, r->mnt_devname);'
wrapped_vfsstat = 'armer_mangle_devname(m, r->mnt_devname);'
previous_mountinfo = '''if (current_uid().val >= 10000 && r->mnt_devname &&
	    !strncmp(r->mnt_devname, "/dev/block/vd", 13)) {
		char armer_dev[64];

		snprintf(armer_dev, sizeof(armer_dev), "/dev/block/sd%s", r->mnt_devname + 13);
		mangle(m, armer_dev);
	} else {
		mangle(m, r->mnt_devname ? r->mnt_devname : "none");
	}'''
for function in ("show_vfsmnt", "show_mountinfo", "show_vfsstat"):
    start, end = function_span(src, function)
    body = src[start:end]
    if "armer_hide_mount_entry(" not in body:
        err_anchor = "\tint err;\n"
        if body.count(err_anchor) != 1:
            raise SystemExit(f"Could not locate err decl in {function}")
        body = body.replace(
            err_anchor,
            err_anchor + "\n\tif (armer_hide_mount_entry(&mnt_path, sb))\n\t\treturn 0;\n",
            1,
        )
    if wrapped not in body and wrapped_vfsstat not in body:
        if body.count(old) == 1:
            body = body.replace(old, wrapped, 1)
        elif body.count(old_vfsstat) == 1:
            body = body.replace(old_vfsstat, wrapped_vfsstat, 1)
        elif function == "show_mountinfo" and body.count(previous_mountinfo) == 1:
            body = body.replace(previous_mountinfo, wrapped, 1)
        else:
            raise SystemExit(f"Could not locate mount device formatting in {function}")
    if function == "show_mountinfo" and "MAJOR(sb->s_dev) == 254" not in body:
        maj_old = "\tseq_printf(m, \"%i %i %u:%u \", r->mnt_id, r->mnt_parent->mnt_id,\n\t\t   MAJOR(sb->s_dev), MINOR(sb->s_dev));"
        maj_new = "\tseq_printf(m, \"%i %i %u:%u \", r->mnt_id, r->mnt_parent->mnt_id,\n\t\t   (current_uid().val >= 10000 && MAJOR(sb->s_dev) == 254) ? 8U : MAJOR(sb->s_dev),\n\t\t   MINOR(sb->s_dev));"
        if body.count(maj_old) != 1:
            raise SystemExit("Could not locate MAJOR(sb->s_dev) in show_mountinfo")
        body = body.replace(maj_old, maj_new, 1)
    src = src[:start] + body + src[end:]
ns.write_text(src)

# Adjust device attribute payloads for app processes.
core = root / "drivers/base/core.c"
src = include(core.read_text(), ("cred.h", "uidgid.h", "string.h"), core)
start, end = function_span(src, "uevent_show")
body = src[start:end]
if 'strstr(buf, "DRIVER=virtio_net")' not in body:
    if "OF_FULLNAME=/i2c@10880000/max77759@36" in body:
        old_tail = 'OF_COMPATIBLE_N=1\\nMODALIAS=of:NmaliT(null)Carm,mali-valhall\\n");'
        new_tail = (
            'OF_COMPATIBLE_N=1\\nMODALIAS=of:NmaliT(null)Carm,mali-valhall\\n");\n'
            '\t\telse if (strstr(buf, "DRIVER=virtio_net") || strstr(buf, "virtio:d00000001"))\n'
            '\t\t\tretval = sysfs_emit(buf, "DRIVER=cpif\\nMODALIAS=pci:v0000144Dd0000A5A5sv0000144Dsd00000001bc0Dsc80i00\\n");\n'
            '\t\telse if (strstr(buf, "DRIVER=virtio_input") || strstr(buf, "virtio:d00000012"))\n'
            '\t\t\tretval = sysfs_emit(buf, "DRIVER=fts\\nMODALIAS=spi:fts\\n");\n'
            '\t\telse if (strstr(buf, "DRIVER=virtio") || strstr(buf, "MODALIAS=virtio:"))\n'
            '\t\t\tretval = sysfs_emit(buf, "DRIVER=exynos-soc\\nMODALIAS=of:NsocT(null)Cgoogle,soc\\n");'
        )
        m_var = re.search(r"(\w+)\s*=\s*sysfs_emit\(buf,\s*\"DRIVER=mali", body)
        if m_var:
            new_tail = new_tail.replace("retval", m_var.group(1))
        if body.count(old_tail) != 1:
            raise SystemExit("Could not extend uevent_show patch")
        body = body.replace(old_tail, new_tail, 1)
    else:
        cleanup = re.search(r"kfree\s*\(\s*env\s*\)\s*;\s*return\s+(\w+)\s*;", body)
        if not cleanup:
            raise SystemExit("Could not locate uevent cleanup in uevent_show")
        retvar = cleanup.group(1)
        uevent_patch = f'''kfree(env);
	if (current_uid().val >= 10000 && {retvar} > 0) {{
		buf[min_t(size_t, {retvar}, PAGE_SIZE - 1)] = '\\0';
		if (strstr(buf, "goldfish-battery"))
			{retvar} = sysfs_emit(buf, "DRIVER=max77759-fg\\nOF_NAME=max77759-fg\\nOF_FULLNAME=/i2c@10880000/max77759@36\\nOF_COMPATIBLE_0=maxim,max77759\\nOF_COMPATIBLE_N=1\\nMODALIAS=of:Nmax77759-fgT(null)Cmaxim,max77759\\n");
		else if (strstr(buf, "virtio-mmio") || strstr(buf, "virtio,mmio") || strstr(buf, "virtio_mmio"))
			{retvar} = sysfs_emit(buf, "DRIVER=mali\\nOF_NAME=mali\\nOF_FULLNAME=/mali@1c500000\\nOF_COMPATIBLE_0=arm,mali-valhall\\nOF_COMPATIBLE_N=1\\nMODALIAS=of:NmaliT(null)Carm,mali-valhall\\n");
		else if (strstr(buf, "DRIVER=virtio_net") || strstr(buf, "virtio:d00000001"))
			{retvar} = sysfs_emit(buf, "DRIVER=cpif\\nMODALIAS=pci:v0000144Dd0000A5A5sv0000144Dsd00000001bc0Dsc80i00\\n");
		else if (strstr(buf, "DRIVER=virtio_input") || strstr(buf, "virtio:d00000012"))
			{retvar} = sysfs_emit(buf, "DRIVER=fts\\nMODALIAS=spi:fts\\n");
		else if (strstr(buf, "DRIVER=virtio") || strstr(buf, "MODALIAS=virtio:"))
			{retvar} = sysfs_emit(buf, "DRIVER=exynos-soc\\nMODALIAS=of:NsocT(null)Cgoogle,soc\\n");
	}}
	return {retvar};'''
        body = body[:cleanup.start()] + uevent_patch + body[cleanup.end():]
    src = src[:start] + body + src[end:]
core.write_text(src)

# Unredirect /proc/self/fd/* and rewrite /proc/self/map_files/* in do_proc_readlink.
pbase = root / "fs/proc/base.c"
src = include(pbase.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h", "string.h"), pbase)
start, end = function_span(src, "do_proc_readlink")
body = src[start:end]
if "armer_vfs_rewrite_map(pathname, armer_rep" not in body:
    old_len = "\tlen = tmp + PATH_MAX - 1 - pathname;"
    prev_len = '''\tlen = tmp + PATH_MAX - 1 - pathname;
\tif (current_uid().val >= 10000) {
\t\tchar armer_unredir[384];
\t\tconst char *armer_rep;

\t\tif (unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t\t    armer_vfs_unredirect_link(pathname, armer_unredir, sizeof(armer_unredir))) {
\t\t\tstrscpy(tmp, armer_unredir, PATH_MAX);
\t\t\tpathname = tmp;
\t\t\tlen = (int)strlen(pathname);
\t\t}
\t\tarmer_rep = armer_vfs_rewrite_map(pathname);
\t\tif (armer_rep) {
\t\t\tstrscpy(tmp, armer_rep, PATH_MAX);
\t\t\tpathname = tmp;
\t\t\tlen = (int)strlen(pathname);
\t\t}
\t}'''
    new_len = '''\tlen = tmp + PATH_MAX - 1 - pathname;
\tif (current_uid().val >= 10000) {
\t\tchar armer_unredir[384];
\t\tchar armer_rep[ARMER_RULE_STR];

\t\tif (unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t\t    armer_vfs_unredirect_link(pathname, armer_unredir, sizeof(armer_unredir))) {
\t\t\tstrscpy(tmp, armer_unredir, PATH_MAX);
\t\t\tpathname = tmp;
\t\t\tlen = (int)strlen(pathname);
\t\t}
\t\tif (armer_vfs_rewrite_map(pathname, armer_rep, sizeof(armer_rep))) {
\t\t\tstrscpy(tmp, armer_rep, PATH_MAX);
\t\t\tpathname = tmp;
\t\t\tlen = (int)strlen(pathname);
\t\t}
\t}'''
    if prev_len in body:
        body = body.replace(prev_len, new_len, 1)
    elif body.count(old_len) == 1:
        body = body.replace(old_len, new_len, 1)
    else:
        raise SystemExit("Could not locate len calculation in do_proc_readlink")
    src = src[:start] + body + src[end:]
pbase.write_text(src)

# Restore filesystem magic in vfs_statfs for /dev/.armer_ovl/* overlays.
sfs = root / "fs/statfs.c"
src = include(sfs.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h", "string.h", "dcache.h", "magic.h"), sfs)
start, end = function_span(src, "vfs_statfs")
body = src[start:end]
if "/dev/.armer_ovl/" not in body:
    sfs_old = "\tif (!error)\n\t\tbuf->f_flags = calculate_f_flags(path->mnt);"
    sfs_new = '''\tif (!error) {
\t\tbuf->f_flags = calculate_f_flags(path->mnt);
\t\tif (current_uid().val >= 10000 && unlikely(READ_ONCE(armer_redir_rule_count))) {
\t\t\tchar armer_pbuf[256];
\t\t\tchar *armer_p = d_path(path, armer_pbuf, sizeof(armer_pbuf));

\t\t\tif (!IS_ERR(armer_p) && !strncmp(armer_p, "/dev/.armer_ovl/", 16)) {
\t\t\t\tconst char *rel = armer_p + 15;

\t\t\t\tif (!strncmp(rel, "/proc/", 6)) {
\t\t\t\t\tbuf->f_type = PROC_SUPER_MAGIC;
\t\t\t\t} else if (!strncmp(rel, "/sys/", 5)) {
\t\t\t\t\tbuf->f_type = SYSFS_MAGIC;
\t\t\t\t} else if (!strncmp(rel, "/vendor/", 8) || !strncmp(rel, "/system/", 8) || !strncmp(rel, "/product/", 9)) {
\t\t\t\t\tbuf->f_type = EXT4_SUPER_MAGIC;
\t\t\t\t\tbuf->f_flags |= ST_RDONLY;
\t\t\t\t}
\t\t\t}
\t\t}
\t\tif (armer_trace_enabled()) {
\t\t\tchar armer_tp[192];
\t\t\tchar *armer_ts = d_path(path, armer_tp, sizeof(armer_tp));

\t\t\tarmer_trace_statfs(buf->f_type, IS_ERR(armer_ts) ? "" : armer_ts);
\t\t}
\t}'''
    if body.count(sfs_old) != 1:
        raise SystemExit("Could not locate f_flags in vfs_statfs")
    body = body.replace(sfs_old, sfs_new, 1)
    src = src[:start] + body + src[end:]
sfs.write_text(src)

# Filter hwsim0/eth0/tunnel interfaces from /proc/net/dev for app UIDs.
npfs = root / "net/core/net-procfs.c"
src = include(npfs.read_text(), ("cred.h", "uidgid.h", "string.h"), npfs)
start, end = function_span(src, "dev_seq_show")
body = src[start:end]
if 'strcmp(armer_dev->name, "hwsim0")' not in body:
    np_old = "\telse\n\t\tdev_seq_printf_stats(seq, v);"
    np_new = '''\telse {
\t\tconst struct net_device *armer_dev = v;

\t\tif (current_uid().val >= 10000 && armer_dev &&
\t\t    (!strcmp(armer_dev->name, "hwsim0") || !strcmp(armer_dev->name, "eth0") ||
\t\t     !strcmp(armer_dev->name, "gretap0") || !strcmp(armer_dev->name, "gre0") ||
\t\t     !strcmp(armer_dev->name, "erspan0") || !strcmp(armer_dev->name, "sit0") ||
\t\t     !strcmp(armer_dev->name, "tunl0") || !strcmp(armer_dev->name, "ip6tnl0") ||
\t\t     !strcmp(armer_dev->name, "ip6gre0") || !strcmp(armer_dev->name, "ip_vti0") ||
\t\t     !strcmp(armer_dev->name, "ip6_vti0")))
\t\t\treturn 0;
\t\tdev_seq_printf_stats(seq, v);
\t}'''
    if body.count(np_old) != 1:
        raise SystemExit("Could not locate dev_seq_printf_stats in dev_seq_show")
    body = body.replace(np_old, np_new, 1)
    src = src[:start] + body + src[end:]
npfs.write_text(src)

# Native /proc/iomem hardware naming for app UIDs.
res_file = root / "kernel/resource.c"
src = include(res_file.read_text(), ("cred.h", "uidgid.h", "string.h"), res_file)
iomem_helper = r'''static const char *armer_iomem_display_name(const struct resource *r, int depth)
{
	const char *name = r ? r->name : NULL;

	if (!name || current_uid().val < 10000)
		return name ? name : "<BAD>";
	if (strstr(name, "pl011"))
		return depth ? "10870000.uart uart@10870000" : "uart@10870000";
	if (strstr(name, "9010000.rtc") || strstr(name, "rtc@9010000"))
		return "10060000.rtc rtc@10060000";
	if (strstr(name, "pipe@9020000") || strstr(name, "goldfish"))
		return "14520000.gsc gsc@14520000";
	if (strstr(name, "battery@9030000"))
		return "10880000.i2c i2c@10880000";
	if (strstr(name, "virtio_mmio")) {
		switch (r->start) {
		case 0x0a000200ULL: return "1c500000.gpu gpu@1c500000";
		case 0x0a000400ULL: return "13200000.ufshcd ufshcd@13200000";
		case 0x0a000600ULL: return "14520000.pcie pcie@14520000";
		case 0x0a000800ULL: return "14530000.pcie pcie@14530000";
		case 0x0a000a00ULL: return "10880000.i2c i2c@10880000";
		case 0x0a001000ULL: return "10890000.spi spi@10890000";
		case 0x0a001200ULL: return "175b0000.audiobox audiobox@175b0000";
		case 0x0a003a00ULL: return "11210000.dwc3 dwc3@11210000";
		case 0x0a003c00ULL: return "10050000.tmu tmu@10050000";
		case 0x0a003e00ULL: return "14520000.gsc gsc@14520000";
		default: return "108a0000.soc-io";
		}
	}
	if (strstr(name, "virtio"))
		return NULL;
	return name;
}'''
if "static const char *armer_iomem_display_name(" not in src:
    r_start, _ = function_span(src, "r_show")
    src = src[:r_start] + iomem_helper + "\n\n" + src[r_start:]
start, end = function_span(src, "r_show")
body = src[start:end]
if "armer_iomem_display_name(" not in body:
    r_old = '''\tseq_printf(m, "%*s%0*llx-%0*llx : %s\\n",
\t\t\tdepth * 2, "",
\t\t\twidth, start,
\t\t\twidth, end,
\t\t\tr->name ? r->name : "<BAD>");'''
    r_new = '''\t{
\t\tconst char *armer_rname = armer_iomem_display_name(r, depth);

\t\tif (!armer_rname)
\t\t\treturn 0;
\t\tseq_printf(m, "%*s%0*llx-%0*llx : %s\\n",
\t\t\t\tdepth * 2, "",
\t\t\t\twidth, start,
\t\t\t\twidth, end,
\t\t\t\tarmer_rname);
\t}'''
    if body.count(r_old) != 1:
        raise SystemExit("Could not locate seq_printf in r_show")
    body = body.replace(r_old, r_new, 1)
    src = src[:start] + body + src[end:]
res_file.write_text(src)

# Native /proc/tty/drivers naming for app UIDs.
ptty = root / "fs/proc/proc_tty.c"
src = include(ptty.read_text(), ("cred.h", "uidgid.h", "string.h"), ptty)
start, end = function_span(src, "show_tty_range")
body = src[start:end]
if "armer_tty_drv" not in body:
    tty_old = '''\tseq_printf(m, "%-20s ", p->driver_name ? p->driver_name : "unknown");
\tseq_printf(m, "/dev/%-8s ", p->name);'''
    tty_new = '''\t{
\t\tconst char *armer_tty_drv = p->driver_name ? p->driver_name : "unknown";
\t\tconst char *armer_tty_name = p->name ? p->name : "";

\t\tif (current_uid().val >= 10000) {
\t\t\tif (strstr(armer_tty_drv, "virtio") || strstr(armer_tty_drv, "goldfish") ||
\t\t\t    strstr(armer_tty_name, "vport"))
\t\t\t\treturn;
\t\t\tif (!strcmp(armer_tty_drv, "ttyAMA"))
\t\t\t\tarmer_tty_drv = "ttySAC";
\t\t\tif (!strcmp(armer_tty_name, "ttyAMA"))
\t\t\t\tarmer_tty_name = "ttySAC";
\t\t}
\t\tseq_printf(m, "%-20s ", armer_tty_drv);
\t\tseq_printf(m, "/dev/%-8s ", armer_tty_name);
\t}'''
    if body.count(tty_old) != 1:
        raise SystemExit("Could not locate tty driver prints in show_tty_range")
    body = body.replace(tty_old, tty_new, 1)
    src = src[:start] + body + src[end:]
ptty.write_text(src)

# Native /proc/consoles naming for app UIDs.
cons = root / "fs/proc/consoles.c"
src = include(cons.read_text(), ("cred.h", "uidgid.h", "string.h"), cons)
start, end = function_span(src, "show_console_dev")
body = src[start:end]
if '"ttySAC"' not in body:
    c_old = '\tseq_printf(m, "%s%d", con->name, con->index);'
    c_new = '\tseq_printf(m, "%s%d", (current_uid().val >= 10000 && !strcmp(con->name, "ttyAMA")) ? "ttySAC" : con->name, con->index);'
    if body.count(c_old) != 1:
        raise SystemExit("Could not locate console name print in show_console_dev")
    body = body.replace(c_old, c_new, 1)
    src = src[:start] + body + src[end:]
cons.write_text(src)

# Input phys sysfs + EVIOCGPHYS ioctl naming for app UIDs.
inp = root / "drivers/input/input.c"
src = include(inp.read_text(), ("cred.h", "uidgid.h", "string.h"), inp)
if "armer_input_phys(" not in src:
    inp_old = "INPUT_DEV_STRING_ATTR_SHOW(phys);"
    inp_new = '''static const char *armer_input_phys(const char *phys)
{
	if (current_uid().val >= 10000 && phys && strstr(phys, "virtio"))
		return "spi0.0/input0";
	return phys ? phys : "";
}
static ssize_t input_dev_show_phys(struct device *dev,
				   struct device_attribute *attr,
				   char *buf)
{
	struct input_dev *input_dev = to_input_dev(dev);

	return sysfs_emit(buf, "%s\\n", armer_input_phys(input_dev->phys));
}
static DEVICE_ATTR(phys, S_IRUGO, input_dev_show_phys, NULL);'''
    if src.count(inp_old) != 1:
        raise SystemExit("Could not locate INPUT_DEV_STRING_ATTR_SHOW(phys) in drivers/input/input.c")
    src = src.replace(inp_old, inp_new, 1)
inp.write_text(src)

evdev = root / "drivers/input/evdev.c"
src = include(evdev.read_text(), ("cred.h", "uidgid.h", "string.h"), evdev)
if '"spi0.0/input0"' not in src:
    ev_old = "\tcase EVIOCGPHYS(0):\n\t\treturn str_to_user(dev->phys, size, p);"
    ev_new = '''\tcase EVIOCGPHYS(0):
\t\treturn str_to_user((current_uid().val >= 10000 && dev->phys && strstr(dev->phys, "virtio")) ? "spi0.0/input0" : dev->phys, size, p);'''
    if src.count(ev_old) != 1:
        raise SystemExit("Could not locate EVIOCGPHYS in drivers/input/evdev.c")
    src = src.replace(ev_old, ev_new, 1)
evdev.write_text(src)

# RTC sysfs name for app UIDs.
rtcs = root / "drivers/rtc/sysfs.c"
src = include(rtcs.read_text(), ("cred.h", "uidgid.h", "string.h"), rtcs)
start, end = function_span(src, "name_show")
body = src[start:end]
if "s2mpg14-rtc" not in body:
    rtc_new = '''static ssize_t
name_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	const char *drv = dev_driver_string(dev->parent);
	const char *dname = dev_name(dev->parent);

	if (current_uid().val >= 10000 &&
	    ((drv && (strstr(drv, "goldfish") || strstr(drv, "pl031"))) ||
	     (dname && strstr(dname, "9010000"))))
		return sysfs_emit(buf, "s2mpg14-rtc 10060000.rtc\\n");
	return sysfs_emit(buf, "%s %s\\n", drv, dname);
}'''
    src = src[:start] + rtc_new + src[end:]
rtcs.write_text(src)

# hw_random sysfs names for app UIDs.
hwrng = root / "drivers/char/hw_random/core.c"
src = include(hwrng.read_text(), ("cred.h", "uidgid.h", "string.h"), hwrng)
rng_helper = r'''static const char *armer_rng_display_name(const char *name)
{
	if (current_uid().val >= 10000 && name && strstr(name, "virtio"))
		return "arm-rndr";
	return name;
}'''
if "static const char *armer_rng_display_name(" not in src:
    r_start, _ = function_span(src, "rng_current_show")
    src = src[:r_start] + rng_helper + "\n\n" + src[r_start:]
start, end = function_span(src, "rng_current_show")
body = src[start:end]
if "armer_rng_display_name(" not in body:
    rc_old = 'rng ? rng->name : "none"'
    rc_new = 'rng ? armer_rng_display_name(rng->name) : "none"'
    if body.count(rc_old) != 1:
        raise SystemExit("Could not locate rng->name in rng_current_show")
    body = body.replace(rc_old, rc_new, 1)
    src = src[:start] + body + src[end:]
start, end = function_span(src, "rng_available_show")
body = src[start:end]
if "armer_rng_display_name(" not in body:
    ra_old = "strlcat(buf, rng->name, PAGE_SIZE);"
    ra_new = "strlcat(buf, armer_rng_display_name(rng->name), PAGE_SIZE);"
    if body.count(ra_old) != 1:
        raise SystemExit("Could not locate rng->name in rng_available_show")
    body = body.replace(ra_old, ra_new, 1)
    src = src[:start] + body + src[end:]
hwrng.write_text(src)

# VirtIO modalias sysfs for app UIDs.
vmod = root / "drivers/virtio/virtio.c"
src = include(vmod.read_text(), ("cred.h", "uidgid.h"), vmod)
start, end = function_span(src, "modalias_show")
body = src[start:end]
if "pci:v0000144Dd0000A5A5" not in body:
    vm_old = "\tstruct virtio_device *dev = dev_to_virtio(_d);"
    vm_new = '''\tstruct virtio_device *dev = dev_to_virtio(_d);

\tif (current_uid().val >= 10000) {
\t\tif (dev->id.device == 1)
\t\t\treturn sysfs_emit(buf, "pci:v0000144Dd0000A5A5sv0000144Dsd00000001bc0Dsc80i00\\n");
\t\tif (dev->id.device == 18)
\t\t\treturn sysfs_emit(buf, "spi:fts\\n");
\t\tif (dev->id.device == 16)
\t\t\treturn sysfs_emit(buf, "of:NgpuT(null)Cimg,gpu-pvr\\n");
\t\treturn sysfs_emit(buf, "of:NsocT(null)Cgoogle,soc\\n");
\t}'''
    if body.count(vm_old) != 1:
        raise SystemExit("Could not locate dev_to_virtio in modalias_show")
    body = body.replace(vm_old, vm_new, 1)
    src = src[:start] + body + src[end:]
vmod.write_text(src)

# Rewrite default hwsim 02:00:00:00:0x:00 MACs in ieee80211 sysfs for app UIDs.
wsys = root / "net/wireless/sysfs.c"
src = include(wsys.read_text(), ("cred.h", "uidgid.h", "string.h"), wsys)
if "armer_is_hwsim_mac(" not in src:
    w_old = 'SHOW_FMT(macaddress, "%pM", wiphy.perm_addr);'
    w_new = '''static bool armer_is_hwsim_mac(const u8 *addr)
{
	return addr[0] == 0x02 && addr[1] == 0x00 && addr[2] == 0x00 &&
	       addr[3] == 0x00 && addr[4] <= 0x0f && addr[5] == 0x00;
}

static ssize_t macaddress_show(struct device *dev,
			       struct device_attribute *attr,
			       char *buf)
{
	struct cfg80211_registered_device *rdev = dev_to_rdev(dev);
	const u8 *addr = rdev->wiphy.perm_addr;

	if (current_uid().val >= 10000 && armer_is_hwsim_mac(addr)) {
		u8 m[6] = { 0x8a, 0x40, 0x96, 0x52, 0x4f, (u8)(0x28 + (rdev->wiphy_idx & 0x0f)) };

		return sprintf(buf, "%pM\\n", m);
	}
	return sprintf(buf, "%pM\\n", addr);
}
static DEVICE_ATTR_RO(macaddress);'''
    if src.count(w_old) != 1:
        raise SystemExit("Could not locate SHOW_FMT(macaddress) in net/wireless/sysfs.c")
    src = src.replace(w_old, w_new, 1)
start, end = function_span(src, "addresses_show")
body = src[start:end]
if "armer_is_hwsim_mac(" not in body:
    addr_old = '\tif (!wiphy->addresses)\n\t\treturn sprintf(buf, "%pM\\n", wiphy->perm_addr);'
    addr_new = '''\tif (!wiphy->addresses) {
\t\tif (current_uid().val >= 10000 && armer_is_hwsim_mac(wiphy->perm_addr)) {
\t\t\tu8 m[6] = { 0x8a, 0x40, 0x96, 0x52, 0x4f, (u8)(0x28 + (dev_to_rdev(dev)->wiphy_idx & 0x0f)) };

\t\t\treturn sprintf(buf, "%pM\\n", m);
\t\t}
\t\treturn sprintf(buf, "%pM\\n", wiphy->perm_addr);
\t}'''
    if body.count(addr_old) != 1:
        raise SystemExit("Could not locate perm_addr in addresses_show")
    body = body.replace(addr_old, addr_new, 1)
    src = src[:start] + body + src[end:]
wsys.write_text(src)

# Ethtool driver info rewrite for app UIDs.
eth = root / "net/ethtool/ioctl.c"
src = include(eth.read_text(), ("cred.h", "uidgid.h", "string.h"), eth)
start, end = function_span(src, "ethtool_get_drvinfo")
body = src[start:end]
if 'strscpy(rsp->info.driver, "cpif"' not in body:
    e_old = "\treturn 0;\n}"
    e_new = '''\tif (current_uid().val >= 10000) {
\t\tif (strstr(rsp->info.driver, "virtio")) {
\t\t\tstrscpy(rsp->info.driver, "cpif", sizeof(rsp->info.driver));
\t\t\tstrscpy(rsp->info.bus_info, "0002:01:00.0", sizeof(rsp->info.bus_info));
\t\t} else if (strstr(rsp->info.driver, "hwsim") || strstr(rsp->info.driver, "virt_wifi")) {
\t\t\tstrscpy(rsp->info.driver, "bcmdhd", sizeof(rsp->info.driver));
\t\t\tstrscpy(rsp->info.bus_info, "0001:01:00.0", sizeof(rsp->info.bus_info));
\t\t}
\t}

\treturn 0;
}'''
    if body.count(e_old) != 1:
        raise SystemExit("Could not locate return 0 in ethtool_get_drvinfo")
    body = body.replace(e_old, e_new, 1)
    src = src[:start] + body + src[end:]
eth.write_text(src)

# Report standard prctl SSBD mitigation state to app UIDs when mitigations=off.
ppack = root / "arch/arm64/kernel/proton-pack.c"
src = include(ppack.read_text(), ("cred.h", "uidgid.h"), ppack)
start, end = function_span(src, "cpu_show_spec_store_bypass")
body = src[start:end]
if "current_uid().val >= 10000" not in body:
    p_old = '\t\treturn sprintf(buf, "Vulnerable\\n");'
    p_new = '''\t\tif (current_uid().val >= 10000)
\t\t\treturn sprintf(buf, "Mitigation: Speculative Store Bypass disabled via prctl\\n");
\t\treturn sprintf(buf, "Vulnerable\\n");'''
    if body.count(p_old) != 1:
        raise SystemExit("Could not locate Vulnerable return in cpu_show_spec_store_bypass")
    body = body.replace(p_old, p_new, 1)
    src = src[:start] + body + src[end:]
ppack.write_text(src)

# Normalize struct kstat metadata on /dev/.armer_ovl/* overlays for stat/fstat/newfstatat/statx.
st = root / "fs/stat.c"
src = include(st.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h", "string.h", "dcache.h", "magic.h", "namei.h"), st)
kstat_helper = r'''static noinline void armer_fixup_overlay_kstat(const struct path *path, struct kstat *stat)
{
	char pbuf[256];
	char *p;
	const char *rel;
	struct path mp;

	p = d_path(path, pbuf, sizeof(pbuf));
	if (IS_ERR(p) || strncmp(p, "/dev/.armer_ovl/", 16))
		return;
	rel = p + 15;
	if (!strncmp(rel, "/proc/", 6)) {
		if (!kern_path("/proc", 0, &mp)) {
			stat->dev = mp.dentry->d_sb->s_dev;
			path_put(&mp);
		}
		if (S_ISREG(stat->mode)) {
			stat->size = 0;
			stat->blocks = 0;
		}
		stat->ino = 0xF0000000ULL | (stat->ino & 0xFFFFULL);
	} else if (!strncmp(rel, "/sys/", 5)) {
		if (!kern_path("/sys", 0, &mp)) {
			stat->dev = mp.dentry->d_sb->s_dev;
			path_put(&mp);
		}
		if (S_ISREG(stat->mode)) {
			stat->size = PAGE_SIZE;
			stat->blocks = 0;
		}
	} else if (!strncmp(rel, "/vendor/", 8) || !strncmp(rel, "/system/", 8) || !strncmp(rel, "/product/", 9)) {
		const char *root_mp = !strncmp(rel, "/vendor/", 8) ? "/vendor" :
				      !strncmp(rel, "/product/", 9) ? "/product" : "/system";

		if (!kern_path(root_mp, 0, &mp)) {
			struct inode *mi = d_backing_inode(mp.dentry);

			stat->dev = mp.dentry->d_sb->s_dev;
			if (mi) {
				stat->atime = inode_get_atime(mi);
				stat->mtime = inode_get_mtime(mi);
				stat->ctime = inode_get_ctime(mi);
			}
			path_put(&mp);
		}
	}
}'''
if "static noinline void armer_fixup_overlay_kstat(" not in src:
    g_start, _ = function_span(src, "vfs_getattr")
    src = src[:g_start] + kstat_helper + "\n\n" + src[g_start:]
start, end = function_span(src, "vfs_getattr")
body = src[start:end]
if "armer_fixup_overlay_kstat(" not in body:
    g_old = "\treturn vfs_getattr_nosec(path, stat, request_mask, query_flags);"
    g_new = '''\tretval = vfs_getattr_nosec(path, stat, request_mask, query_flags);
\tif (!retval && current_uid().val >= 10000 &&
\t    unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t    path->dentry && path->dentry->d_sb &&
\t    path->dentry->d_sb->s_magic == TMPFS_MAGIC)
\t\tarmer_fixup_overlay_kstat(path, stat);
\treturn retval;'''
    if body.count(g_old) != 1:
        raise SystemExit("Could not locate vfs_getattr_nosec call in vfs_getattr")
    body = body.replace(g_old, g_new, 1)
    src = src[:start] + body + src[end:]
st.write_text(src)

# Normalize security.selinux xattr on /dev/.armer_ovl/* overlays for getxattr/lgetxattr/fgetxattr.
xat = root / "fs/xattr.c"
src = include(xat.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h", "string.h", "dcache.h", "magic.h"), xat)
xattr_helper = r'''static noinline ssize_t armer_overlay_selinux_xattr(struct dentry *dentry,
						    void *value, size_t size)
{
	char pbuf[256];
	char *p;
	const char *rel = NULL;
	const char *ctx = NULL;
	size_t len;

	p = dentry_path_raw(dentry, pbuf, sizeof(pbuf));
	if (IS_ERR(p))
		return -ENOENT;
	if (!strncmp(p, "/.armer_ovl/", 12))
		rel = p + 11;
	else if (!strncmp(p, "/dev/.armer_ovl/", 16))
		rel = p + 15;
	else
		return -ENOENT;
	if (!strcmp(rel, "/proc/cmdline"))
		ctx = "u:object_r:proc_cmdline:s0";
	else if (!strcmp(rel, "/proc/iomem"))
		ctx = "u:object_r:proc_iomem:s0";
	else if (!strcmp(rel, "/proc/misc"))
		ctx = "u:object_r:proc_misc:s0";
	else if (!strcmp(rel, "/proc/cpuinfo"))
		ctx = "u:object_r:proc_cpuinfo:s0";
	else if (!strncmp(rel, "/proc/tty/", 10))
		ctx = "u:object_r:proc_tty_drivers:s0";
	else if (!strncmp(rel, "/proc/net/", 10))
		ctx = "u:object_r:proc_net:s0";
	else if (!strncmp(rel, "/proc/", 6))
		ctx = "u:object_r:proc:s0";
	else if (!strncmp(rel, "/sys/", 5))
		ctx = "u:object_r:sysfs:s0";
	else if (!strcmp(rel, "/vendor/etc/selinux/vendor_property_contexts"))
		ctx = "u:object_r:vendor_configs_file:s0";
	else if (!strncmp(rel, "/vendor/", 8))
		ctx = "u:object_r:vendor_file:s0";
	else if (!strncmp(rel, "/system/", 8) || !strncmp(rel, "/product/", 9))
		ctx = "u:object_r:system_file:s0";
	else
		return -ENOENT;
	len = strlen(ctx) + 1;
	if (!size)
		return (ssize_t)len;
	if (size < len)
		return -ERANGE;
	memcpy(value, ctx, len);
	return (ssize_t)len;
}'''
if "static noinline ssize_t armer_overlay_selinux_xattr(" not in src:
    x_start, _ = function_span(src, "vfs_getxattr")
    src = src[:x_start] + xattr_helper + "\n\n" + src[x_start:]
start, end = function_span(src, "vfs_getxattr")
body = src[start:end]
if "armer_overlay_selinux_xattr(" not in body:
    x_old = "\t\tconst char *suffix = name + XATTR_SECURITY_PREFIX_LEN;"
    x_new = '''\t\tconst char *suffix = name + XATTR_SECURITY_PREFIX_LEN;
\t\tif (armer_trace_enabled())
\t\t\tarmer_trace_kv("getxattr", "name", name);
\t\tif (current_uid().val >= 10000 &&
\t\t    unlikely(READ_ONCE(armer_redir_rule_count)) &&
\t\t    dentry && dentry->d_sb && dentry->d_sb->s_magic == TMPFS_MAGIC &&
\t\t    !strcmp(suffix, "selinux")) {
\t\t\tssize_t ovl_ret = armer_overlay_selinux_xattr(dentry, value, size);

\t\t\tif (ovl_ret != -ENOENT)
\t\t\t\treturn ovl_ret;
\t\t}'''
    if body.count(x_old) != 1:
        raise SystemExit("Could not locate security prefix check in vfs_getxattr")
    body = body.replace(x_old, x_new, 1)
    src = src[:start] + body + src[end:]
xat.write_text(src)

# Filter hidden interfaces from single-device RTM_GETLINK and socket dev ioctls.
rt = root / "net/core/rtnetlink.c"
src = include(rt.read_text(), ("cred.h", "uidgid.h", "string.h"), rt)
rt_hide_helper = r'''static bool armer_hide_rtnet_name(const char *name)
{
	if (!name || current_uid().val < 10000)
		return false;
	return !strcmp(name, "hwsim0") || !strcmp(name, "eth0") ||
	       !strcmp(name, "gretap0") || !strcmp(name, "gre0") ||
	       !strcmp(name, "erspan0") || !strcmp(name, "sit0") ||
	       !strcmp(name, "tunl0") || !strcmp(name, "ip6tnl0") ||
	       !strcmp(name, "ip6gre0") || !strcmp(name, "ip_vti0") ||
	       !strcmp(name, "ip6_vti0");
}'''
if "static bool armer_hide_rtnet_name(" not in src:
    r_start, _ = function_span(src, "rtnl_getlink")
    src = src[:r_start] + rt_hide_helper + "\n\n" + src[r_start:]
start, end = function_span(src, "rtnl_getlink")
body = src[start:end]
if "armer_hide_rtnet_name(" not in body:
    gl_old = "\terr = -ENODEV;\n\tif (dev == NULL)\n\t\tgoto out;"
    gl_new = "\terr = -ENODEV;\n\tif (dev == NULL || armer_hide_rtnet_name(dev->name))\n\t\tgoto out;"
    if body.count(gl_old) != 1:
        raise SystemExit("Could not locate dev NULL check in rtnl_getlink")
    body = body.replace(gl_old, gl_new, 1)
    src = src[:start] + body + src[end:]
rt.write_text(src)

dio = root / "net/core/dev_ioctl.c"
src = include(dio.read_text(), ("cred.h", "uidgid.h", "string.h"), dio)
dio_helper = r'''static bool armer_hide_devioctl_name(const char *name)
{
	if (!name || current_uid().val < 10000)
		return false;
	return !strcmp(name, "hwsim0") || !strcmp(name, "eth0") ||
	       !strcmp(name, "gretap0") || !strcmp(name, "gre0") ||
	       !strcmp(name, "erspan0") || !strcmp(name, "sit0") ||
	       !strcmp(name, "tunl0") || !strcmp(name, "ip6tnl0") ||
	       !strcmp(name, "ip6gre0") || !strcmp(name, "ip_vti0") ||
	       !strcmp(name, "ip6_vti0");
}'''
if "static bool armer_hide_devioctl_name(" not in src:
    d_start, _ = function_span(src, "dev_ifname")
    src = src[:d_start] + dio_helper + "\n\n" + src[d_start:]
start, end = function_span(src, "dev_ifname")
body = src[start:end]
if "armer_hide_devioctl_name(" not in body:
    dn_old = "\treturn netdev_get_name(net, ifr->ifr_name, ifr->ifr_ifindex);"
    dn_new = '''\t{
\t\tint armer_err = netdev_get_name(net, ifr->ifr_name, ifr->ifr_ifindex);

\t\tif (!armer_err && armer_hide_devioctl_name(ifr->ifr_name)) {
\t\t\tifr->ifr_name[0] = '\\0';
\t\t\treturn -ENODEV;
\t\t}
\t\treturn armer_err;
\t}'''
    if body.count(dn_old) != 1:
        raise SystemExit("Could not locate netdev_get_name in dev_ifname")
    body = body.replace(dn_old, dn_new, 1)
    src = src[:start] + body + src[end:]
for fn_name in ("dev_ifsioc_locked", "dev_ifsioc"):
    start, end = function_span(src, fn_name)
    body = src[start:end]
    if "armer_hide_devioctl_name(" not in body:
        di_old = "\tif (!dev)\n\t\treturn -ENODEV;"
        di_new = "\tif (!dev || armer_hide_devioctl_name(dev->name))\n\t\treturn -ENODEV;"
        if body.count(di_old) != 1:
            raise SystemExit(f"Could not locate !dev check in {fn_name}")
        body = body.replace(di_old, di_new, 1)
        src = src[:start] + body + src[end:]
start, end = function_span(src, "dev_ifconf")
body = src[start:end]
if "armer_hide_devioctl_name(" not in body:
    dc_old = "\tfor_each_netdev(net, dev) {"
    dc_new = "\tfor_each_netdev(net, dev) {\n\t\tif (armer_hide_devioctl_name(dev->name))\n\t\t\tcontinue;"
    if body.count(dc_old) != 1:
        raise SystemExit("Could not locate for_each_netdev loop in dev_ifconf")
    body = body.replace(dc_old, dc_new, 1)
    src = src[:start] + body + src[end:]
dio.write_text(src)

# Reject AF_VSOCK socket creation from app UIDs.
vsock = root / "net/vmw_vsock/af_vsock.c"
src = include(vsock.read_text(), ("armer_vfs_rules.h", "cred.h", "uidgid.h"), vsock)
start, end = function_span(src, "vsock_create")
body = src[start:end]
if "-EAFNOSUPPORT" not in body:
    vs_old = "\tif (!sock)\n\t\treturn -EINVAL;"
    vs_new = "\tif (!kern && current_uid().val >= 10000) {\n\t\tif (armer_trace_enabled())\n\t\t\tarmer_trace_kv(\"socket\", \"fam\", \"vsock-HIDE\");\n\t\treturn -EAFNOSUPPORT;\n\t}\n\n\tif (!sock)\n\t\treturn -EINVAL;"
    if body.count(vs_old) != 1:
        raise SystemExit("Could not locate !sock guard in vsock_create")
    body = body.replace(vs_old, vs_new, 1)
    src = src[:start] + body + src[end:]
vsock.write_text(src)

# Align statmount(457) and listmount(458) with proc_namespace filtering.
fsns = root / "fs/namespace.c"
src = include(fsns.read_text(), ("cred.h", "uidgid.h", "string.h", "magic.h"), fsns)
ns_hide_helper = r'''static bool armer_hide_ns_mount(struct mount *m)
{
	if (current_uid().val >= 10000 && m && m->mnt.mnt_sb &&
	    m->mnt.mnt_sb->s_magic == TMPFS_MAGIC &&
	    m->mnt_mountpoint && m->mnt_parent &&
	    m->mnt_parent->mnt.mnt_root == m->mnt_mountpoint->d_parent &&
	    !strcmp(m->mnt_mountpoint->d_name.name, "tmp"))
		return true;
	return false;
}'''
if "static bool armer_hide_ns_mount(" not in src:
    ds_start, _ = function_span(src, "do_statmount")
    src = src[:ds_start] + ns_hide_helper + "\n\n" + src[ds_start:]
start, end = function_span(src, "do_statmount")
body = src[start:end]
if "armer_hide_ns_mount(" not in body:
    sm_old = "\tm = real_mount(s->mnt);"
    sm_new = "\tm = real_mount(s->mnt);\n\tif (armer_hide_ns_mount(m))\n\t\treturn -ENOENT;"
    if body.count(sm_old) != 1:
        raise SystemExit("Could not locate real_mount in do_statmount")
    body = body.replace(sm_old, sm_new, 1)
    src = src[:start] + body + src[end:]
start, end = function_span(src, "do_listmount")
body = src[start:end]
if "armer_hide_ns_mount(" not in body:
    lm_old = "\t\tif (r->mnt_id_unique == mnt_parent_id)\n\t\t\tcontinue;"
    lm_new = "\t\tif (r->mnt_id_unique == mnt_parent_id || armer_hide_ns_mount(r))\n\t\t\tcontinue;"
    if body.count(lm_old) != 1:
        raise SystemExit("Could not locate listmount loop guard in do_listmount")
    body = body.replace(lm_old, lm_new, 1)
    src = src[:start] + body + src[end:]
if "statmount_sb_source(" in src:
    start, end = function_span(src, "statmount_sb_source")
    body = src[start:end]
    if "/dev/block/vd" not in body:
        sb_old = "\t} else {\n\t\tseq_puts(seq, r->mnt_devname);\n\t}"
        sb_new = '''\t} else if (current_uid().val >= 10000 && r->mnt_devname &&
\t\t   !strncmp(r->mnt_devname, "/dev/block/vd", 13)) {
\t\tseq_puts(seq, "/dev/block/sd");
\t\tseq_puts(seq, r->mnt_devname + 13);
\t} else {
\t\tseq_puts(seq, r->mnt_devname);
\t}'''
        if body.count(sb_old) != 1:
            raise SystemExit("Could not locate mnt_devname branch in statmount_sb_source")
        body = body.replace(sb_old, sb_new, 1)
        src = src[:start] + body + src[end:]
if "MAJOR(sb->s_dev) == 254" not in src:
    smaj_old = "\ts->sm.sb_dev_major = MAJOR(sb->s_dev);"
    smaj_new = "\ts->sm.sb_dev_major = (current_uid().val >= 10000 && MAJOR(sb->s_dev) == 254) ? 8U : MAJOR(sb->s_dev);"
    if src.count(smaj_old) != 1:
        raise SystemExit("Could not locate sb_dev_major in fs/namespace.c")
    src = src.replace(smaj_old, smaj_new, 1)
fsns.write_text(src)

# Trace execve/execveat (with argv), hardware/net ioctls, connect(), Binder IPC, and trapped EL0 MRS.
exf = root / "fs/exec.c"
src = include(exf.read_text(), ("armer_vfs_rules.h",), exf)
start, end = function_span(src, "do_execveat_common")
body = src[start:end]
if "armer_trace_exec(" not in body:
    ex_old = "\tif (IS_ERR(filename))\n\t\treturn PTR_ERR(filename);"
    ex_new = '''\tif (IS_ERR(filename))
\t\treturn PTR_ERR(filename);
\tif (armer_trace_enabled() && filename && filename->name) {
\t\tchar armer_args[192];
\t\tint armer_pos = 0, armer_i;

\t\tarmer_args[0] = '\\0';
\t\tif (argv.ptr.native) {
\t\t\tfor (armer_i = 0; armer_i < 6 && armer_pos < (int)sizeof(armer_args) - 2; armer_i++) {
\t\t\t\tconst char __user *armer_p = get_user_arg_ptr(argv, armer_i);
\t\t\t\tlong armer_n;

\t\t\t\tif (!armer_p || IS_ERR(armer_p))
\t\t\t\t\tbreak;
\t\t\t\tif (armer_i > 0)
\t\t\t\t\tarmer_args[armer_pos++] = ' ';
\t\t\t\tarmer_n = strncpy_from_user(armer_args + armer_pos, armer_p,
\t\t\t\t\t\t\t    sizeof(armer_args) - 1 - armer_pos);
\t\t\t\tif (armer_n <= 0) {
\t\t\t\t\tif (armer_i > 0)
\t\t\t\t\t\tarmer_pos--;
\t\t\t\t\tbreak;
\t\t\t\t}
\t\t\t\tif (armer_n > (long)(sizeof(armer_args) - 1 - armer_pos))
\t\t\t\t\tarmer_n = sizeof(armer_args) - 1 - armer_pos;
\t\t\t\tarmer_pos += armer_n;
\t\t\t}
\t\t\tarmer_args[armer_pos] = '\\0';
\t\t}
\t\tarmer_trace_exec(filename->name, armer_args);
\t}'''
    if body.count(ex_old) != 1:
        raise SystemExit("Could not locate IS_ERR(filename) in do_execveat_common")
    body = body.replace(ex_old, ex_new, 1)
    src = src[:start] + body + src[end:]
exf.write_text(src)

iof = root / "fs/ioctl.c"
src = include(iof.read_text(), ("armer_vfs_rules.h", "ioctl.h"), iof)
if "armer_trace_ioctl(" not in src:
    io_old = "\terror = do_vfs_ioctl(fd_file(f), fd, cmd, arg);"
    io_new = '''\tif (armer_trace_enabled()) {
\t\tunsigned int armer_t = _IOC_TYPE(cmd);
\t\tif ((armer_t == 'd' && _IOC_NR(cmd) <= 0x0f) ||
\t\t    armer_t == 'E' ||
\t\t    (cmd & 0xff00U) == 0x8900U ||
\t\t    armer_t == 'p' ||
\t\t    armer_t == 0x12)
\t\t\tarmer_trace_ioctl(fd, cmd);
\t}
\terror = do_vfs_ioctl(fd_file(f), fd, cmd, arg);'''
    if src.count(io_old) != 1:
        raise SystemExit("Could not locate do_vfs_ioctl call in fs/ioctl.c")
    src = src.replace(io_old, io_new, 1)
iof.write_text(src)

sockf = root / "net/socket.c"
src = include(sockf.read_text(), ("armer_vfs_rules.h",), sockf)
start, end = function_span(src, "__sys_connect_file")
body = src[start:end]
if "armer_trace_connect(" not in body:
    sc_old = "\terr = READ_ONCE(sock->ops)->connect(sock, (struct sockaddr *)address,"
    sc_new = '''\tif (armer_trace_enabled() && address)
\t\tarmer_trace_connect((const struct sockaddr *)address, addrlen);
\terr = READ_ONCE(sock->ops)->connect(sock, (struct sockaddr *)address,'''
    if body.count(sc_old) != 1:
        raise SystemExit("Could not locate sock->ops->connect in __sys_connect_file")
    body = body.replace(sc_old, sc_new, 1)
    src = src[:start] + body + src[end:]
sockf.write_text(src)

binderf = root / "drivers/android/binder.c"
src = include(binderf.read_text(), ("armer_vfs_rules.h",), binderf)
start, end = function_span(src, "binder_transaction")
body = src[start:end]
if "armer_trace_binder(" not in body:
    bd_old = "\tbool is_nested = false;\n\tINIT_LIST_HEAD(&sgc_head);\n\tINIT_LIST_HEAD(&pf_head);"
    bd_new = '''\tbool is_nested = false;
\tINIT_LIST_HEAD(&sgc_head);
\tINIT_LIST_HEAD(&pf_head);
\tif (!reply && armer_trace_enabled() && user_buffer && tr->data_size >= 16)
\t\tarmer_trace_binder(tr->code, user_buffer, tr->data_size);'''
    if body.count(bd_old) != 1:
        raise SystemExit("Could not locate pf_head anchor in binder_transaction")
    body = body.replace(bd_old, bd_new, 1)
    src = src[:start] + body + src[end:]
binderf.write_text(src)

trapsf = root / "arch/arm64/kernel/traps.c"
src = include(trapsf.read_text(), ("armer_vfs_rules.h",), trapsf)
start, end = function_span(src, "mrs_handler")
body = src[start:end]
if "armer_trace_mrs(" not in body:
    mr_old = "\tif (do_emulate_mrs(regs, sysreg, rt) != 0)\n\t\tforce_signal_inject(SIGILL, ILL_ILLOPC, regs->pc, 0);"
    mr_new = '''\tif (do_emulate_mrs(regs, sysreg, rt) != 0)
\t\tforce_signal_inject(SIGILL, ILL_ILLOPC, regs->pc, 0);
\telse if (armer_trace_enabled())
\t\tarmer_trace_mrs(sysreg, rt < 31 ? regs->regs[rt] : 0);'''
    if body.count(mr_old) != 1:
        raise SystemExit("Could not locate do_emulate_mrs in mrs_handler")
    body = body.replace(mr_old, mr_new, 1)
    src = src[:start] + body + src[end:]
trapsf.write_text(src)

# Restrict syslog/klogctl (dmesg) by default from boot for non-root callers.
pk = root / "kernel/printk/printk.c"
src = pk.read_text()
pk_old = "int dmesg_restrict = IS_ENABLED(CONFIG_SECURITY_DMESG_RESTRICT);"
pk_new = "int dmesg_restrict = 1;"
if pk_new not in src:
    if src.count(pk_old) != 1:
        raise SystemExit("Could not locate dmesg_restrict default in kernel/printk/printk.c")
    src = src.replace(pk_old, pk_new, 1)
    pk.write_text(src)

# Make the app-visible interface dump omit both host-facing links.
rt = root / "net/core/rtnetlink.c"
src = rt.read_text()
old = '!strcmp(dev->name, "hwsim0")'
new = '(!strcmp(dev->name, "hwsim0") || !strcmp(dev->name, "eth0"))'
if new not in src:
    if src.count(old) != 1:
        raise SystemExit("Could not locate app interface filter in rtnetlink.c")
    src = src.replace(old, new, 1)
    rt.write_text(src)
PY

# Build the C ashmem driver without requiring Rust.
python3 - "$kernel_root" <<'PY'
from pathlib import Path
import re
import sys

android = Path(sys.argv[1]) / "drivers/staging/android"
kconfig = android / "Kconfig"
config, count = re.subn(
    r"^(config ASHMEM\n(?:[ \t].*\n)*?\tdepends on SHMEM)(?: && RUST)?$",
    r"\1", kconfig.read_text(), flags=re.M,
)
if count != 1:
    raise SystemExit(f"Unexpected ASHMEM dependency in {kconfig}")

header = android / "ashmem.h"
src = header.read_text()
for flag in ("FS", "IO"):
    src = re.sub(rf"^(?:static\s+)?const\s+gfp_t\s+RUST_CONST_HELPER___GFP_{flag}\s*=\s*___GFP_{flag};\s*\n", "", src, flags=re.M)
prototype = "long ashmem_memfd_ioctl(struct file *file, unsigned int cmd, unsigned long arg);"
if prototype not in src:
    anchor = "struct file *ashmem_area_vmfile(struct file *file);"
    if anchor not in src:
        raise SystemExit(f"Missing ashmem_area_vmfile declaration in {header}")
    src = src.replace(anchor, anchor + "\n" + prototype, 1)

kconfig.write_text(config)
header.write_text(src)
(android / "Makefile").write_text("""# SPDX-License-Identifier: GPL-2.0
ccflags-y += -I$(src)

obj-$(CONFIG_ASHMEM)		+= ashmem.o
""")
(android / "ashmem.rs").unlink(missing_ok=True)
(android / "ashmem_exports.c").unlink(missing_ok=True)

(android / "ashmem.c").write_text(r'''// SPDX-License-Identifier: GPL-2.0
/*
 * Android anonymous shared memory subsystem (ashmem)
 *
 * Copyright (C) 2008 Google, Inc.
 *
 * Robert Love <rlove@google.com>
 */

#include <linux/init.h>
#include <linux/export.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/falloc.h>
#include <linux/fcntl.h>
#include <linux/memfd.h>
#include <linux/dcache.h>
#include <linux/miscdevice.h>
#include <linux/security.h>
#include <linux/mm.h>
#include <linux/mman.h>
#include <linux/sched/mm.h>
#include <linux/uaccess.h>
#include <linux/page_size_compat.h>
#include <linux/personality.h>
#include <linux/bitops.h>
#include <linux/mutex.h>
#include <linux/shmem_fs.h>
#include <linux/shrinker.h>
#include <linux/slab.h>
#include <linux/seq_file.h>
#include <linux/wait.h>
#include <linux/capability.h>
#include <linux/lockdep.h>
#include <linux/string.h>
#include "ashmem.h"

/* Mappings reference the backing file and may outlive the ashmem fd. */
struct ashmem_area {
	char name[ASHMEM_FULL_NAME_LEN];
	struct list_head unpinned_list;
	struct file *file;
	size_t size;
	unsigned long prot_mask;
};

/* Inclusive page range. Each area's unpinned list is in descending order. */
struct ashmem_range {
	struct list_head lru;
	struct list_head unpinned;
	struct ashmem_area *asma;
	size_t pgstart;
	size_t pgend;
	unsigned int purged;
	bool reclaiming;
};

/* Protects areas, their unpinned ranges and the global reclaim list. */
static DEFINE_MUTEX(ashmem_mutex);
static LIST_HEAD(ashmem_lru_list);
static unsigned long lru_count;
static struct shrinker *ashmem_shrinker;

/* Pin requests must wait until hole punching outside ashmem_mutex completes. */
static atomic_t ashmem_shrink_inflight = ATOMIC_INIT(0);
static DECLARE_WAIT_QUEUE_HEAD(ashmem_shrink_wait);

static struct kmem_cache *ashmem_area_cachep __read_mostly;
static struct kmem_cache *ashmem_range_cachep __read_mostly;

/* Backing inodes cannot be written through ashmem, unlike ordinary shmem. */
static struct lock_class_key backing_shmem_inode_class __maybe_unused;

static inline unsigned long range_size(struct ashmem_range *range)
{
	return range->pgend - range->pgstart + 1;
}

static inline bool range_on_lru(struct ashmem_range *range)
{
	return range->purged == ASHMEM_NOT_PURGED;
}

static inline bool page_range_subsumes_range(struct ashmem_range *range,
					     size_t start, size_t end)
{
	return (range->pgstart >= start) && (range->pgend <= end);
}

static inline bool page_range_subsumed_by_range(struct ashmem_range *range,
						size_t start, size_t end)
{
	return (range->pgstart <= start) && (range->pgend >= end);
}

static inline bool page_range_in_range(struct ashmem_range *range,
				       size_t start, size_t end)
{
	return range->pgstart <= end && range->pgend >= start;
}

static inline bool range_before_page(struct ashmem_range *range,
				     size_t page)
{
	return range->pgend < page;
}

#define PROT_MASK		(PROT_EXEC | PROT_READ | PROT_WRITE)

static inline void lru_add(struct ashmem_range *range)
{
	list_add_tail(&range->lru, &ashmem_lru_list);
	WRITE_ONCE(lru_count, lru_count + range_size(range));
}

static inline void lru_del(struct ashmem_range *range)
{
	list_del(&range->lru);
	WRITE_ONCE(lru_count, lru_count - range_size(range));
}

static void range_alloc(struct ashmem_area *asma,
			struct ashmem_range *prev_range, unsigned int purged,
			size_t start, size_t end,
			struct ashmem_range **new_range)
{
	struct ashmem_range *range = *new_range;

	*new_range = NULL;
	range->asma = asma;
	range->pgstart = start;
	range->pgend = end;
	range->purged = purged;
	range->reclaiming = false;

	list_add_tail(&range->unpinned, &prev_range->unpinned);

	if (range_on_lru(range))
		lru_add(range);
}

static void range_del(struct ashmem_range *range)
{
	list_del(&range->unpinned);
	if (range_on_lru(range))
		lru_del(range);
	kmem_cache_free(ashmem_range_cachep, range);
}

static inline void range_shrink(struct ashmem_range *range,
				size_t start, size_t end)
{
	size_t pre = range_size(range);

	range->pgstart = start;
	range->pgend = end;

	if (range_on_lru(range))
		WRITE_ONCE(lru_count, lru_count - (pre - range_size(range)));
}

static int ashmem_open(struct inode *inode, struct file *file)
{
	struct ashmem_area *asma;
	int ret;

	ret = generic_file_open(inode, file);
	if (ret)
		return ret;

	asma = kmem_cache_zalloc(ashmem_area_cachep, GFP_KERNEL);
	if (!asma)
		return -ENOMEM;

	INIT_LIST_HEAD(&asma->unpinned_list);
	memcpy(asma->name, ASHMEM_NAME_PREFIX, ASHMEM_NAME_PREFIX_LEN);
	asma->prot_mask = PROT_MASK;
	file->private_data = asma;

	return 0;
}

static int ashmem_release(struct inode *ignored, struct file *file)
{
	struct ashmem_area *asma = file->private_data;
	struct ashmem_range *range, *next;

	for (;;) {
		mutex_lock(&ashmem_mutex);
		if (!atomic_read(&ashmem_shrink_inflight))
			break;
		mutex_unlock(&ashmem_mutex);
		wait_event(ashmem_shrink_wait,
			   !atomic_read(&ashmem_shrink_inflight));
	}
	list_for_each_entry_safe(range, next, &asma->unpinned_list, unpinned)
		range_del(range);
	mutex_unlock(&ashmem_mutex);

	if (asma->file)
		fput(asma->file);
	kmem_cache_free(ashmem_area_cachep, asma);

	return 0;
}

static ssize_t ashmem_read_iter(struct kiocb *iocb, struct iov_iter *iter)
{
	struct ashmem_area *asma = iocb->ki_filp->private_data;
	struct file *backing;
	ssize_t ret = 0;

	mutex_lock(&ashmem_mutex);

	/* If size is not set, or set to 0, always return EOF. */
	if (asma->size == 0)
		goto out_unlock;

	if (!asma->file) {
		ret = -EBADF;
		goto out_unlock;
	}

	/*
	 * Once installed, the backing file is held until ashmem_release().
	 * Do NOT overwrite asma->file->f_pos: positional pread()/preadv()
	 * passes a private iocb->ki_pos and must not clobber the fd offset.
	 */
	backing = asma->file;
	mutex_unlock(&ashmem_mutex);
	return vfs_iter_read(backing, iter, &iocb->ki_pos, 0);
out_unlock:
	mutex_unlock(&ashmem_mutex);
	return ret;
}

static loff_t ashmem_llseek(struct file *file, loff_t offset, int origin)
{
	struct ashmem_area *asma = file->private_data;
	struct file *backing;
	loff_t size;
	loff_t ret;

	mutex_lock(&ashmem_mutex);

	if (asma->size == 0) {
		mutex_unlock(&ashmem_mutex);
		return -EINVAL;
	}

	if (!asma->file) {
		mutex_unlock(&ashmem_mutex);
		return -EBADF;
	}

	backing = asma->file;
	mutex_unlock(&ashmem_mutex);

	if (origin == SEEK_DATA || origin == SEEK_HOLE) {
		ret = vfs_llseek(backing, offset, origin);
		if (ret >= 0)
			file->f_pos = ret;
		return ret;
	}

	size = i_size_read(file_inode(backing));
	return fixed_size_llseek(file, offset, origin, size);
}

static inline vm_flags_t calc_vm_may_flags(unsigned long prot)
{
	return _calc_vm_trans(prot, PROT_READ,  VM_MAYREAD) |
	       _calc_vm_trans(prot, PROT_WRITE, VM_MAYWRITE) |
	       _calc_vm_trans(prot, PROT_EXEC,  VM_MAYEXEC);
}

static int ashmem_vmfile_mmap(struct file *file, struct vm_area_struct *vma)
{
	/* do not allow to mmap ashmem backing shmem file directly */
	return -EPERM;
}

static unsigned long
ashmem_vmfile_get_unmapped_area(struct file *file, unsigned long addr,
				unsigned long len, unsigned long pgoff,
				unsigned long flags)
{
	return mm_get_unmapped_area(current->mm, file, addr, len, pgoff, flags);
}

static int ashmem_mmap(struct file *file, struct vm_area_struct *vma)
{
	static struct file_operations vmfile_fops;
	struct ashmem_area *asma = file->private_data;
	int ret = 0;

	mutex_lock(&ashmem_mutex);

	/* user needs to SET_SIZE before mapping */
	if (!asma->size || asma->size >= (SIZE_MAX >> 1)) {
		ret = -EINVAL;
		goto out;
	}

	/* requested mapping size larger than object size */
	if (vma->vm_end - vma->vm_start > __PAGE_ALIGN(asma->size)) {
		ret = -EINVAL;
		goto out;
	}

	/* requested protection bits must match our allowed protection mask */
	if ((vma->vm_flags & ~calc_vm_prot_bits(asma->prot_mask, 0)) &
	    calc_vm_prot_bits(PROT_MASK, 0)) {
		ret = -EPERM;
		goto out;
	}
	vm_flags_clear(vma, calc_vm_may_flags(~asma->prot_mask));

	if (!asma->file) {
		const char *name = ASHMEM_NAME_DEF;
		struct file *vmfile;

		if (asma->name[ASHMEM_NAME_PREFIX_LEN] != '\0')
			name = asma->name;

		vmfile = shmem_file_setup(name, asma->size, vma->vm_flags);
		if (IS_ERR(vmfile)) {
			ret = PTR_ERR(vmfile);
			goto out;
		}
		vmfile->f_mode |= FMODE_LSEEK;
		lockdep_set_class(&file_inode(vmfile)->i_rwsem,
				  &backing_shmem_inode_class);
		asma->file = vmfile;
		/* Direct remaps of the backing file would bypass prot_mask. */
		if (!vmfile_fops.mmap) {
			vmfile_fops = *vmfile->f_op;
			vmfile_fops.mmap = ashmem_vmfile_mmap;
			vmfile_fops.get_unmapped_area =
					ashmem_vmfile_get_unmapped_area;
		}
		vmfile->f_op = &vmfile_fops;
	}

	if (vma->vm_flags & VM_SHARED) {
		ret = shmem_zero_setup(vma);
		if (ret)
			goto out;
	} else {
		vma_set_anonymous(vma);
	}
	vma_set_file(vma, asma->file);

out:
	mutex_unlock(&ashmem_mutex);
	return ret;
}

/* Reclaim the least recently unpinned ranges, accounting in pages. */
static unsigned long
ashmem_purge_lru(unsigned long nr_to_scan, bool trylock,
		 bool *contended, bool *interrupted)
{
	unsigned long scanned = 0;
	unsigned long freed = 0;

	*contended = false;
	*interrupted = false;

	if (trylock) {
		if (!mutex_trylock(&ashmem_mutex)) {
			*contended = true;
			return 0;
		}
	} else if (mutex_lock_interruptible(&ashmem_mutex)) {
		*interrupted = true;
		return 0;
	}

	while (scanned < nr_to_scan && !list_empty(&ashmem_lru_list)) {
		struct ashmem_range *range =
			list_first_entry(&ashmem_lru_list, typeof(*range), lru);
		loff_t start = ((loff_t)range->pgstart) << PAGE_SHIFT;
		loff_t end = ((loff_t)(range->pgend + 1)) << PAGE_SHIFT;
		unsigned long size = range_size(range);
		struct file *f = range->asma->file;
		int err;

		if (scanned <= ULONG_MAX - size)
			scanned += size;
		else
			scanned = ULONG_MAX;

		if (!f || !f->f_op || !f->f_op->fallocate) {
			range->purged = ASHMEM_WAS_PURGED;
			lru_del(range);
			continue;
		}

		get_file(f);
		atomic_inc(&ashmem_shrink_inflight);
		range->reclaiming = true;
		range->purged = ASHMEM_WAS_PURGED;
		lru_del(range);

		mutex_unlock(&ashmem_mutex);
		err = f->f_op->fallocate(f,
					 FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
					 start, end - start);
		fput(f);

		if (err) {
			/*
			 * Reclaim failed: restore ASHMEM_NOT_PURGED and return
			 * range to the LRU BEFORE clearing ashmem_shrink_inflight
			 * so pin/release waiters observe consistent state.
			 */
			mutex_lock(&ashmem_mutex);
			range->reclaiming = false;
			range->purged = ASHMEM_NOT_PURGED;
			lru_add(range);
			mutex_unlock(&ashmem_mutex);
			if (atomic_dec_and_test(&ashmem_shrink_inflight))
				wake_up_all(&ashmem_shrink_wait);
			return freed;
		}

		WRITE_ONCE(range->reclaiming, false);
		if (atomic_dec_and_test(&ashmem_shrink_inflight))
			wake_up_all(&ashmem_shrink_wait);

		if (freed <= (ULONG_MAX - 1) - size)
			freed += size;
		else
			freed = ULONG_MAX - 1;

		if (scanned >= nr_to_scan)
			return freed;

		if (trylock) {
			if (!mutex_trylock(&ashmem_mutex)) {
				*contended = true;
				return freed;
			}
		} else if (mutex_lock_interruptible(&ashmem_mutex)) {
			*interrupted = true;
			return freed;
		}
	}
	mutex_unlock(&ashmem_mutex);
	return freed;
}

static unsigned long
ashmem_shrink_scan(struct shrinker *shrink, struct shrink_control *sc)
{
	bool contended = false;
	bool interrupted = false;
	unsigned long freed;

	if (!(sc->gfp_mask & __GFP_FS))
		return SHRINK_STOP;

	freed = ashmem_purge_lru(sc->nr_to_scan, true, &contended, &interrupted);
	if (contended && !freed)
		return SHRINK_STOP;
	if (freed == SHRINK_STOP)
		freed--;
	return freed;
}

static unsigned long
ashmem_shrink_count(struct shrinker *shrink, struct shrink_control *sc)
{
	return READ_ONCE(lru_count);
}

static int set_prot_mask(struct ashmem_area *asma, unsigned long prot)
{
	int ret = 0;

	mutex_lock(&ashmem_mutex);

	/*
	 * Does the application expect PROT_READ to imply PROT_EXEC?
	 * Never allow READ_IMPLIES_EXEC to re-add PROT_EXEC once dropped.
	 */
	if ((prot & PROT_READ) && (current->personality & READ_IMPLIES_EXEC) &&
	    (asma->prot_mask & PROT_EXEC))
		prot |= PROT_EXEC;

	/* the user can only remove, not add, protection bits */
	if ((asma->prot_mask & prot) != prot) {
		ret = -EINVAL;
		goto out;
	}

	asma->prot_mask = prot;

out:
	mutex_unlock(&ashmem_mutex);
	return ret;
}

static int set_name(struct ashmem_area *asma, void __user *name)
{
	int len;
	int ret = 0;
	char local_name[ASHMEM_NAME_LEN];

	/* User faults can take mmap_lock, which nests outside ashmem_mutex. */
	len = strncpy_from_user(local_name, name, ASHMEM_NAME_LEN);
	if (len < 0)
		return len;

	mutex_lock(&ashmem_mutex);
	/* cannot change an existing mapping's name */
	if (asma->file)
		ret = -EINVAL;
	else
		strscpy(asma->name + ASHMEM_NAME_PREFIX_LEN, local_name,
			ASHMEM_NAME_LEN);

	mutex_unlock(&ashmem_mutex);
	return ret;
}

static int get_name(struct ashmem_area *asma, void __user *name)
{
	char local_name[ASHMEM_NAME_LEN];
	const char *src;
	size_t len;

	mutex_lock(&ashmem_mutex);
	src = asma->name + ASHMEM_NAME_PREFIX_LEN;
	if (!*src)
		src = ASHMEM_NAME_DEF;
	len = strlen(src) + 1;
	memcpy(local_name, src, len);
	mutex_unlock(&ashmem_mutex);

	return copy_to_user(name, local_name, len) ? -EFAULT : 0;
}

/*
 * ashmem_pin - pin the given ashmem region, returning whether it was
 * previously purged (ASHMEM_WAS_PURGED) or not (ASHMEM_NOT_PURGED).
 *
 * Caller must hold ashmem_mutex.
 */
static int ashmem_pin(struct ashmem_area *asma, size_t pgstart, size_t pgend,
		      struct ashmem_range **new_range)
{
	struct ashmem_range *range, *next;
	int ret = ASHMEM_NOT_PURGED;

	list_for_each_entry_safe(range, next, &asma->unpinned_list, unpinned) {
		/* Stop once all remaining ranges lie below the request. */
		if (range_before_page(range, pgstart))
			break;

		if (!page_range_in_range(range, pgstart, pgend))
			continue;

		ret |= range->purged;
		if (page_range_subsumes_range(range, pgstart, pgend)) {
			range_del(range);
		} else if (range->pgstart >= pgstart) {
			range_shrink(range, pgend + 1, range->pgend);
		} else if (range->pgend <= pgend) {
			range_shrink(range, range->pgstart, pgstart - 1);
		} else {
			/* Pinning the middle splits one range into two. */
			range_alloc(asma, range, range->purged,
				    pgend + 1, range->pgend, new_range);
			range_shrink(range, range->pgstart, pgstart - 1);
			break;
		}
	}

	return ret;
}

/*
 * Count how many disjoint ASHMEM_NOT_PURGED segments will be needed to unpin
 * [pgstart, pgend] without merging across existing ASHMEM_WAS_PURGED ranges.
 *
 * Caller must hold ashmem_mutex.
 */
static size_t ashmem_unpin_segments_needed(struct ashmem_area *asma,
					   size_t pgstart, size_t pgend)
{
	struct ashmem_range *iter;
	size_t cur_start = pgstart, cur_end = pgend;
	size_t needed = 0;
	bool has_rem = true;

	list_for_each_entry(iter, &asma->unpinned_list, unpinned) {
		if (range_before_page(iter, cur_start))
			break;
		if (iter->purged != ASHMEM_WAS_PURGED)
			continue;
		if (!page_range_in_range(iter, cur_start, cur_end))
			continue;
		if (page_range_subsumed_by_range(iter, cur_start, cur_end)) {
			has_rem = false;
			break;
		}
		if (iter->pgend < cur_end)
			needed++;
		if (iter->pgstart <= cur_start) {
			has_rem = false;
			break;
		}
		cur_end = iter->pgstart - 1;
	}
	if (has_rem)
		needed++;
	return needed;
}

static void ashmem_unpin_not_purged_seg(struct ashmem_area *asma,
					size_t pgstart, size_t pgend,
					struct list_head *spare_ranges)
{
	struct ashmem_range *range = NULL, *iter, *next;
	struct ashmem_range *alloc;

	list_for_each_entry_safe(iter, next, &asma->unpinned_list, unpinned) {
		if (range_before_page(iter, pgstart)) {
			range = iter;
			break;
		}
		if (iter->purged != ASHMEM_NOT_PURGED)
			continue;
		if (page_range_subsumed_by_range(iter, pgstart, pgend))
			return;
		if (page_range_in_range(iter, pgstart, pgend)) {
			pgstart = min(iter->pgstart, pgstart);
			pgend = max(iter->pgend, pgend);
			range_del(iter);
		}
	}

	range = list_prepare_entry(range, &asma->unpinned_list, unpinned);
	alloc = list_first_entry(spare_ranges, struct ashmem_range, unpinned);
	list_del_init(&alloc->unpinned);
	range_alloc(asma, range, ASHMEM_NOT_PURGED, pgstart, pgend, &alloc);
}

/*
 * ashmem_unpin - unpin the given range of pages, merging only with existing
 * ranges that share the same ASHMEM_NOT_PURGED state so already-purged ranges
 * never absorb live pages (and never lose LRU reclaimability).
 *
 * Caller must hold ashmem_mutex and provide enough pre-allocated entries in
 * spare_ranges (verified via ashmem_unpin_segments_needed()).
 */
static int ashmem_unpin(struct ashmem_area *asma, size_t pgstart, size_t pgend,
			struct list_head *spare_ranges)
{
	struct ashmem_range *iter, *next;
	size_t cur_start = pgstart, cur_end = pgend;
	bool has_rem = true;

	list_for_each_entry_safe(iter, next, &asma->unpinned_list, unpinned) {
		if (range_before_page(iter, cur_start))
			break;
		if (iter->purged != ASHMEM_WAS_PURGED)
			continue;
		if (!page_range_in_range(iter, cur_start, cur_end))
			continue;
		if (page_range_subsumed_by_range(iter, cur_start, cur_end)) {
			has_rem = false;
			break;
		}
		if (iter->pgend < cur_end)
			ashmem_unpin_not_purged_seg(asma, iter->pgend + 1,
						    cur_end, spare_ranges);
		if (iter->pgstart <= cur_start) {
			has_rem = false;
			break;
		}
		cur_end = iter->pgstart - 1;
	}
	if (has_rem)
		ashmem_unpin_not_purged_seg(asma, cur_start, cur_end,
					    spare_ranges);
	return 0;
}

/*
 * ashmem_get_pin_status - Returns ASHMEM_IS_UNPINNED if _any_ pages in the
 * given interval are unpinned and ASHMEM_IS_PINNED otherwise.
 *
 * Caller must hold ashmem_mutex.
 */
static int ashmem_get_pin_status(struct ashmem_area *asma, size_t pgstart,
				 size_t pgend)
{
	struct ashmem_range *range;
	int ret = ASHMEM_IS_PINNED;

	list_for_each_entry(range, &asma->unpinned_list, unpinned) {
		if (range_before_page(range, pgstart))
			break;
		if (page_range_in_range(range, pgstart, pgend)) {
			ret = ASHMEM_IS_UNPINNED;
			break;
		}
	}

	return ret;
}

static void ashmem_free_spare_ranges(struct list_head *spare_ranges)
{
	struct ashmem_range *r, *tmp;

	list_for_each_entry_safe(r, tmp, spare_ranges, unpinned) {
		list_del(&r->unpinned);
		kmem_cache_free(ashmem_range_cachep, r);
	}
}

static int ashmem_pin_unpin(struct ashmem_area *asma, unsigned long cmd,
			    void __user *p)
{
	struct ashmem_pin pin;
	size_t aligned_size, pgstart, pgend;
	size_t spare_count = 0;
	int ret = -EINVAL;
	struct ashmem_range *range = NULL;
	LIST_HEAD(spare_ranges);

	if (copy_from_user(&pin, p, sizeof(pin)))
		return -EFAULT;

	if (cmd == ASHMEM_PIN) {
		range = kmem_cache_zalloc(ashmem_range_cachep, GFP_KERNEL);
		if (!range)
			return -ENOMEM;
	} else if (cmd == ASHMEM_UNPIN) {
		struct ashmem_range *r =
			kmem_cache_zalloc(ashmem_range_cachep, GFP_KERNEL);
		if (!r)
			return -ENOMEM;
		list_add(&r->unpinned, &spare_ranges);
		spare_count = 1;
	}

	for (;;) {
		for (;;) {
			mutex_lock(&ashmem_mutex);
			if (!atomic_read(&ashmem_shrink_inflight))
				break;
			mutex_unlock(&ashmem_mutex);
			if (wait_event_killable(ashmem_shrink_wait,
						!atomic_read(&ashmem_shrink_inflight))) {
				if (range)
					kmem_cache_free(ashmem_range_cachep, range);
				ashmem_free_spare_ranges(&spare_ranges);
				return -EINTR;
			}
		}

		if (!asma->file)
			goto out_unlock;

		aligned_size = PAGE_ALIGN(asma->size);
		if (pin.offset > aligned_size)
			goto out_unlock;

		/* A zero length covers the remainder, which must fit the 32-bit ABI. */
		if (!pin.len && aligned_size - pin.offset > U32_MAX)
			goto out_unlock;
		if (!pin.len)
			pin.len = aligned_size - pin.offset;
		if (!pin.len || ((pin.offset | pin.len) & ~PAGE_MASK))
			goto out_unlock;
		if (U32_MAX - pin.offset < pin.len || pin.offset + pin.len > aligned_size)
			goto out_unlock;

		pgstart = pin.offset / PAGE_SIZE;
		pgend = pgstart + (pin.len / PAGE_SIZE) - 1;

		if (cmd == ASHMEM_UNPIN) {
			size_t needed = ashmem_unpin_segments_needed(asma, pgstart, pgend);

			if (needed > spare_count) {
				mutex_unlock(&ashmem_mutex);
				while (spare_count < needed) {
					struct ashmem_range *extra =
						kmem_cache_zalloc(ashmem_range_cachep,
								  GFP_KERNEL);
					if (!extra) {
						ashmem_free_spare_ranges(&spare_ranges);
						return -ENOMEM;
					}
					list_add(&extra->unpinned, &spare_ranges);
					spare_count++;
				}
				continue;
			}
		}
		break;
	}

	switch (cmd) {
	case ASHMEM_PIN:
		ret = ashmem_pin(asma, pgstart, pgend, &range);
		break;
	case ASHMEM_UNPIN:
		ret = ashmem_unpin(asma, pgstart, pgend, &spare_ranges);
		break;
	case ASHMEM_GET_PIN_STATUS:
		ret = ashmem_get_pin_status(asma, pgstart, pgend);
		break;
	}

out_unlock:
	mutex_unlock(&ashmem_mutex);
	if (range)
		kmem_cache_free(ashmem_range_cachep, range);
	ashmem_free_spare_ranges(&spare_ranges);

	return ret;
}

static int get_file_id(struct ashmem_area *asma, unsigned long *ino_ptr)
{
	/* Lock around our check to avoid racing with ashmem_mmap(). */
	mutex_lock(&ashmem_mutex);
	if (!asma->file) {
		mutex_unlock(&ashmem_mutex);
		return -EINVAL;
	}
	*ino_ptr = file_inode(asma->file)->i_ino;
	mutex_unlock(&ashmem_mutex);
	return 0;
}

static long ashmem_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct ashmem_area *asma = file->private_data;
	unsigned long ino;
	long ret = -ENOTTY;

	switch (cmd) {
	case ASHMEM_SET_NAME:
		ret = set_name(asma, (void __user *)arg);
		break;
	case ASHMEM_GET_NAME:
		ret = get_name(asma, (void __user *)arg);
		break;
	case ASHMEM_SET_SIZE:
		ret = -EINVAL;
		mutex_lock(&ashmem_mutex);
		if (!asma->file) {
			ret = 0;
			asma->size = (size_t)arg;
		}
		mutex_unlock(&ashmem_mutex);
		break;
	case ASHMEM_GET_SIZE:
		ret = ashmem_area_size(file);
		break;
	case ASHMEM_SET_PROT_MASK:
		ret = set_prot_mask(asma, arg);
		break;
	case ASHMEM_GET_PROT_MASK:
		mutex_lock(&ashmem_mutex);
		ret = asma->prot_mask;
		mutex_unlock(&ashmem_mutex);
		break;
	case ASHMEM_PIN:
	case ASHMEM_UNPIN:
	case ASHMEM_GET_PIN_STATUS:
		ret = ashmem_pin_unpin(asma, cmd, (void __user *)arg);
		break;
	case ASHMEM_PURGE_ALL_CACHES:
		ret = -EPERM;
		if (capable(CAP_SYS_ADMIN)) {
			bool contended = false;
			bool interrupted = false;
			unsigned long purged;

			purged = ashmem_purge_lru(ULONG_MAX, false,
						  &contended, &interrupted);
			if (interrupted && !purged)
				ret = -EINTR;
			else
				ret = (long)min_t(unsigned long, purged,
						  (unsigned long)LONG_MAX);
		}
		break;
	case ASHMEM_GET_FILE_ID:
		ret = get_file_id(asma, &ino);
		if (ret)
			break;

		ret = put_user(ino, (unsigned long __user *)arg) ? -EFAULT : 0;
		break;
	}

	return ret;
}

/* support of 32bit userspace on 64bit platforms */
#ifdef CONFIG_COMPAT
static long compat_ashmem_ioctl(struct file *file, unsigned int cmd,
				unsigned long arg)
{
	struct ashmem_area *asma = file->private_data;
	unsigned long ino;
	long ret;

	switch (cmd) {
	case COMPAT_ASHMEM_SET_SIZE:
		cmd = ASHMEM_SET_SIZE;
		break;
	case COMPAT_ASHMEM_SET_PROT_MASK:
		cmd = ASHMEM_SET_PROT_MASK;
		break;
	case COMPAT_ASHMEM_GET_FILE_ID:
		ret = get_file_id(asma, &ino);
		if (ret)
			return ret;

		return put_user((compat_uptr_t)ino,
				(compat_uptr_t __user *)compat_ptr(arg)) ? -EFAULT : 0;
	}
	return ashmem_ioctl(file, cmd, arg);
}
#endif

#ifdef CONFIG_PROC_FS
static void ashmem_show_fdinfo(struct seq_file *m, struct file *file)
{
	struct ashmem_area *asma = file->private_data;

	mutex_lock(&ashmem_mutex);

	if (asma->file)
		seq_printf(m, "inode:\t%lu\n", file_inode(asma->file)->i_ino);

	if (asma->name[ASHMEM_NAME_PREFIX_LEN] != '\0')
		seq_printf(m, "name:\t%s\n",
			   asma->name + ASHMEM_NAME_PREFIX_LEN);

	seq_printf(m, "size:\t%zu\n", asma->size);

	mutex_unlock(&ashmem_mutex);
}
#endif

static const struct file_operations ashmem_fops = {
	.owner = THIS_MODULE,
	.open = ashmem_open,
	.release = ashmem_release,
	.read_iter = ashmem_read_iter,
	.llseek = ashmem_llseek,
	.mmap = ashmem_mmap,
	.unlocked_ioctl = ashmem_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl = compat_ashmem_ioctl,
#endif
#ifdef CONFIG_PROC_FS
	.show_fdinfo = ashmem_show_fdinfo,
#endif
};

static long ashmem_memfd_get_name(struct file *file, void __user *arg)
{
	struct name_snapshot s;
	char local_name[ASHMEM_NAME_LEN];
	const unsigned char *name;
	size_t name_len, copy_len;

	take_dentry_name_snapshot(&s, file->f_path.dentry);
	name = s.name.name;
	name_len = s.name.len;
	if (s.name.len >= 6 && !memcmp(s.name.name, "memfd:", 6)) {
		name += 6;
		name_len -= 6;
	}
	copy_len = min_t(size_t, name_len, ASHMEM_NAME_LEN - 1);
	memcpy(local_name, name, copy_len);
	local_name[copy_len] = '\0';
	release_dentry_name_snapshot(&s);

	return copy_to_user(arg, local_name, copy_len + 1) ? -EFAULT : 0;
}

/* Called by shmem for ashmem ioctls on memfds. */
long ashmem_memfd_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	bool is_writable, should_be_writable;
	long seals, ret;

#ifdef CONFIG_COMPAT
	switch (cmd) {
	case COMPAT_ASHMEM_SET_SIZE:
		cmd = ASHMEM_SET_SIZE;
		break;
	case COMPAT_ASHMEM_SET_PROT_MASK:
		cmd = ASHMEM_SET_PROT_MASK;
		break;
	case COMPAT_ASHMEM_GET_FILE_ID:
		return put_user((compat_uptr_t)file_inode(file)->i_ino,
				(compat_uptr_t __user *)compat_ptr(arg)) ? -EFAULT : 0;
	}
#endif
	switch (cmd) {
	case ASHMEM_GET_NAME:
		return ashmem_memfd_get_name(file, (void __user *)arg);
	case ASHMEM_GET_SIZE:
		return i_size_read(file_inode(file));
	case ASHMEM_SET_PROT_MASK:
		seals = memfd_fcntl(file, F_GET_SEALS, 0);
		if (seals < 0)
			return seals;
		is_writable = !(seals & (F_SEAL_WRITE | F_SEAL_FUTURE_WRITE));
		should_be_writable = (arg & PROT_WRITE) != 0;
		if (!is_writable && should_be_writable)
			return -EINVAL;
		if (is_writable && !should_be_writable) {
			ret = memfd_fcntl(file, F_ADD_SEALS, F_SEAL_FUTURE_WRITE);
			if (ret < 0)
				return ret;
		}
		return 0;
	case ASHMEM_GET_PROT_MASK:
		seals = memfd_fcntl(file, F_GET_SEALS, 0);
		if (seals < 0)
			return seals;
		return PROT_READ | PROT_EXEC |
		       (!(seals & (F_SEAL_WRITE | F_SEAL_FUTURE_WRITE)) ? PROT_WRITE : 0);
	case ASHMEM_GET_FILE_ID: {
		unsigned long ino = file_inode(file)->i_ino;

		return put_user(ino, (unsigned long __user *)arg) ? -EFAULT : 0;
	}
	case ASHMEM_PIN:
		return ASHMEM_NOT_PURGED;
	case ASHMEM_UNPIN:
		return 0;
	case ASHMEM_GET_PIN_STATUS:
		return ASHMEM_IS_PINNED;
	case ASHMEM_PURGE_ALL_CACHES:
		return capable(CAP_SYS_ADMIN) ? 0 : -EPERM;
	case ASHMEM_SET_NAME:
	case ASHMEM_SET_SIZE:
		return -EINVAL;
	default:
		return -ENOTTY;
	}
}

bool is_ashmem_file(struct file *file)
{
	return file && file->f_op == &ashmem_fops;
}
EXPORT_SYMBOL_GPL(is_ashmem_file);

int ashmem_area_name(struct file *file, char *name)
{
	struct ashmem_area *asma;

	if (!name || !is_ashmem_file(file))
		return -EINVAL;

	asma = file->private_data;
	mutex_lock(&ashmem_mutex);
	strscpy(name, asma->name[ASHMEM_NAME_PREFIX_LEN] != '\0' ?
		asma->name : ASHMEM_NAME_DEF, ASHMEM_FULL_NAME_LEN);
	mutex_unlock(&ashmem_mutex);
	return 0;
}
EXPORT_SYMBOL_GPL(ashmem_area_name);

long ashmem_area_size(struct file *file)
{
	struct ashmem_area *asma;
	long size;

	if (!is_ashmem_file(file))
		return 0;

	asma = file->private_data;
	mutex_lock(&ashmem_mutex);
	size = (long)asma->size;
	mutex_unlock(&ashmem_mutex);
	return size;
}
EXPORT_SYMBOL_GPL(ashmem_area_size);

struct file *ashmem_area_vmfile(struct file *file)
{
	struct ashmem_area *asma;
	struct file *vmfile;

	if (!is_ashmem_file(file))
		return NULL;

	asma = file->private_data;
	mutex_lock(&ashmem_mutex);
	vmfile = asma->file;
	if (vmfile)
		get_file(vmfile);
	mutex_unlock(&ashmem_mutex);
	return vmfile;
}
EXPORT_SYMBOL_GPL(ashmem_area_vmfile);

static struct miscdevice ashmem_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "ashmem",
	.fops = &ashmem_fops,
};

static int __init ashmem_init(void)
{
	int ret = -ENOMEM;

	ashmem_area_cachep = kmem_cache_create("ashmem_area_cache",
					       sizeof(struct ashmem_area),
					       0, 0, NULL);
	if (!ashmem_area_cachep)
		return -ENOMEM;

	ashmem_range_cachep = kmem_cache_create("ashmem_range_cache",
						sizeof(struct ashmem_range),
						0, SLAB_RECLAIM_ACCOUNT, NULL);
	if (!ashmem_range_cachep)
		goto out_free_area;

	ashmem_shrinker = shrinker_alloc(0, "android-ashmem");
	if (!ashmem_shrinker)
		goto out_free_range;

	ashmem_shrinker->count_objects = ashmem_shrink_count;
	ashmem_shrinker->scan_objects = ashmem_shrink_scan;
	ashmem_shrinker->seeks = DEFAULT_SEEKS * 4;
	shrinker_register(ashmem_shrinker);

	ret = misc_register(&ashmem_misc);
	if (!ret)
		return 0;

	shrinker_free(ashmem_shrinker);
out_free_range:
	kmem_cache_destroy(ashmem_range_cachep);
out_free_area:
	kmem_cache_destroy(ashmem_area_cachep);
	return ret;
}
device_initcall(ashmem_init);
''')
PY

python3 - "$kernel_root/mm/page_alloc.c" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
source = path.read_text()
if "__alloc_frozen_pages_noprof(" in source:
    already = re.search(
        r"struct page \*__alloc_frozen_pages_noprof\([^)]*\)\s*\{\n\tstruct page \*page = NULL;",
        source,
    )
    if not already:
        source, count = re.subn(
            r"(struct page \*__alloc_frozen_pages_noprof\([^)]*\)\s*\{\n\tstruct page \*page);",
            r"\1 = NULL;",
            source,
            count=1,
        )
        if count != 1:
            raise SystemExit("Could not initialize page = NULL in __alloc_frozen_pages_noprof")
        path.write_text(source)
PY

if [[ "${INCLUDE_KSU:-true}" == "true" ]]; then
    ksu_rev="${KSU_REV:-419f6772d3a9f6c592f7135ebb19e477b6ff904b}"
    ksu_setup_sha256="${KSU_SETUP_SHA256-7bacc8eb765e43f00bc751c41d72e727ba8dcbf22b9cdfad5849ebbcc8af0c1e}"
    if [[ ! "$ksu_rev" =~ ^[A-Za-z0-9._-]+$ || "$ksu_rev" == *..* ]]; then
        printf 'Invalid KernelSU revision: %s\n' "$ksu_rev" >&2
        exit 1
    fi
    if [[ -z "$ksu_setup_sha256" ]]; then
        printf 'Missing KernelSU setup SHA-256 digest.\n' >&2
        exit 1
    fi
    setup_script="$(mktemp)"
    trap 'rm -f -- "$setup_script"' EXIT
    curl -fLSs "https://raw.githubusercontent.com/tiann/KernelSU/${ksu_rev}/kernel/setup.sh" -o "$setup_script"
    if ! printf '%s  %s\n' "$ksu_setup_sha256" "$setup_script" | sha256sum --check --status; then
        printf 'KernelSU setup SHA-256 verification failed.\n' >&2
        exit 1
    fi
    bash -- "$setup_script" "$ksu_rev"
fi
