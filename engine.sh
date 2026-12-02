#!/bin/bash
set -euo pipefail
export LC_ALL=C
mode=$1
shift
if [[ "$mode" == download-setup ]]; then
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    downloader="/Applications/VFLR Development/bin/yt-dlp"
    existing=${VFLR_YTDLP:-$downloader}
    if [[ -x "$existing" ]] && "$existing" --version >/dev/null 2>&1; then exit; fi
    if command -v yt-dlp >/dev/null && yt-dlp --version >/dev/null 2>&1; then exit; fi
    mkdir -p "$(dirname "$downloader")"
    setup_dir=$(mktemp -d "$(dirname "$downloader")/.setup-XXXXXX")
    trap 'rm -rf "$setup_dir"' EXIT
    release_url=$(/usr/bin/curl --fail --silent --show-error --location --connect-timeout 15 --max-time 120 \
        -o /dev/null -w '%{url_effective}' https://github.com/yt-dlp/yt-dlp/releases/latest)
    [[ "$release_url" == https://github.com/yt-dlp/yt-dlp/releases/tag/* ]] || {
        echo 'Could not identify the downloader release.' >&2; exit 1;
    }
    sums_url="${release_url/\/tag\//\/download\/}/SHA2-256SUMS"
    /usr/bin/curl --fail --silent --show-error --location --connect-timeout 15 --max-time 120 \
        "$sums_url" -o "$setup_dir/SHA2-256SUMS"
    expected=$(awk '$2 == "yt-dlp_macos" {print $1}' "$setup_dir/SHA2-256SUMS")
    [[ "$expected" =~ ^[a-f0-9]{64}$ ]]
    /usr/bin/curl --fail --silent --show-error --location --connect-timeout 15 --max-time 300 \
        "${sums_url%/SHA2-256SUMS}/yt-dlp_macos" -o "$setup_dir/yt-dlp"
    actual=$(/usr/bin/shasum -a 256 "$setup_dir/yt-dlp")
    [[ "${actual%% *}" == "$expected" ]] || { echo 'Downloader checksum did not match.' >&2; exit 1; }
    chmod 755 "$setup_dir/yt-dlp"
    "$setup_dir/yt-dlp" --version >/dev/null
    mv -f "$setup_dir/yt-dlp" "$downloader"
    exit
fi
if [[ "$mode" == info ]]; then
    view=$1
    source_file=$2
    media_info=${VFLR_MEDIAINFO:-/opt/homebrew/bin/mediainfo}
    if [[ ! -x "$media_info" ]]; then
        media_info=$(command -v mediainfo) || {
            echo 'MediaInfo CLI is required. On Mac, run brew install media-info.' >&2
            exit 1
        }
    fi
    case "$view" in
        summary) exec "$media_info" "$source_file" ;;
        full) exec "$media_info" --Full "$source_file" ;;
        json) exec "$media_info" --Output=JSON "$source_file" ;;
        *) exit 1 ;;
    esac
fi
FFMPEG=${MOVIEPARTS_FFMPEG:-/opt/homebrew/bin/ffmpeg}
FFPROBE=${MOVIEPARTS_FFPROBE:-/opt/homebrew/bin/ffprobe}
if [[ ! -x "$FFMPEG" || ! -x "$FFPROBE" ]]; then
    echo 'FFmpeg and ffprobe are required. See the TVT User Guide for setup.' >&2
    exit 1
fi
if [[ "$mode" == audio-tracks ]]; then
    "$FFPROBE" -v quiet -select_streams a \
        -show_entries stream=codec_name,channels:stream_tags=language,title -of json "$1" || {
        echo 'Could not read the audio tracks from this file.' >&2
        exit 1
    }
    exit
fi
if [[ "$mode" == batch-item ]]; then
    operation=$1
    setting=$2
    source=$3
    directory=$4
    case "$operation:$setting" in
        upscale:480) suffix=480p; extension=mp4 ;;
        upscale:720) suffix=720p; extension=mp4 ;;
        upscale:1080) suffix=1080p; extension=mp4 ;;
        upscale:2160) suffix=4K; extension=mp4 ;;
        convert:mp4|convert:mkv|convert:mov|convert:webm|convert:avi|convert:ts)
            suffix=Converted; extension=$setting ;;
        convert:cross-sbsl|convert:cross-sbs2l) suffix="Cross-eye"; extension=mkv ;;
        convert:anaglyph-sbsl|convert:anaglyph-sbs2l) suffix=Anaglyph; extension=mkv ;;
        audio:mp3|audio:m4a|audio:flac|audio:wav)
            suffix=Audio; extension=$setting ;;
        audio:silent) suffix=Silent; extension=mkv ;;
        audio:english) suffix="English Audio"; extension=mkv ;;
        *) echo 'Unsupported batch setting.' >&2; exit 1 ;;
    esac
    name=$(basename "$source")
    name=${name%.*}
    base="$directory/$name $suffix"
    destination="$base.$extension"
    number=2
    while [[ -e "$destination" || -L "$destination" ]]; do
        destination="$base ($number).$extension"
        number=$((number+1))
    done
    exec /bin/bash "$0" "$operation" "$setting" "$source" "$destination"
fi
progress_options=()
if [[ -n "${TVT_PROGRESS_FILE:-}" ]]; then
    progress_source=''
    case "$mode" in
        upscale|convert|audio|speed) progress_source=$2 ;;
        layout) progress_source=$3 ;;
    esac
    if [[ "$mode" == trim ]]; then
        duration=$(awk -v start="$4" -v end="$5" 'BEGIN { if (end > start) printf "%.6f", end-start }')
    elif [[ -n "$progress_source" ]]; then
        duration=$("$FFPROBE" -v error -show_entries format=duration -of default=nw=1:nk=1 "$progress_source" 2>/dev/null || true)
    else
        duration=''
    fi
    if [[ "$mode" == speed && "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        duration=$(awk -v d="$duration" -v rate="$1" 'BEGIN {if (rate>0) printf "%.6f", d/rate}')
    fi
    if [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]] && printf '%s\n' "$duration" > "$TVT_PROGRESS_FILE.duration"; then
        progress_options=(-progress "$TVT_PROGRESS_FILE" -nostats)
    fi
fi
work_dir=''
output_stage=''
reserved_output=''
cleanup() {
    if [[ -n "$work_dir" ]]; then rm -rf "$work_dir"; fi
    if [[ -n "$output_stage" ]]; then rm -rf "$output_stage"; fi
    if [[ -n "$reserved_output" ]]; then rm -f "$reserved_output"; fi
}
trap cleanup EXIT
work_dir=$(mktemp -d)
run_ffmpeg() {
    if command -v cygpath >/dev/null; then
        local converted=() arg
        for arg in "$@"; do
            if [[ "$arg" == /* ]]; then arg=$(cygpath -am "$arg"); fi
            converted+=("$arg")
        done
        set -- "${converted[@]}"
    fi
    if ! "$FFMPEG" -hide_banner -nostdin -loglevel warning ${progress_options[@]+"${progress_options[@]}"} "$@" 2>"$work_dir/error.log"; then
        echo 'FFmpeg could not finish. Originals were not changed. Details:' >&2
        tail -c 3000 "$work_dir/error.log" >&2
        exit 1
    fi
}
probe_video() {
    "$FFPROBE" -v error -select_streams V:0 \
        -show_entries "stream=$1" -of default=nw=1:nk=1 "$2"
}
publish() {
    local rendered=$1 destination=$2
    if ! (set -o noclobber; : > "$destination") 2>/dev/null; then
        echo 'Could not create the output. Choose a new name in a writable folder.' >&2
        exit 1
    fi
    reserved_output=$destination
    mv -f "$rendered" "$destination"
    reserved_output=''
    printf '%s\n' "$destination"
}
stage_output() {
    local destination=$1
    if [[ -e "$destination" || -L "$destination" ]]; then
        echo 'That output name is already in use. Choose a different name.' >&2
        exit 1
    fi
    output_stage=$(mktemp -d "$(dirname "$destination")/.vflr-XXXXXX")
}
# Work in square pixels and fit within the target rectangle, rounding to even sizes.
fit_filter() {
    local width=$1 height=$2
    printf "scale=w='max(2,trunc(min(%s,%s*dar)/2)*2)':h='max(2,trunc(min(%s,%s/dar)/2)*2)':flags=lanczos,setsar=1" \
        "$width" "$height" "$height" "$width"
}
video_encoding=(-c:v libx264 -preset fast -crf 18 -pix_fmt yuv420p)
audio_encoding=(-c:a aac -b:a 256k)

tool_dir=$(cd "$(dirname "$0")" && pwd)
native_file() {
    if command -v cygpath >/dev/null; then cygpath -am "$1"; else printf '%s\n' "$1"; fi
}
run_subtitles() {
    local python=${VFLR_PYTHON:-}
    if [[ -z "$python" ]]; then
        python=$(command -v python3 || command -v python) || {
            echo 'Python 3 is required for online or stereo subtitles. See the User Guide.' >&2
            exit 1
        }
    fi
    "$python" "$(native_file "$tool_dir/subtitle_tools.py")" "$@"
}
if [[ "$mode" == duration ]]; then
    duration=$("$FFPROBE" -v error -select_streams V:0 -show_entries stream=duration:format=duration \
        -of default=nw=1:nk=1 "$1" |
        awk '$0 ~ /^[0-9]+([.][0-9]+)?$/ && $0 > 0 { if (!duration) duration=$0 }
             END { if (duration) print duration; else exit 1 }') || {
        echo 'This video has no readable duration.' >&2
        exit 1
    }
    printf '%s\n' "$duration"
elif [[ "$mode" == preview ]]; then
    time=$1
    source_file=$2
    destination=$3
    [[ "$time" =~ ^[0-9]+([.][0-9]+)?$ ]]
    run_ffmpeg -y -ss "$time" -i "$source_file" -map 0:V:0 -frames:v 1 \
        -vf "scale=w='max(2,trunc(min(850,480*dar)/2)*2)':h='max(2,trunc(min(480,850/dar)/2)*2)',setsar=1" \
        -c:v png -threads 1 -update 1 "$destination"
    if [[ ! -s "$destination" ]]; then
        echo 'No preview frame was found at this time.' >&2
        exit 1
    fi
    printf '%s\n' "$destination"
elif [[ "$mode" == playback-preview ]]; then
    time=$1
    source_file=$2
    destination=$3
    [[ "$time" =~ ^[0-9]+([.][0-9]+)?$ ]]
    run_ffmpeg -n -ss "$time" -i "$source_file" -t 60 -map 0:V:0 -map '0:a:0?' \
        -vf "scale=w='max(2,trunc(min(960,540*dar)/2)*2)':h='max(2,trunc(min(540,960/dar)/2)*2)',setsar=1" \
        -c:v libx264 -preset ultrafast -crf 24 -pix_fmt yuv420p -c:a aac -ac 2 -b:a 128k \
        -sn -dn -movflags +faststart "$destination"
    printf '%s\n' "$destination"
elif [[ "$mode" == download ]]; then
    quality=$1
    url=$2
    destination=$3
    if [[ "$url" != http://* && "$url" != https://* ]]; then
        echo 'Enter an HTTP or HTTPS video page URL.' >&2
        exit 1
    fi
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    ytdlp=${VFLR_YTDLP:-/Applications/VFLR Development/bin/yt-dlp}
    if [[ ! -x "$ytdlp" ]]; then ytdlp=$(command -v yt-dlp) || { echo 'Install yt-dlp. See the User Guide.' >&2; exit 1; }; fi
    # Finder-launched apps do not inherit the Homebrew PATH.
    export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    case "$quality" in
        video) extension=mkv; options=(--merge-output-format mkv --remux-video mkv) ;;
        audio) extension=mp3; options=(-x --audio-format mp3 --audio-quality 0) ;;
        *) exit 1 ;;
    esac
    stage_output "$destination"
    if ! "$ytdlp" --ignore-config --no-playlist --no-progress --no-overwrites \
        --ffmpeg-location "$(native_file "$FFMPEG")" -o "$(native_file "$output_stage")/download.%(ext)s" \
        "${options[@]}" -- "$url" >"$work_dir/download.log" 2>&1; then
        tail -c 3500 "$work_dir/download.log" >&2
        exit 1
    fi
    if [[ ! -s "$output_stage/download.$extension" ]]; then
        echo 'The downloader did not produce a file in the requested format.' >&2
        exit 1
    fi
    publish "$output_stage/download.$extension" "$destination"
elif [[ "$mode" == audio ]]; then
    format=$1
    source_file=$2
    destination=$3
    if [[ "$format" == english ]]; then
        languages=$("$FFPROBE" -v error -select_streams a -show_entries stream=index:stream_tags=language -of csv=p=0 "$source_file")
        selection=$(awk -F, 'tolower($2) ~ /^(eng|en)([-_][a-z0-9]+)*$/ { printf "%s%d", sep, NR-1; sep="," }' <<< "$languages")
        if [[ -z "$selection" ]]; then
            echo 'No audio tracks are tagged English. Use Keep selected audio tracks to choose a track manually.' >&2
            exit 1
        fi
        format="keep:$selection"
    fi
    stage_output "$destination"
    case "$format" in
        mp3) options=(-map 0:a:0 -vn -c:a libmp3lame -q:a 2) ;;
        m4a) options=(-map 0:a:0 -vn -c:a aac -b:a 256k) ;;
        flac) options=(-map 0:a:0 -vn -c:a flac) ;;
        wav) options=(-map 0:a:0 -vn -c:a pcm_s24le) ;;
        silent) options=(-map '0:v' -map '0:s?' -map '0:t?' -an -c copy) ;;
        keep:*)
            selection=${format#keep:}
            if ! [[ "$selection" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
                echo 'Choose at least one audio track to keep.' >&2
                exit 1
            fi
            IFS=, read -r -a tracks <<< "$selection"
            options=(-map '0:v' -map '0:s?' -map '0:t?')
            for track in "${tracks[@]}"; do options+=(-map "0:a:$track"); done
            options+=(-map_metadata 0 -map_chapters 0 -c copy -disposition:a -default -disposition:a:0 +default)
            ;;
        *) exit 1 ;;
    esac
    extension=$format
    if [[ "$format" == silent || "$format" == keep:* ]]; then extension=mkv; fi
    run_ffmpeg -n -i "$source_file" "${options[@]}" "$output_stage/result.$extension"
    publish "$output_stage/result.$extension" "$destination"
elif [[ "$mode" == subtitles ]]; then
    source_file=$1
    destination=$2
    layout=$3
    depth=$4
    provider=$5
    stage_output "$destination"
    case "$provider" in
        local) captions=$6 ;;
        online)
            captions="$work_dir/online.srt"
            export VFLR_SUBTITLE_CONFIG=${VFLR_SUBTITLE_CONFIG:-'/Applications/VFLR Development/OpenSubtitles.json'}
            run_subtitles online "$(native_file "$source_file")" "$(native_file "$captions")" "$6" "$7"
            ;;
        subdl)
            captions="$work_dir/subdl.srt"
            export TVT_SUBDL_CONFIG=${TVT_SUBDL_CONFIG:-'/Applications/VFLR Development/SubDL.json'}
            run_subtitles subdl "$(native_file "$captions")" "$6" "$7"
            ;;
        *) exit 1 ;;
    esac
    run_ffmpeg -n -i "$captions" -map 0:s:0 -c:s srt "$work_dir/captions.srt"
    captions="$work_dir/captions.srt"
    case "$layout" in
        flat) ;;
        sbsl|sbs2l|abl|ab2l)
            dimensions=$("$FFPROBE" -v error -select_streams V:0 -show_entries stream=width,height -of csv=p=0 "$source_file")
            IFS=, read -r width height <<< "$dimensions"
            [[ "$depth" =~ ^[0-3]([.][0-9])?$ && "$width" =~ ^[0-9]+$ && "$height" =~ ^[0-9]+$ ]]
            run_subtitles ass "$(native_file "$captions")" "$(native_file "$work_dir/stereo.ass")" "$layout" "$width" "$height" "$depth"
            captions="$work_dir/stereo.ass"
            ;;
        *) exit 1 ;;
    esac
    if [[ "$layout" != flat && "${destination##*.}" =~ ^[Aa][Ss][Ss]$ ]]; then
        mv "$captions" "$output_stage/result.ass"
        publish "$output_stage/result.ass" "$destination"
        exit 0
    fi
    index=$("$FFPROBE" -v error -select_streams s -show_entries stream=index -of csv=p=0 "$source_file" | awk 'END { print NR }')
    run_ffmpeg -n -i "$source_file" -i "$captions" -map 0 -map '-0:d?' -map 1:s:0 -c copy \
        -metadata:s:s:"$index" title='TVT Subtitles' -disposition:s:"$index" 0 "$output_stage/result.mkv"
    publish "$output_stage/result.mkv" "$destination"
elif [[ "$mode" == layout ]]; then
    input=$1
    output=$2
    source_file=$3
    destination=$4
    case "$destination" in
        *.[mM][pP]4) extension=mp4; layout_audio=("${audio_encoding[@]}"); container_flags=(-movflags +faststart) ;;
        *.[mM][kK][vV]) extension=mkv; layout_audio=(-c:a copy); container_flags=() ;;
        *) echo 'Choose an MP4 or MKV output filename.' >&2; exit 1 ;;
    esac
    stage_output "$destination"
    flags=()
    if [[ "$output" == xbp ]]; then
        # XBP expects a 16:9 picture per eye. Pad before packing, never the combined pair.
        units="ceil(max(iw/16,ih/9)/2)*2"
        pad="pad=w='$units*16':h='$units*9':x=(ow-iw)/2:y=(oh-ih)/2:color=black"
        if [[ "$input" == flat ]]; then
            filter="scale=w='max(2,trunc(iw*sar/2)*2)':h='max(2,trunc(ih/2)*2)',setsar=1,$pad,sidedata=mode=delete:type=STEREO3D"
            video_filter=(-map 0:V:0 -vf "$filter")
            flags=(-metadata:s:v:0 stereo_mode=mono)
        else
            case "$input" in
                sbsl|sbs2l) crop='iw/2:ih'; right='iw/2:0' ;;
                abl|ab2l) crop='iw:ih/2'; right='0:ih/2' ;;
                *) echo 'Choose the current video layout.' >&2; exit 1 ;;
            esac
            x=1; y=1
            if [[ "$input" == sbs2l ]]; then x=2; fi
            if [[ "$input" == ab2l ]]; then y=2; fi
            size="scale=w='max(2,trunc(iw*$x/2)*2)':h='max(2,trunc(ih*$y/2)*2)',setsar=1"
            filter="[0:V:0]split=2[l][r];[l]crop=$crop:0:0:exact=1,$size,$pad[left];[r]crop=$crop:$right:exact=1,$size,$pad[right];[left][right]hstack,setsar=1,sidedata=mode=delete:type=STEREO3D[packed]"
            video_filter=(-filter_complex_threads 1 -filter_complex "$filter" -map '[packed]')
            flags=(-metadata:s:v:0 stereo_mode=left_right)
        fi
    elif [[ "$input" == flat ]]; then
        case "$output" in
            16:9) rw=16; rh=9 ;; 4:3) rw=4; rh=3 ;; 1:1) rw=1; rh=1 ;; 9:16) rw=9; rh=16 ;; *) exit 1 ;;
        esac
        units="ceil(max(iw/$rw,ih/$rh)/2)*2"
        filter="scale=w='max(2,trunc(iw*sar/2)*2)':h='max(2,trunc(ih/2)*2)',setsar=1,pad=w='$units*$rw':h='$units*$rh':x=(ow-iw)/2:y=(oh-ih)/2"
        video_filter=(-map 0:V:0 -vf "$filter")
    else
        case "$input" in
            sbsl|sbs2l) crop='iw/2:ih'; right='iw/2:0' ;;
            abl|ab2l) crop='iw:ih/2'; right='0:ih/2' ;;
            *) exit 1 ;;
        esac
        x=1; y=1
        if [[ "$input" == sbs2l ]]; then x=2; fi
        if [[ "$input" == ab2l ]]; then y=2; fi
        case "$output" in
            sbsl|sbs2l) stack=hstack; stereo=left_right ;;
            abl|ab2l) stack=vstack; stereo=top_bottom ;;
            *) exit 1 ;;
        esac
        if [[ "$output" == sbs2l ]]; then x="$x/2"; fi
        if [[ "$output" == ab2l ]]; then y="$y/2"; fi
        pixel_aspect=1
        if [[ "$output" == sbs2l ]]; then pixel_aspect=2; fi
        if [[ "$output" == ab2l ]]; then pixel_aspect=1/2; fi
        size="scale=w='max(2,trunc(iw*$x/2)*2)':h='max(2,trunc(ih*$y/2)*2)',setsar=1"
        filter="[0:V:0]split=2[l][r];[l]crop=$crop:0:0:exact=1,$size[left];[r]crop=$crop:$right:exact=1,$size[right];[left][right]$stack,setsar=$pixel_aspect,sidedata=mode=delete:type=STEREO3D[packed]"
        video_filter=(-filter_complex_threads 1 -filter_complex "$filter" -map '[packed]')
        flags=(-metadata:s:v:0 "stereo_mode=$stereo")
    fi
    run_ffmpeg -n -i "$source_file" "${video_filter[@]}" -map '0:a?' \
        -map_metadata 0 -map_chapters 0 "${video_encoding[@]}" "${layout_audio[@]}" \
        ${flags[@]+"${flags[@]}"} ${container_flags[@]+"${container_flags[@]}"} "$output_stage/result.$extension"
    publish "$output_stage/result.$extension" "$destination"
elif [[ "$mode" == convert && ( "$1" == cross-* || "$1" == anaglyph-* ) ]]; then
    setting=$1
    source_file=$2
    destination=$3
    input=${setting#*-}
    case "$input" in sbsl|sbs2l) ;; *) echo 'Choose Full or Half Side-by-Side input.' >&2; exit 1 ;; esac
    case "${setting%%-*}" in
        cross) output=sbsr; stereo=right_left ;;
        anaglyph) output=arcd; stereo=mono ;;
        *) exit 1 ;;
    esac
    [[ "$destination" == *.mkv ]] || { echo 'Choose an MKV output filename.' >&2; exit 1; }
    stage_output "$destination"
    filter="stereo3d=in=$input:out=$output,scale=w='max(2,trunc(iw*sar/2)*2)':h='max(2,trunc(ih/2)*2)',setsar=1,sidedata=mode=delete:type=STEREO3D"
    run_ffmpeg -n -i "$source_file" -map 0:V:0 -map '0:a?' -map '0:s?' -map '0:t?' \
        -map_metadata 0 -map_chapters 0 -vf "$filter" "${video_encoding[@]}" -c:a copy -c:s copy -c:t copy \
        -metadata:s:v:0 "stereo_mode=$stereo" "$output_stage/result.mkv"
    publish "$output_stage/result.mkv" "$destination"
elif [[ "$mode" == speed ]]; then
    rate=$1
    source_file=$2
    destination=$3
    [[ "$rate" =~ ^[0-9]+([.][0-9]+)?$ ]] &&
        awk -v r="$rate" 'BEGIN {exit !(r>=0.05 && r<=8)}' || {
        echo 'Choose a speed from 0.05x to 8x. Zero pauses the preview only.' >&2; exit 1;
    }
    format=${destination##*.}
    case "$format" in mp4|mkv) ;; *) echo 'Choose MP4 or MKV for Change Speed.' >&2; exit 1 ;; esac
    # Keep every atempo stage within 0.5..2 to avoid skipping audio samples.
    tempo=$(awk -v r="$rate" -v rate="$rate" 'BEGIN {
        while(r<0.5) {printf "atempo=0.5,"; r/=0.5}
        while(r>2) {printf "atempo=2,"; r/=2}
        printf "atempo=%.8f,asetpts=N/SR/TB+STARTPTS/%.8f", r, rate
    }')
    frame_rate=$(probe_video avg_frame_rate "$source_file")
    frame_rate=$(awk -v f="$frame_rate" 'BEGIN {split(f,a,"/"); r=a[1]; if(a[2]>0)r/=a[2]; if(r<=0)r=30; if(r>60)r=60; printf "%.8f",r}')
    stage_output "$destination"
    flags=()
    if [[ "$format" == mp4 ]]; then flags=(-movflags +faststart); fi
    # Retain frame dimensions and stereo layout. Subtitles/chapters need separate retiming.
    run_ffmpeg -n -i "$source_file" -map 0:V:0 -map '0:a?' -map_metadata 0 -map_chapters -1 \
        -vf "setpts=PTS/$rate,fps=$frame_rate,pad=ceil(iw/2)*2:ceil(ih/2)*2" \
        -af "$tempo" "${video_encoding[@]}" "${audio_encoding[@]}" \
        -sn -dn ${flags[@]+"${flags[@]}"} "$output_stage/result.$format"
    publish "$output_stage/result.$format" "$destination"
elif [[ "$mode" == convert || "$mode" == trim ]]; then
    format=$1
    source_file=$2
    destination=$3
    seek=()
    range=()
    if [[ "$mode" == trim ]]; then
        start=$4
        end=$5
        if ! [[ "$start" =~ ^[0-9]+([.][0-9]+)?$ && "$end" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            echo 'Enter a valid start and end time.' >&2
            exit 1
        fi
        length=$(awk -v start="$start" -v end="$end" 'BEGIN {
            if (end <= start) exit 1; printf "%.6f", end-start
        }') || { echo 'The end must be after the start.' >&2; exit 1; }
        seek=(-ss "$start")
        range=(-t "$length" -map_chapters -1)
    fi
    profiles="$(dirname "$0")/ConversionProfiles.tsv"
    settings=$(awk -F '\t' -v fmt="$format" '$1 == fmt {print $3}' "$profiles")
    if [[ -z "$settings" || "$destination" != *."$format" ]]; then
        echo 'Select a supported output format and matching filename extension.' >&2
        exit 1
    fi
    read -r -a encoding <<< "$settings"
    tracks=(-map 0:V:0 -map '0:a?')
    if [[ "$format" == mkv && "$mode" == convert ]]; then tracks+=(-map '0:s?'); fi
    stage_output "$destination"
    run_ffmpeg -n ${seek[@]+"${seek[@]}"} -i "$source_file" "${tracks[@]}" \
        ${range[@]+"${range[@]}"} -vf 'pad=ceil(iw/2)*2:ceil(ih/2)*2' \
        "${encoding[@]}" "$output_stage/result.$format"
    publish "$output_stage/result.$format" "$destination"
elif [[ "$mode" == upscale ]]; then
    target=$1
    source_file=$2
    destination=$3
    case "$target" in
        480|720|1080)
            # Preserve display proportions and SBS width, rounding to even pixels.
            resize_filter="scale=w='max(2,trunc($target*dar/2)*2)':h=$target:flags=lanczos,setsar=1"
            ;;
        2160) resize_filter=$(fit_filter 3840 2160) ;;
        *) echo 'Choose 480p, 720p, 1080p or 4K.' >&2; exit 1 ;;
    esac
    stage_output "$destination"
    run_ffmpeg -n -i "$source_file" -map 0:V:0 -map '0:a?' \
        -vf "$resize_filter" \
        "${video_encoding[@]}" "${audio_encoding[@]}" -movflags +faststart "$output_stage/result.mp4"
    publish "$output_stage/result.mp4" "$destination"
elif [[ "$mode" == link ]]; then
    destination=$1
    shift
    (( $# >= 2 ))
    stage_output "$destination"
    first=$1
    # Use the first clip's display shape, accounting for pixel aspect and rotation.
    geometry=$("$FFPROBE" -v error -select_streams V:0 \
        -show_entries stream=width,height,sample_aspect_ratio:stream_side_data=rotation \
        -of default=nw=1 "$first" | awk -F= '
        $1 == "width" {w=$2}
        $1 == "height" {h=$2}
        $1 == "sample_aspect_ratio" {split($2, sar, ":")}
        $1 == "rotation" {r=$2}
        END {
            if (w < 2 || h < 2) exit 1
            if (sar[1] > 0 && sar[2] > 0) w *= sar[1]/sar[2]
            if (r % 180 != 0) {tmp=w; w=h; h=tmp}
            printf "%d %d", 2*int(w/2+0.5), 2*int(h/2+0.5)
        }') || { echo 'The first clip has no readable video.' >&2; exit 1; }
    read -r width height <<< "$geometry"
    fps=$(probe_video avg_frame_rate "$first")
    if ! [[ "$fps" =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]]; then fps=30; fi
    filter="$(fit_filter "$width" "$height"),pad=$width:$height:(ow-iw)/2:(oh-ih)/2,fps=$fps,setpts=PTS-STARTPTS"
    index=0
    for source_file in "$@"; do
        index=$((index+1))
        audio_stream=$("$FFPROBE" -v error -select_streams a:0 -show_entries stream=index \
            -of csv=p=0 "$source_file")
        audio_input=()
        audio_map=0:a:0
        if [[ -z "$audio_stream" ]]; then
            audio_input=(-f lavfi -i anullsrc=r=48000:cl=stereo)
            audio_map=1:a:0
        fi
        run_ffmpeg -n -i "$source_file" ${audio_input[@]+"${audio_input[@]}"} -map 0:V:0 -map "$audio_map" \
            -vf "$filter" -af 'aresample=48000:async=1:first_pts=0,apad' -ac 2 -ar 48000 -shortest \
            -map_metadata -1 -map_chapters -1 "${video_encoding[@]}" "${audio_encoding[@]}" \
            "$output_stage/clip$index.mp4"
        printf "file 'clip%s.mp4'\n" "$index" >> "$output_stage/list.txt"
    done
    run_ffmpeg -n -f concat -safe 1 -i "$output_stage/list.txt" -map 0 -c copy \
        -movflags +faststart "$output_stage/result.mp4"
    publish "$output_stage/result.mp4" "$destination"
elif [[ "$mode" == split ]]; then
    part_count=$1
    source_file=$2
    [[ "$part_count" =~ ^[0-9]+$ ]] && (( part_count >= 2 && part_count <= 12 ))
    [[ -f "$source_file" ]]
    duration=$("$FFPROBE" -v error -show_entries format=duration -of default=nw=1:nk=1 "$source_file")
    cuts=$(awk -v d="$duration" -v n="$part_count" 'BEGIN {if (d<=0) exit 1; for(i=1;i<n;i++) printf "%s%.6f", (i == 1 ? "" : ","), (d * i / n)}')
    parent=$(dirname "$source_file")
    base=$(basename "$source_file")
    base=${base%.*}
    out_dir=$(mktemp -d "$parent/${base}_Parts_XXXXXX")
    # Segment muxer copies each packet once. No independent seek overlap.
    run_ffmpeg -n -i "$source_file" -map 0:v:0 -map '0:a?' -map_metadata -1 -map_chapters -1 -c copy -f segment -segment_times "$cuts" -segment_start_number 1 -reset_timestamps 1 -segment_format mp4 -segment_format_options movflags=+faststart "$out_dir/${base}_Part%03d.mp4"
    printf '%s\n' "$out_dir"
elif [[ "$mode" == collect ]]; then
    # Recover a complete numbered family when Finder delivers only part of a drop.
    first=$1
    parent=$(dirname "$first")
    name=$(basename "$first")
    if [[ "$name" =~ ^(.*[Pp][Aa][Rr][Tt])([0-9]+)([^0-9].*)$ ]]; then
        prefix=${BASH_REMATCH[1]}
        suffix=${BASH_REMATCH[3]}
        same_family=true
        for source_file in "$@"; do
            candidate=$(basename "$source_file")
            if [[ "$(dirname "$source_file")" != "$parent" || ! "$candidate" =~ ^(.*[Pp][Aa][Rr][Tt])([0-9]+)([^0-9].*)$ ]]; then
                same_family=false; break
            fi
            if [[ "${BASH_REMATCH[1]}" != "$prefix" || "${BASH_REMATCH[3]}" != "$suffix" ]]; then
                same_family=false; break
            fi
        done
        if [[ "$same_family" == true ]]; then
            for candidate_path in "$parent/""$prefix"*"$suffix"; do
                [[ -f "$candidate_path" ]] || continue
                candidate=$(basename "$candidate_path")
                digits=${candidate#"$prefix"}
                digits=${digits%"$suffix"}
                [[ "$digits" =~ ^[0-9]+$ ]] || continue
                printf '%s\n' "$candidate_path"
            done
            exit 0
        fi
    fi
    printf '%s\n' "$@"
elif [[ "$mode" == join ]]; then
    (( $# >= 2 ))
    first=$1
    parent=$(dirname "$first")
    out_dir=$(mktemp -d "$parent/Joined_Movie_XXXXXX")
    signature=''
    index=0
    for source_file in "$@"; do
        [[ -f "$source_file" ]]
        current=$("$FFPROBE" -v error -show_entries stream=codec_name,codec_type,codec_tag_string,width,height,pix_fmt,r_frame_rate,time_base,sample_rate,channels,channel_layout -of compact "$source_file")
        if [[ "$index" == 0 ]]; then
            signature=$current
        elif [[ "$current" != "$signature" ]]; then
            /bin/bash "$0" link "$out_dir/Joined Video.mp4" "$@"
            exit
        fi
        index=$((index+1))
        if command -v cygpath >/dev/null; then
            concat_path=$(cygpath -am "$source_file")
            escaped_path=$(printf '%s' "$concat_path" | sed "s/'/'\\\\''/g")
            printf "file '%s'\n" "$escaped_path" >> "$work_dir/list.txt"
        else
            # Safe local names avoid escaping user filenames in the concat manifest.
            ln -s "$source_file" "$work_dir/part${index}.mp4"
            printf "file 'part%s.mp4'\n" "$index" >> "$work_dir/list.txt"
        fi
    done
    output="$out_dir/Joined_3D_SBS_LR.mp4"
    run_ffmpeg -n -f concat -safe 0 -i "$work_dir/list.txt" -map 0 -map_metadata -1 -map_chapters -1 -c copy -movflags +faststart "$output"
    printf '%s\n' "$output"
else
    echo 'Unknown operation.' >&2
    exit 1
fi
