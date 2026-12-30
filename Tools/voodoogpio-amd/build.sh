#!/bin/sh
set -eu
cd "$(dirname "$0")"

mkdir -p build/objects build/VoodooGPIO.kext/Contents/MacOS

kernel_sdk=${VGPIO_KERNEL_SDK:-$PWD/deps/MacKernelSDK}

test -f "$kernel_sdk/Headers/IOKit/IOService.h"
test -f "$kernel_sdk/Library/x86_64/libkmod.a"

compile() {
    clang++ -target x86_64-apple-macos11.0 -mkernel -std=c++14 -O2 \
        -fno-exceptions -fno-rtti -fno-builtin -fno-stack-protector -fno-common \
        -mno-red-zone -mno-sse -mno-mmx -mno-avx -fno-asynchronous-unwind-tables \
        -nostdinc -nostdinc++ \
        -DKERNEL -DKERNEL_PRIVATE \
        -isystem "$kernel_sdk/Headers" -I src \
        -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations \
        -Wno-inconsistent-missing-override -c "$1" -o "$2"
}

compile src/VoodooGPIO.cpp build/objects/VoodooGPIO.o
compile src/VoodooGPIOAMD.cpp build/objects/VoodooGPIOAMD.o

ld -arch x86_64 -kext -undefined dynamic_lookup -no_fixup_chains \
    -o build/VoodooGPIO.kext/Contents/MacOS/VoodooGPIO \
    build/objects/VoodooGPIO.o build/objects/VoodooGPIOAMD.o \
    "$kernel_sdk/Library/x86_64/libkmod.a"

python3 - <<'PY'
from pathlib import Path
import plistlib

info = {
    'CFBundleDevelopmentRegion': 'en',
    'CFBundleExecutable': 'VoodooGPIO',
    'CFBundleIdentifier': 'org.coolstar.VoodooGPIO',
    'CFBundleInfoDictionaryVersion': '6.0',
    'CFBundleName': 'VoodooGPIO',
    'CFBundlePackageType': 'KEXT',
    'CFBundleShortVersionString': '1.2.0',
    'CFBundleSupportedPlatforms': ['MacOSX'],
    'CFBundleVersion': '1.2.0',
    'LSMinimumSystemVersion': '11.0',
    'OSBundleCompatibleVersion': '1.1',
    'OSBundleRequired': 'Root',
    'OSBundleLibraries': {
        'com.apple.iokit.IOACPIFamily': '1.4',
        'com.apple.kpi.bsd': '14.0',
        'com.apple.kpi.iokit': '14.0',
        'com.apple.kpi.libkern': '14.0',
        'com.apple.kpi.mach': '14.0',
    },
    'IOKitPersonalities': {
        'VoodooGPIOAMD': {
            'CFBundleIdentifier': 'org.coolstar.VoodooGPIO',
            'IOClass': 'VoodooGPIOAMD',
            'IONameMatch': ['AMD0030', 'AMDI0030', 'AMDI0031'],
            'IOProviderClass': 'IOService',
        },
    },
}
Path('build/VoodooGPIO.kext/Contents/Info.plist').write_bytes(plistlib.dumps(info))
PY

codesign --force --sign - build/VoodooGPIO.kext
file build/VoodooGPIO.kext/Contents/MacOS/VoodooGPIO
printf '%s\n' 'Built VoodooGPIO 1.2.0 (AMD Phoenix AMDI0030 IRQ fix).'
