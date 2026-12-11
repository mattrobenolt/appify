default:
    @just --list

build:
    zig build

build-release:
    zig build -Doptimize=fast

fmt:
    zig fmt src build.zig
    xcrun swift-format format --in-place --recursive macos

fmt-check:
    zig fmt --check src build.zig
    xcrun swift-format lint --recursive macos

# Z026 (empty catch) is intentional: flush errors are unrecoverable at exit.
lint: fmt-check
    ziglint --ignore Z026 src build.zig

test:
    zig build test --summary all

test-standalone: build
    ./tests/standalone.sh ./zig-out/bin/appify

run *args:
    zig build run -- {{ args }}

clean:
    rm -rf zig-out .zig-cache
