#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 unkernel contributors
#
# Build and run the Akuma-on-kwemu proof of concept: a different kernel (Akuma, Rust, wasm64) in place of Linux,
# driving the same kwemu CPU through include/kw_emu.h. See README.md.
#
#   poc/akuma/build.sh [--akuma DIR] build      kwemu + guests (zig), the Akuma wasm module (cargo), the site
#   poc/akuma/build.sh [--akuma DIR] test       build, then run the guests in headless Chrome and check them
#   poc/akuma/build.sh [--akuma DIR] run ELF [ARG...]   build, then run one guest (a name in the site dir)
#   poc/akuma/build.sh [--akuma DIR] apk-demo   Alpine's static apk installs a local package (fetches two files once)
#
# Environment: ZIG (Zig 0.16; else vendor/toolchain/zig-dl/*/zig, else PATH), OUT (default vendor/build/akuma-poc),
# LIVE (the live.akuma.sh checkout with the JS host, default ../live.akuma.sh),
# CHROME. AKUMA is the Akuma checkout (default ../akuma), on a branch with crates/akuma-kernel-wasm.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
akuma="${AKUMA:-$root/../akuma}"
# live.akuma.sh holds the JS host (site/host.js, site/jit-host.js), the Node runner (site/run-node.mjs) and the relay
# (scripts/serve.py).
live="${LIVE:-$root/../live.akuma.sh}"
if [ "${1:-}" = --akuma ]; then akuma="$(cd "$2" && pwd)"; shift 2; fi
out="${OUT:-$root/vendor/build/akuma-poc}"
zig="${ZIG:-$(ls "$root"/vendor/toolchain/zig-dl/*/zig 2>/dev/null | head -1 || true)}"
[ -n "$zig" ] || zig="$(command -v zig || true)"
[ -x "$zig" ] || { echo "zig 0.16 not found (set ZIG=)" >&2; exit 1; }
[ -f "$live/site/host.js" ] || { echo "$live has no site/host.js (clone live.akuma.sh next to this checkout, or LIVE=DIR)" >&2; exit 1; }
[ -d "$akuma/crates/akuma-kernel-wasm" ] || { echo "$akuma has no crates/akuma-kernel-wasm (check out the unkernel-poc branch, or --akuma DIR)" >&2; exit 1; }

build() {
	mkdir -p "$out"
	# kwemu as a wasm64 static archive, and the A64 test guests. (`install` builds everything in build.zig;
	# the second run is a cache hit.)
	(cd "$root" && "$zig" build -Doptimize=ReleaseFast --prefix "$out/zig")
	# The Akuma kernel for wasm64: nightly + build-std, pinned by the akuma checkout's rust-toolchain.toml.
	# With kwemu's JIT tier (kwemu-jit.o; hot guest blocks become wasm through live.akuma.sh's site/jit-host.js) unless KWEMU_JIT=0,
	# which links the interpreter alone (libkwemu.a), as kernel/build.sh does for Linux.
	if [ "${KWEMU_JIT:-1}" = 0 ]; then
		(cd "$akuma" && KWEMU_LIB_DIR="$out/zig/lib" CARGO_TARGET_DIR="$out/cargo" \
			cargo rustc --release -Zbuild-std=core,alloc --target wasm64-unknown-unknown -p akuma-kernel-wasm --crate-type cdylib)
	else
		(cd "$akuma" && KWEMU_JIT_OBJ="$out/zig/lib/kwemu-jit.o" CARGO_TARGET_DIR="$out/cargo" \
			cargo rustc --release -Zbuild-std=core,alloc --target wasm64-unknown-unknown -p akuma-kernel-wasm --crate-type cdylib)
	fi
	local site="$out/site"
	rm -rf "$site"
	mkdir -p "$site"
	cp "$here/index.html" "$here/shell.html" "$here/testnet.mjs" "$live/site/host.js" "$live/site/jit-host.js" "$live/site/package.json" "$live/site/run-node.mjs" "$site/"
	# xterm.js for shell.html, from the npm registry once (cached under $out/dl), so the site needs no CDN.
	if [ ! -f "$out/dl/xterm/package/lib/xterm.js" ] || [ ! -f "$out/dl/xterm-fit/package/lib/addon-fit.js" ]; then
		mkdir -p "$out/dl/xterm" "$out/dl/xterm-fit"
		curl -sSfL https://registry.npmjs.org/@xterm/xterm/-/xterm-5.5.0.tgz | tar -xz -C "$out/dl/xterm"
		curl -sSfL https://registry.npmjs.org/@xterm/addon-fit/-/addon-fit-0.10.0.tgz | tar -xz -C "$out/dl/xterm-fit"
	fi
	cp "$out/dl/xterm/package/lib/xterm.js" "$out/dl/xterm/package/css/xterm.css" "$out/dl/xterm-fit/package/lib/addon-fit.js" "$site/"
	cp "$out/cargo/wasm64-unknown-unknown/release/akuma_kernel_wasm.wasm" "$site/akuma.wasm"
	cp "$out"/zig/guest/a64/*.elf "$site/"
	# A guest of our own for the file system, built with zig's musl (static aarch64), and the archive it reads.
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$site/fstest.elf" "$here/guest/fstest.c"
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$site/pipetest.elf" "$here/guest/pipetest.c"
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$site/sigtest.elf" "$here/guest/sigtest.c"
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$site/nettest.elf" "$here/guest/nettest.c"
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$site/httpget.elf" "$here/guest/httpget.c"
	# The root file system: poc/akuma/rootfs plus the programs built here (/bin/echoargs).
	rm -rf "$out/rootfs-stage" && cp -r "$here/rootfs" "$out/rootfs-stage"
	"$zig" cc -target aarch64-linux-musl -O2 -static -o "$out/rootfs-stage/bin/echoargs" "$here/guest/echoargs.c"
	# Dynamic linking: Alpine's own ld-musl (the interpreter), two shared libraries, and a program that needs them.
	mkdir -p "$out/dl" "$out/rootfs-stage/lib"
	if [ ! -f "$out/dl/ld-musl-aarch64.so.1" ]; then
		curl -sfL "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/musl-1.2.6-r3.apk" -o "$out/dl/musl.apk"
		mkdir -p "$out/dl/musl" && tar -xzi -f "$out/dl/musl.apk" -C "$out/dl/musl" 2>/dev/null
		cp "$out/dl/musl/lib/ld-musl-aarch64.so.1" "$out/dl/"
	fi
	# Alpine's static busybox (a shell and ~100 tools) and static apk, so a page can script `sh -c "apk add ...; ..."`.
	local base=https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64
	if [ ! -f "$out/dl/busybox.static" ] || [ ! -f "$out/dl/apk.static" ]; then
		local index bb ap
		index=$(curl -sSfL "$base/")
		bb=$(grep -o 'busybox-static-[0-9][^"]*\.apk' <<<"$index" | head -1)
		ap=$(grep -o 'apk-tools-static-[0-9][^"]*\.apk' <<<"$index" | head -1)
		curl -sSfL -o "$out/dl/busybox-static.apk" "$base/$bb"
		curl -sSfL -o "$out/dl/apk-tools-static.apk" "$base/$ap"
		mkdir -p "$out/dl/bb" "$out/dl/ap"
		tar -xzi -f "$out/dl/busybox-static.apk" -C "$out/dl/bb" 2>/dev/null
		tar -xzi -f "$out/dl/apk-tools-static.apk" -C "$out/dl/ap" 2>/dev/null
		cp "$out/dl/bb/bin/busybox.static" "$out/dl/busybox.static"
		cp "$out/dl/ap/sbin/apk.static" "$out/dl/apk.static"
	fi
	cp "$out/dl/busybox.static" "$out/rootfs-stage/bin/busybox"
	cp "$out/dl/apk.static" "$out/rootfs-stage/bin/apk"
	cp "$out/dl/busybox.static" "$site/busybox.elf"
	for t in sh ash tty stty clear reset ls cat cp mv rm mkdir rmdir echo grep egrep sed awk head tail wc sort uniq tr cut date sleep ps kill env true false test '[' expr uname id pwd touch chmod ln df du find xargs tar gzip gunzip zcat wget nc nslookup hexdump od diff basename dirname tee which printf stat readlink realpath vi less more tail yes seq free uptime whoami hostname time timeout; do
		ln -sf busybox "$out/rootfs-stage/bin/$t"
	done
	mkdir -p "$out/rootfs-stage/etc/apk" "$out/rootfs-stage/tmp" "$out/rootfs-stage/root" "$out/rootfs-stage/usr/bin" "$out/rootfs-stage/usr/lib" "$out/rootfs-stage/var"
	echo "http://dl-cdn.alpinelinux.org/alpine/latest-stable/main" >"$out/rootfs-stage/etc/apk/repositories"
	echo aarch64 >"$out/rootfs-stage/etc/apk/arch"
	# What `apk update` / `apk add` need of a root: Alpine's signing keys and an empty package database.
	"$here/fetch-pkgs.py" "$out/rootfs-stage" alpine-keys >/dev/null
	mkdir -p "$out/rootfs-stage/lib/apk/db" "$out/rootfs-stage/var/cache/apk"
	: >"$out/rootfs-stage/lib/apk/db/installed"
	: >"$out/rootfs-stage/lib/apk/db/triggers"
	: >"$out/rootfs-stage/etc/apk/world"
	cp "$out/dl/ld-musl-aarch64.so.1" "$out/rootfs-stage/lib/"
	ln -sf ld-musl-aarch64.so.1 "$out/rootfs-stage/lib/libc.musl-aarch64.so.1"
	"$zig" cc -target aarch64-linux-musl -O2 -shared -fPIC -Wl,-soname,libfoo.so -o "$out/rootfs-stage/lib/libfoo.so" "$here/guest/libfoo.c"
	"$zig" cc -target aarch64-linux-musl -O2 -shared -fPIC -Wl,-soname,libbar.so -o "$out/rootfs-stage/lib/libbar.so" "$here/guest/libbar.c"
	"$zig" cc -target aarch64-linux-musl -O2 -o "$site/dyntest.elf" "$here/guest/dyntest.c" -L"$out/rootfs-stage/lib" -lfoo
	tar --format=ustar --owner=0 --group=0 --numeric-owner -cf "$site/rootfs.tar" -C "$out/rootfs-stage" .
	# The same plus what `apk add curl` installs, unpacked ahead of time (rootfs-curl.tar): a run need not install it.
	rm -rf "$out/rootfs-curl" && cp -a "$out/rootfs-stage" "$out/rootfs-curl"
	"$here/fetch-pkgs.py" "$out/rootfs-curl" ca-certificates-bundle brotli-libs c-ares libcrypto3 libunistring libidn2 nghttp2-libs libpsl libssl3 zlib zstd-libs libcurl curl >/dev/null
	tar --format=ustar --owner=0 --group=0 --numeric-owner -cf "$site/rootfs-curl.tar" -C "$out/rootfs-curl" .
	# Akuma's own userspace (static aarch64-unknown-none ELFs on libakuma), when the checkout has built them.
	local u="$akuma/userspace/target/aarch64-unknown-none/release"
	for p in hello echo2; do [ -f "$u/$p" ] && cp "$u/$p" "$site/akuma-$p"; done
	true
}

# name  expected-exit  expected-output-substring  [args...]
cases=(
	"hello.elf 42 tls=42 one two"
	"akuma-echo2 0 Goodbye"
	"akuma-hello 0 hello:\\ done 2 10"
	"inttest.elf 0 inttest\\ done"
	"cryptotest.elf 0 0\\ failure"
	"atomictest.elf 0 all\\ ok"
	"lsetest.elf 0 0\\ failure"
	"fptest.elf 0 0\\ known-answer\\ failure"
	"simdtest.elf 0 words"
	"simdfptest.elf 0 0\\ known-answer\\ failure"
	"simdmovetest.elf 0 0\\ failure"
	"fstest.elf 7 fstest\\ ok"
	"pipetest.elf 7 pipetest\\ ok"
	"sigtest.elf 7 sigtest\\ ok"
	"nettest.elf 7 nettest\\ ok"
	"dyntest.elf 7 dyntest\\ ok"
)

test_all() {
	local fail=0 name want sub log
	for c in "${cases[@]}"; do
		eval "set -- $c"
		name=$1 want=$2 sub=$3
		shift 3
		[ -f "$out/site/$name" ] || { echo "skip $name (not built)"; continue; }
		log="$(mktemp)"
		args=()
		for a in "$@"; do args+=("--arg=$a"); done
		[ "$name" = nettest.elf ] && args+=(--net test)
		set +e
		"$here/run-chrome.py" "$out/site" --rootfs rootfs.tar --elf "$name" "${args[@]}" >"$log" 2>"$log.err"
		got=$?
		set -e
		if [ "$got" = "$want" ] && grep -aqF -- "$sub" "$log"; then
			echo "ok   $name (exit $got)"
		else
			echo "FAIL $name: exit $got (want $want), looking for '$sub'"
			head -c 600 "$log" "$log.err" | sed 's/^/     /'
			fail=1
		fi
		rm -f "$log" "$log.err"
	done
	# The interactive page: xterm.js keys through the kernel's terminal (line discipline, echo, ^C to a handler).
	log="$(mktemp)"
	set +e
	"$here/run-chrome.py" "$out/site" --page shell.html --rootfs rootfs.tar \
		--keys 'stty size; [ -t 0 ] && echo is-a-tty; tty\nps\nsleep 30\n~\x03\necho after-$?\nexit 5' >"$log" 2>"$log.err"
	got=$?
	set -e
	if [ "$got" = 5 ] && grep -aq 'is-a-tty' "$log" && grep -aq '^/dev/console' "$log" && grep -aqE '^ +1 root .* -sh' "$log" && grep -aq 'after-130' "$log"; then
		echo "ok   shell.html (exit $got)"
	else
		echo "FAIL shell.html: exit $got (want 5), looking for is-a-tty, /dev/console, ps's pid 1 and after-130"
		head -c 1200 "$log" "$log.err" | sed 's/^/     /'
		fail=1
	fi
	rm -f "$log" "$log.err"
	return $fail
}

# Alpine's own static apk, installing a package from a local file into a scratch root on the kernel (needs network
# once, to fetch apk-tools-static and one small package from dl-cdn.alpinelinux.org; cached under $out/dl).
apk_demo() {
	build
	local dl="$out/dl" base=https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64
	mkdir -p "$dl"
	if [ ! -f "$dl/apk.static" ] || [ ! -f "$dl/ca.apk" ]; then
		local index apkpkg capkg
		index=$(curl -sSfL "$base/")
		apkpkg=$(grep -o 'apk-tools-static-[^"]*\.apk' <<<"$index" | head -1)
		capkg=$(grep -o 'ca-certificates-bundle-[0-9][^"]*\.apk' <<<"$index" | head -1)
		curl -sSfL -o "$dl/apk-tools-static.apk" "$base/$apkpkg"
		curl -sSfL -o "$dl/ca.apk" "$base/$capkg"
		tar xzf "$dl/apk-tools-static.apk" -C "$dl" sbin/apk.static 2>/dev/null
		mv "$dl/sbin/apk.static" "$dl/apk.static"
	fi
	rm -rf "$out/apk-stage"
	cp -r "$out/rootfs-stage" "$out/apk-stage"
	mkdir -p "$out/apk-stage/sbin" "$out/apk-stage/pkg" "$out/apk-stage/tmp"
	cp "$dl/apk.static" "$out/apk-stage/sbin/apk"
	cp "$dl/ca.apk" "$out/apk-stage/pkg/ca.apk"
	tar --format=ustar --owner=0 --group=0 --numeric-owner -cf "$out/site/apk.tar" -C "$out/apk-stage" .
	cp "$dl/apk.static" "$out/site/apk.static"
	"$here/run-chrome.py" "$out/site" --rootfs apk.tar --elf apk.static \
		--arg=--root --arg=/tmp/r --arg=--initdb --arg=--allow-untrusted --arg=--no-network --arg=--no-scripts \
		--arg=--force-non-repository --arg=add --arg=/pkg/ca.apk
}

case "${1:-build}" in
build) build ;;
# Not `build && test_all`: errexit is off inside a function called on the left of `&&`, so a failed cargo build
# went on to test the previous module.
test) build; test_all ;;
apk-demo) apk_demo ;;
run)
	shift
	build
	elf=$1
	shift
	args=()
	for a in "$@"; do args+=("--arg=$a"); done
	"$here/run-chrome.py" "$out/site" --rootfs rootfs.tar --elf "$elf" "${args[@]}"
	;;
*) sed -n 4,12p "$0" >&2; exit 2 ;;
esac
