#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/Cut.app"
resources="$app/Contents/Resources"
scratch="$(mktemp -d "${CUT_TEST_DIR:-${TMPDIR:-/tmp}}/cut-test.XXXXXX")"
scratch="$(cd "$scratch" && pwd -P)"  # /tmp is a link, and the tests compare whole paths.
trap 'if [[ "${CUT_KEEP_TEST_FILES:-0}" != 1 ]]; then rm -rf "$scratch"; else echo "$scratch"; fi' EXIT
codesign --verify --deep --strict "$app"
echo "PASS  Chữ ký và cấu trúc Cut.app"

say -v Linh -o "$scratch/loi-thoai-mau.aiff" 'Hôm nay trời đẹp. Tôi đang lập kế hoạch.'
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'color=c=0xc44239:s=480x270:r=30' \
    -i "$scratch/loi-thoai-mau.aiff" \
    -f lavfi -i 'anoisesrc=color=pink:amplitude=0.30:d=2.6:r=48000:seed=2026' \
    -filter_complex '[1:a]aresample=48000,aformat=channel_layouts=mono,asplit=2[a][b];[a][2:a][b]concat=n=3:v=0:a=1[speech]' \
    -map 0:v -map '[speech]' -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$scratch/fixture.mp4"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=blue:s=480x270:r=30:d=1' \
    -vf 'drawbox=x=0:y=0:w=240:h=270:color=red:t=fill' \
    -c:v libx264 -pix_fmt yuv420p "$scratch/no-audio-unrotated.mp4"
ffmpeg -hide_banner -loglevel error -y -display_rotation:v:0 90 -i "$scratch/no-audio-unrotated.mp4" \
    -c copy "$scratch/source-no-audio.mp4"

ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'color=c=green:s=270x480:r=30:d=3' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=3' \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$scratch/source-tone.mp4"

ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'testsrc=s=1790x956:r=25:d=8' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=8' \
    -c:v libx264 -preset ultrafast -g 750 -pix_fmt yuv420p -c:a aac -shortest "$scratch/zoom.mp4"

ffmpeg -hide_banner -loglevel error -y -stream_loop -1 -i "$scratch/source-tone.mp4" -t 202 \
    -vf scale=90:160 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac "$scratch/combine-source.mp4"

ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=red:s=480x270:r=30:d=1.2' \
    -f lavfi -i 'sine=frequency=880:sample_rate=48000:duration=1.2' \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$scratch/inserted-take.mp4"

ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'color=c=blue:s=1470x956:r=30:d=1' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
    -f lavfi -i 'sine=frequency=880:sample_rate=48000:duration=1' \
    -map 0:v -map 1:a -map 2:a -c:v libx264 -pix_fmt yuv420p -c:a aac "$scratch/recorded-screen.mp4"
ffmpeg -hide_banner -loglevel error -y \
    -stream_loop 2 -i "$scratch/no-audio-unrotated.mp4" -i "$scratch/source-tone.mp4" \
    -map 0:v -map 1:a -c copy -shortest "$scratch/recorded-webcam.mov"

say -v Linh -o "$scratch/voice-sample.aiff" \
    'Xin chào các bạn. Hôm nay mình sẽ chia sẻ một cách làm việc đơn giản, giúp mình tập trung hơn mỗi ngày.'
ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'anoisesrc=amplitude=0.001:d=6:r=48000' "$scratch/silence.wav"

# Silence with two tones, from 1.0 to 1.5 s and from 2.2 to 2.5 s, without clicks at the ends.
ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=3' \
    -af "asetnsamples=48,volume='clip(min(t-1,1.5-t)*50,0,1)+clip(min(t-2.2,2.5-t)*50,0,1)':eval=frame:precision=float" "$scratch/tones.mp3"

xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "${CUT_TEST_MODULE_CACHE:-$scratch/swift-cache}" -enable-bare-slash-regex \
    "$root"/Sources/{Timeline,Proofreading,Media,Music,Analyzer,Rendering,VideoWriter,SentenceCaptions,Presets,Projects,Publishing,YouTubeOAuth,RecordingFiles,RecordingCapture,AppRecording,AppWindows,AreaPicker,RecordingPreferences,Shortcuts,RecordingPanelGeometry,RecordingToolbar,CutButtonStyle,EditorModel,Voice,Podcast,PodcastLayout}.swift \
    "$root"/Tests/{SelfTest,PublishingTest,RecordingTest,VoiceTest,PodcastTest}.swift -o "$scratch/SelfTest"
CUT_TEST_PART=recording "$scratch/SelfTest" "$resources" "$scratch/fixture.mp4" "$scratch/source-no-audio.mp4" "$scratch" "$@" &
recording=$!
CUT_VOICE_PACKAGE="$resources/Voice" CUT_TEST_PART=voice \
    "$scratch/SelfTest" "$resources" "$scratch/fixture.mp4" "$scratch/source-no-audio.mp4" "$scratch" "$@" &
voice=$!
status=0
CUT_TEST_PART=editing "$scratch/SelfTest" "$resources" "$scratch/fixture.mp4" "$scratch/source-no-audio.mp4" "$scratch" "$@" || status=1
wait "$recording" || status=1
wait "$voice" || status=1
exit "$status"
