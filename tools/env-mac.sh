# Source this: the pinned toolchains on the Mac, same command names as on the Linux box.
T="$HOME/.local/lang192"
mkdir -p "$T/bin"
ln -sf /opt/homebrew/bin/python3.15 "$T/bin/python3.15"
ln -sf "$HOME/.local/share/uv/python/cpython-3.15+freethreaded-macos-aarch64-none/bin/python3.15t" "$T/bin/python3.15t"
export JAVA_HOME="$T/jdk-25.0.5.1+2/Contents/Home"
export PATH="$T/bin:$T/node-v26.14.0-darwin-arm64/bin:$JAVA_HOME/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
