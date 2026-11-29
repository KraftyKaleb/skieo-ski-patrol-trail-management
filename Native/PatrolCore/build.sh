#!/bin/sh
# Builds the PatrolCore C++ mod into ../../dlls/main.dll (clang + lld, no MSVC or RE-UE4SS source needed).
set -e
cd "$(dirname "$0")"
out=$(mktemp -d)
clang --target=x86_64-pc-windows-msvc -O2 -ffreestanding -fno-stack-protector -fno-builtin -mno-stack-arg-probe \
    -Wall -Wextra -c patrol_core.c -o "$out/patrol_core.obj"
llvm-dlltool -m i386:x86-64 -d ../kernel32.def -l "$out/kernel32.lib"
llvm-dlltool -m i386:x86-64 -d ue4ss.def -l "$out/ue4ss.lib"
mkdir -p ../../dlls
lld-link /dll /nodefaultlib /entry:DllMain /noimplib /out:../../dlls/main.dll "$out/patrol_core.obj" "$out/kernel32.lib" "$out/ue4ss.lib"
rm -rf "$out"
