#!/bin/bash
# Installs the speech engine that Cut uses to read text in a cloned voice.
# Usage: setup.sh <destination> <folder with requirements.txt>
# Prints "PROGRESS <bytes> <total>" and "INSTALLING" for the app. Everything is
# pinned and checked by SHA-256. An interrupted download continues on the next run.
set -euo pipefail
destination="$1"
package="$2"
work="$destination.partial"
child=""
trap '[[ -n "$child" ]] && kill "$child" 2>/dev/null; exit 143' TERM INT

python="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
model="https://huggingface.co/mlx-community/VoxCPM2-8bit/resolve/d52725898a0675703f7f9ddc5a4d1a3cdbb99032"

# SHA-256, bytes, path, address
files="608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255 22754654 python.tar.gz $python
0d642ce09804a3517762ab1a6a9997bd0263d229ec39fc4a0f767868298a8709 2223 model/README.md $model/README.md
005406ee534a26bc1821055f8c38ffa46fa6c3d3362bd04af5673a44689d92b8 5332 model/config.json $model/config.json
068594063e37662c02b21acf42ebb334ef6a74fb810e68a2368f88f08351de76 1632 model/special_tokens_map.json $model/special_tokens_map.json
466575c55f0cf49530666c2e46ed14f26237dbd227ba7f4bb3bbec93df90edfc 4952 model/tokenizer_config.json $model/tokenizer_config.json
f8984687e4a92a3503d521396d454b7d68e9fdaab2a0288eb3536c7c1aa4bc20 3676772 model/tokenizer.json $model/tokenizer.json
c07c59aca742fe8f53384a3da4d8a3b3fd98ddc77066dd4bd35b51e08c34a72f 3221772935 model/model.safetensors $model/model.safetensors"

if [[ -d "$destination" ]]; then exit 0; fi
mkdir -p "$work"
free=$(df -k "$work" | awk 'NR == 2 { print $4 }')
downloaded=$(du -sk "$work" | awk 'NR == 1 { print $1 }')
if (( free + downloaded < 6000000 )); then
    echo "The voice engine needs 6 GB of free space." >&2
    exit 1
fi

total=$(awk '{ sum += $2 } END { print sum }' <<< "$files")
finished=0
bytes() { stat -f %z "$1" 2>/dev/null || echo 0; }

while read -r sum size path url; do
    file="$work/$path"
    if [[ ! -f "$file" ]]; then
        mkdir -p "$(dirname "$file")"
        if (( $(bytes "$file.part") < size )); then
            curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 \
                --speed-limit 1000 --speed-time 60 --continue-at - --output "$file.part" "$url" &
            child=$!
            while kill -0 "$child" 2>/dev/null; do
                echo "PROGRESS $(( finished + $(bytes "$file.part") )) $total"
                sleep 0.4
            done
            wait "$child"
            child=""
        fi
        if [[ "$(shasum -a 256 "$file.part" | cut -d ' ' -f 1)" != "$sum" ]]; then
            rm -f "$file.part"
            echo "A downloaded file was damaged ($path). Try again." >&2
            exit 1
        fi
        mv "$file.part" "$file"
    fi
    finished=$(( finished + size ))
    echo "PROGRESS $finished $total"
done <<< "$files"

echo "INSTALLING"
rm -rf "$work/python"
tar -xzf "$work/python.tar.gz" -C "$work"
"$work/python/bin/python3" -I -m pip install --isolated --quiet --disable-pip-version-check --no-cache-dir \
    --no-deps --only-binary :all: --require-hashes --requirement "$package/requirements.txt" &
child=$!
wait "$child"
child=""
rm "$work/python.tar.gz"
mv "$work" "$destination"
