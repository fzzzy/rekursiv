#!/usr/bin/env bash
# Opt-in image-free checks for the experiments in docs/performance.md.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
unset REKURSIV_MEMORY_PROFILE REKURSIV_NAM_WORDS REKURSIV_STACK_WORDS
unset CLK_HZ FAST_HITS WORD_CACHE OPEN_ROW

check_emulator() {
    cargo test --profile quick --locked -p rekursiv-emulator --no-default-features "$@"
}
check_emulator --test timing resident_profiles
for sizes in 256/32 1024/64 2048/32 4096/512; do
    REKURSIV_NAM_WORDS="${sizes%/*}" REKURSIV_STACK_WORDS="${sizes#*/}" \
        check_emulator --test reconstruction
done
REKURSIV_NAM_WORDS=1024 cargo test --profile quick --locked -p rekursiv-smalltalk \
    --test execution guarded_nam
REKURSIV_NAM_WORDS=1024 cargo test --profile quick --locked -p rekursiv-smalltalk \
    --test sends leaf_activation
for profile in 1 4 5; do
    REKURSIV_MEMORY_PROFILE="$profile" cargo test --locked --profile quick \
        -p rekursiv-sim --test differential --test exchange --test machine_gc \
        --test pipeline --test protocol --test recovery --test transfer
done
for variant in OPEN_ROW=1 FAST_HITS=1 WORD_CACHE=1 CLK_HZ=50400000; do
    env "$variant" board/mega65/sim/object_memory.sh
done
CLK_HZ=50400000 board/mega65/sim/sdram.sh
