#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
engine="${CUT_ENGINE_DIR:-$root/.engine}"
mkdir -p "$engine"

fetch() {
    local url="$1" output="$2"
    [[ -f "$output" ]] && return
    curl --fail --location --retry 2 --output "$output.part" "$url"
    mv "$output.part" "$output"
}

fetch "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.8.3" "$engine/whisper-src.tgz"
fetch "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin" "$engine/ggml-large-v3-turbo-q5_0.bin"
fetch "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin" "$engine/ggml-silero-v5.1.2.bin"
(cd "$engine" && shasum -a 256 -c <<'CHECKSUMS'
870ba21409cdf66697dc4db15ebdb13bc67037d76c7cc63756c81471d8f1731a  whisper-src.tgz
394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2  ggml-large-v3-turbo-q5_0.bin
29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf  ggml-silero-v5.1.2.bin
CHECKSUMS
)
tar -xf "$engine/whisper-src.tgz" -C "$engine"

cmake="${CUT_CMAKE:-$(command -v cmake || true)}"
if [[ -z "$cmake" ]]; then
    fetch "https://github.com/Kitware/CMake/releases/download/v4.2.3/cmake-4.2.3-macos-universal.tar.gz" "$engine/cmake.tgz"
    tar -xf "$engine/cmake.tgz" -C "$engine"
    cmake="$engine/cmake-4.2.3-macos-universal/CMake.app/Contents/bin/cmake"
fi

"$cmake" -S "$engine/whisper.cpp-1.8.3" -B "$engine/build" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF -DGGML_METAL_EMBED_LIBRARY=ON -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
"$cmake" --build "$engine/build" --target whisper-cli whisper-vad-speech-segments -j 6
