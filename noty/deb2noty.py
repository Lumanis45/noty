#!/usr/bin/env python3
"""
deb2noty.py - Generate NotyLinux YAML repositories from:
  1) A Debian Packages index (Packages / Packages.xz / Packages.gz)
  2) A directory of standalone/third-party .deb files (--scan-dir, e.g. Steam, Discord, VS Code)

Examples:
  # From Debian 12 Packages.xz index:
  ./noty/deb2noty.py --mirror http://178.165.27.169:8002 \
    --index ./debian12-mirror/dists/bookworm/main/binary-amd64/Packages.xz \
    --exclude base-files --exclude debconf -o ./noty/debian12-repo.yml --all

  # From a folder of custom / third-party .deb packages:
  ./noty/deb2noty.py --scan-dir ./debian12-mirror/extra \
    --mirror http://178.165.27.169:8002/extra \
    -o ./debian12-mirror/extra-repo.yml
"""

import argparse
import gzip
import hashlib
import io
import lzma
import os
import re
import subprocess
import sys
import tarfile
import urllib.request
from collections import Counter, deque

DEFAULT_MIRROR = "http://deb.debian.org/debian"
DEFAULT_SUITE = "bookworm"
DEFAULT_COMPONENT = "main"
DEFAULT_ARCH = "amd64"


def open_index(path: str):
    if path.endswith(".xz"):
        return lzma.open(path, "rt", encoding="utf-8", errors="replace")
    if path.endswith(".gz"):
        return gzip.open(path, "rt", encoding="utf-8", errors="replace")
    return open(path, "rt", encoding="utf-8", errors="replace")


def parse_packages(stream) -> dict:
    """Parse Debian RFC822-style Packages index into {pkg_name: dict}."""
    pkgs = {}
    cur = {}
    last_key = None

    for line in stream:
        line = line.rstrip("\n")
        if not line:
            if "Package" in cur:
                pkgs[cur["Package"]] = cur
            cur = {}
            last_key = None
            continue
        if line[0] in (" ", "\t"):
            if last_key:
                cur[last_key] += "\n" + line.strip()
            continue
        if ":" in line:
            k, v = line.split(":", 1)
            cur[k.strip()] = v.strip()
            last_key = k.strip()

    if "Package" in cur:
        pkgs[cur["Package"]] = cur
    return pkgs


def parse_control_text(text: str) -> dict:
    """Parse a single Debian control file into a dict."""
    cur = {}
    last_key = None
    for line in text.splitlines():
        if not line:
            continue
        if line[0] in (" ", "\t"):
            if last_key:
                cur[last_key] += "\n" + line.strip()
            continue
        if ":" in line:
            k, v = line.split(":", 1)
            cur[k.strip()] = v.strip()
            last_key = k.strip()
    return cur


def extract_deb_control(deb_path: str) -> dict:
    """Read control metadata directly from a .deb (ar archive) without dpkg."""
    with open(deb_path, "rb") as f:
        magic = f.read(8)
        if magic != b"!<arch>\n":
            raise ValueError(f"Not a valid .deb/ar archive: {deb_path}")

        control_member = None
        control_data = None
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                break
            name = hdr[0:16].decode("ascii", errors="replace").strip().rstrip("/")
            size = int(hdr[48:58].decode("ascii").strip())
            data = f.read(size)
            if size % 2 == 1:
                f.read(1)  # ar 2-byte alignment padding
            if name.startswith("control.tar"):
                control_member = name
                control_data = data
                break

    if not control_member or control_data is None:
        raise ValueError(f"No control.tar.* found in {deb_path}")

    if control_member.endswith(".zst"):
        proc = subprocess.run(["zstd", "-dc"], input=control_data, capture_output=True, check=True)
        tar_bytes = proc.stdout
        mode = "r:"
    elif control_member.endswith(".xz"):
        tar_bytes = lzma.decompress(control_data)
        mode = "r:"
    elif control_member.endswith(".gz"):
        tar_bytes = gzip.decompress(control_data)
        mode = "r:"
    else:
        tar_bytes = control_data
        mode = "r:*"

    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode=mode) as tf:
        for member in tf.getmembers():
            if member.name.lstrip("./") == "control":
                cf = tf.extractfile(member)
                if cf is not None:
                    return parse_control_text(cf.read().decode("utf-8", errors="replace"))

    raise ValueError(f"No 'control' file found inside {control_member} of {deb_path}")


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_dep_names(raw: str, available: dict = None, provides_map: dict = None) -> list:
    """Extract primary package dependency specs (preserving >= and = version constraints)."""
    if not raw:
        return []
    result = []
    seen_names = set()
    for part in raw.split(","):
        part = part.strip()
        if not part:
            continue
        chosen_name = None
        chosen_spec = None
        for alt in part.split("|"):
            alt = alt.strip()
            m = re.match(r"^([A-Za-z0-9.+_-]+)(?::[A-Za-z0-9_-]+)?(?:\s*\(\s*(>=|=)\s*([^)\s]+)\s*\))?", alt)
            if not m:
                continue
            name, op, ver = m.group(1), m.group(2), m.group(3)
            resolved_name = None
            if available is None:
                resolved_name = name
                via_provides = False
            elif name in available:
                resolved_name = name
                via_provides = False
            elif provides_map and name in provides_map:
                resolved_name = provides_map[name]
                via_provides = True
            if resolved_name:
                chosen_name = resolved_name
                if not via_provides and op == ">=" and ver:
                    chosen_spec = f"{resolved_name}>={ver}"
                elif not via_provides and op == "=" and ver:
                    chosen_spec = f"{resolved_name}@{ver}"
                else:
                    chosen_spec = resolved_name
                break
        if chosen_name and chosen_name not in seen_names:
            seen_names.add(chosen_name)
            result.append(chosen_spec)
    return result


def build_provides_map(pkgs: dict) -> dict:
    pmap = {}
    for name, meta in pkgs.items():
        prov = meta.get("Provides", "")
        if not prov:
            continue
        for item in prov.split(","):
            vname = re.split(r"[\s(:]", item.strip(), maxsplit=1)[0]
            if vname and vname not in pmap:
                pmap[vname] = name
    return pmap


def yaml_quote(s: str) -> str:
    if re.fullmatch(r"[A-Za-z0-9._+@/>=-]+", s) and not s[0].isdigit() and s[0] not in (">", "@", "-"):
        return s
    escaped = s.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def run_scan_dir(args):
    scan_root = os.path.abspath(args.scan_dir)
    if not os.path.isdir(scan_root):
        print(f"Error: directory not found: {scan_root}", file=sys.stderr)
        sys.exit(1)

    deb_files = []
    for root, _, files in os.walk(scan_root):
        for fn in sorted(files):
            if fn.endswith(".deb"):
                deb_files.append(os.path.join(root, fn))
    deb_files.sort()

    excluded = set(args.exclude)
    entries = []
    name_counts = Counter()

    for deb_path in deb_files:
        try:
            meta = extract_deb_control(deb_path)
        except Exception as e:
            print(f"Warning: skipping '{deb_path}': {e}", file=sys.stderr)
            continue
        pkg = meta.get("Package", "").strip()
        if not pkg or pkg in excluded:
            continue
        ver = meta.get("Version", "0.0").strip()
        rel = os.path.relpath(deb_path, scan_root).replace(os.sep, "/")
        sha = sha256_file(deb_path)
        deps = parse_dep_names(meta.get("Pre-Depends", ""))
        for d in parse_dep_names(meta.get("Depends", "")):
            if d not in deps:
                deps.append(d)
        deps = [d for d in deps if re.split(r"(@|>=)", d, maxsplit=1)[0] not in (pkg, *excluded)]
        entries.append((pkg, ver, rel, sha, deps))
        name_counts[pkg] += 1

    mirror = args.mirror.rstrip("/")
    lines = [
        f"# Auto-generated by deb2noty.py --scan-dir ({len(entries)} packages)",
        "",
        "packages:",
    ]

    for pkg, ver, rel, sha, deps in sorted(entries, key=lambda x: (x[0], x[1])):
        key = f"{pkg}@{ver}" if name_counts[pkg] > 1 else pkg
        url = f"{mirror}/{rel}" if mirror else rel
        lines.append(f"  {yaml_quote(key)}:")
        lines.append(f"    version: {yaml_quote(ver)}")
        lines.append(f"    source: [deb, {url}]")
        lines.append(f"    hash: [sha256, {sha}]")
        if deps:
            dep_str = ", ".join(yaml_quote(d) for d in deps)
            lines.append(f"    deps: [{dep_str}]")

    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, "w", encoding="utf-8") as out:
        out.write("\n".join(lines) + "\n")

    print(f">>> Indexed {len(entries)} .deb package(s) from {scan_root} -> {args.output}", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser(description="Convert Debian Packages index or .deb folder to NotyLinux YAML repo.")
    ap.add_argument("--mirror", default=DEFAULT_MIRROR, help=f"Base mirror URL (default: {DEFAULT_MIRROR})")
    ap.add_argument("--suite", default=DEFAULT_SUITE, help=f"Debian suite (default: {DEFAULT_SUITE})")
    ap.add_argument("--component", default=DEFAULT_COMPONENT, help=f"Component (default: {DEFAULT_COMPONENT})")
    ap.add_argument("--arch", default=DEFAULT_ARCH, help=f"Architecture (default: {DEFAULT_ARCH})")
    ap.add_argument("--index", help="Path to local Packages / Packages.xz / Packages.gz file")
    ap.add_argument("--fetch", action="store_true", help="Download Packages.xz from mirror")
    ap.add_argument("--cache", default="/tmp/debian12-Packages.xz", help="Cache path when using --fetch")
    ap.add_argument("--scan-dir", help="Scan a folder of standalone .deb files (e.g. Steam, Discord)")
    ap.add_argument("--all", action="store_true", help="Export all packages in the index")
    ap.add_argument("--no-deps", action="store_true", help="Do not pull transitive dependencies")
    ap.add_argument("--exclude", action="append", default=[], help="Package names to skip (can repeat)")
    ap.add_argument("-o", "--output", required=True, help="Output YAML file path")
    ap.add_argument("packages", nargs="*", help="Package names to include (with transitive deps)")
    args = ap.parse_args()

    if args.scan_dir:
        run_scan_dir(args)
        return

    if not args.all and not args.packages:
        ap.error("Specify package names, --all, or --scan-dir <dir>.")

    index_path = args.index
    if args.fetch:
        url = f"{args.mirror.rstrip('/')}/dists/{args.suite}/{args.component}/binary-{args.arch}/Packages.xz"
        if not os.path.exists(args.cache):
            print(f">>> Fetching {url} -> {args.cache}", file=sys.stderr)
            urllib.request.urlretrieve(url, args.cache)
        else:
            print(f">>> Using cached index: {args.cache}", file=sys.stderr)
        index_path = args.cache

    if not index_path or not os.path.exists(index_path):
        ap.error("Provide --index <file>, --fetch, or --scan-dir <dir>.")

    print(f">>> Parsing {index_path}...", file=sys.stderr)
    with open_index(index_path) as f:
        all_pkgs = parse_packages(f)
    print(f">>> Loaded {len(all_pkgs)} packages from index.", file=sys.stderr)

    provides_map = build_provides_map(all_pkgs)
    excluded = set(args.exclude)

    if args.all:
        selected_names = sorted(k for k in all_pkgs.keys() if k not in excluded)
    else:
        selected = set()
        q = deque()
        for req in args.packages:
            if req in all_pkgs:
                q.append(req)
            elif req in provides_map:
                q.append(provides_map[req])
            else:
                print(f"Warning: package '{req}' not found in index.", file=sys.stderr)

        while q:
            name = q.popleft()
            if name in selected or name in excluded or name not in all_pkgs:
                continue
            selected.add(name)
            if not args.no_deps:
                meta = all_pkgs[name]
                deps = parse_dep_names(meta.get("Pre-Depends", ""), all_pkgs, provides_map)
                deps += parse_dep_names(meta.get("Depends", ""), all_pkgs, provides_map)
                for d in deps:
                    if d not in selected and d not in excluded:
                        q.append(d)
        selected_names = sorted(selected)

    mirror = args.mirror.rstrip("/")
    lines = [
        f"# Auto-generated by deb2noty.py from Debian {args.suite}/{args.component} ({args.arch})",
        f"# Packages: {len(selected_names)}",
        "",
        "packages:",
    ]

    for name in selected_names:
        meta = all_pkgs[name]
        ver = meta.get("Version", "0.0")
        filename = meta.get("Filename", "")
        sha256 = meta.get("SHA256", "")
        deps = parse_dep_names(meta.get("Pre-Depends", ""), all_pkgs, provides_map)
        for d in parse_dep_names(meta.get("Depends", ""), all_pkgs, provides_map):
            if d not in deps:
                deps.append(d)
        deps = [d for d in deps if re.split(r"(@|>=)", d, maxsplit=1)[0] not in (name, *excluded)]

        url = f"{mirror}/{filename}"
        lines.append(f"  {yaml_quote(name)}:")
        lines.append(f"    version: {yaml_quote(ver)}")
        lines.append(f"    source: [deb, {url}]")
        if sha256:
            lines.append(f"    hash: [sha256, {sha256}]")
        if deps:
            dep_str = ", ".join(yaml_quote(d) for d in deps)
            lines.append(f"    deps: [{dep_str}]")

    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, "w", encoding="utf-8") as out:
        out.write("\n".join(lines) + "\n")

    print(f">>> Wrote {len(selected_names)} packages to {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
