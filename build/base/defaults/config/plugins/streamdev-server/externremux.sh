#!/bin/bash
#
# Real-time FFmpeg remux/transcode helper for VDR streamdev-server.
#
# Called by VDR streamdev-server to remux or transcode live TV streams on the
# fly. Supports smart codec detection, scaling, deinterlacing, and hardware
# acceleration (VAAPI, NVENC, QSV).
#
# Installation:
#   Install as VDRCONFDIR/plugins/streamdev-server/externremux.sh
#
# Usage:
#   http://<server>:<port>/ext;<quality>[;<param>=<value>...]
#   Example:
#     http://vdr:3000/ext;h264smart;HWACCEL=vaapi;DEINTERLACE=true/
#
# Supported URL Parameters:
#   QUALITY         Preset profile (e.g., h264smart, 1080p, lte).
#   PROG            Remuxer program ('ffmpeg' or 'cat').
#   VC / AC         Video/Audio codec overrides.
#   VBR / ABR       Video/Audio bitrate in kbps.
#   WIDTH / HEIGHT  Target resolution (empty keeps aspect ratio).
#   HWACCEL         Hardware acceleration ('none', 'vaapi', 'nvenc', 'qsv').
#   DEINTERLACE     Enable deinterlacing ('true' or 'false').
#   DEBUG           Debug level (0-3).
#
# Manual terminal test:
#   h264 input:
#     REMUX_VTYPE=27 REMUX_PARAM_DEBUG=2 ./externremux.sh < '/path/to/test_video.ts' > /dev/null
#   hevc input:
#     REMUX_VTYPE=36 REMUX_PARAM_DEBUG=2 ./externremux.sh < '/path/to/test_video.ts' > /dev/null
#
# Dependencies: ffmpeg, mktemp, mkfifo, fuser (psmisc), logger

set -o pipefail

# -----------------------------------------------------------------------------
# Global Constants
# -----------------------------------------------------------------------------

# --- General Defaults (overridable via URL parameters) ---
# Options: 1080p, 720p, 540p, copy, live, web, h264smart, hevcsmart, 5g, lte,
# mobilesafe (plus legacy dsl*/wlan*/lan10)
QUALITY='h264smart'
# Hardware acceleration: none, vaapi, nvenc, qsv (qsv is currently untested)
HWACCEL='none'
# Automatic deinterlacing when frames are marked as interlaced (true/false)
DEINTERLACE='false'
# Default remux program (cat, ffmpeg)
PROG='ffmpeg'
# Debug level: 0=off, 1=basic, 2=verbose, 3=ffmpeg debug
DEBUG=0

# --- Immutable Defaults ---
# Program used for syslog logging (disabled if empty)
readonly LOGGER='logger'
# Use mono if audio bitrate (ABR) is lower than this value (kbps)
readonly ABR_MONO=64

# --- FFmpeg Configuration ---
readonly FFMPEG='ffmpeg'
# Default codecs
readonly FFMPEG_VC='libx264'
readonly FFMPEG_AC='aac'
# Preset for x264 (ultrafast, superfast, veryfast, faster, fast, medium, slow)
readonly FFMPEG_PRESET='ultrafast'
# Video quality (CRF/CQ): 0-51; lower is better (default: 23)
readonly FFMPEG_CRF=23
# Fixed GOP length for faster seeking and stream stability
readonly FFMPEG_GOP=25
# Microseconds analyzed to probe the input stream
readonly FFMPEG_ANALYZEDURATION='1.2M'
# Bytes analyzed to gather stream information
readonly FFMPEG_PROBESIZE='2.5M'
# Default FFmpeg log level (recommended: fatal; fallback: error)
readonly FFMPEG_LOGLEVEL='fatal'
# Max bitrate to prevent network congestion (default: 8000k)
readonly FFMPEG_MAX_BITRATE='8000k'
# VBV buffer size; usually 2x max bitrate for stability (default: 16000k)
readonly FFMPEG_BUF_SIZE='16000k'

# --- Deinterlace Filter Overrides ---
# Leave empty to use built-in per-backend defaults; override via URL params
# Software (CPU) filter (default: yadif=0:-1:1; e.g. bwdif=mode=0:deint=1)
FFMPEG_DI_SW=''
# NVIDIA (CUDA) filter (default: bwdif_cuda=mode=0:deint=1;
# e.g. yadif_cuda=mode=0:deint=1)
FFMPEG_DI_NV=''
# VA-API (Intel/AMD) filter (default: deinterlace_vaapi)
FFMPEG_DI_VA=''
# QSV (Intel) filter (default: deinterlace=1; e.g. deinterlace=2)
FFMPEG_DI_QS=''

# --- Internals & Runtime State ---
# Brief wait during cleanup to let child processes release the FIFO
readonly CLEANUP_SLEEP_SECONDS=0.5
# Generated at runtime via mktemp to avoid collisions
FIFO=''
# PID of the running FFmpeg background process (empty for remux_cat)
FFMPEG_PID=''
CONTENT_TYPE='video/mp2t'
VC=''
AC=''
VBR=''
ABR=''
WIDTH=''
HEIGHT=''

# -----------------------------------------------------------------------------
# Functions
# -----------------------------------------------------------------------------

#######################################
# Write a formatted log message to stderr.
# Globals:
#   DEBUG
# Arguments:
#   $1 - Log type (INFO, WARNING, ERROR, DEBUG1, DEBUG2, DEBUG3).
#   $@ - Message text (from $2 onward).
# Outputs:
#   Writes formatted log line to stderr.
# Returns:
#   0 always
#######################################
log() {
	local -u type="$1"
	shift
	local msg="$*"
	local lvl

	case "${type}" in
		INFO|WARNING|ERROR)
			printf '%s: %s\n' "${type}" "${msg}" >&2
			;;
		DEBUG[1-3])
			lvl="${type#DEBUG}"
			if (( DEBUG >= lvl )); then
				printf 'DEBUG[%s]: %s\n' "${lvl}" "${msg}" >&2
			fi
			;;
		*)
			printf 'LOG: %s\n' "${msg}" >&2
			;;
	esac
}

#######################################
# Log an error message, send plain HTTP response if needed, and exit.
# Globals:
#   SERVER_PROTOCOL
# Arguments:
#   $@ - Error message text.
# Outputs:
#   Writes HTTP error body to stdout (when HTTP) and error line to stderr.
# Returns:
#   Exits with status 1.
#######################################
error() {
	local msg="$*"
	if [[ "${SERVER_PROTOCOL:-}" == 'HTTP' ]]; then
		printf 'Content-type: text/plain\r\n\r\n%s\n' "${msg}"
	fi
	log ERROR "${msg}"
	exit 1
}

#######################################
# Clean up background jobs and temporary FIFO to avoid zombie processes.
# Globals:
#   CLEANUP_SLEEP_SECONDS
#   FIFO
# Arguments:
#   None
# Outputs:
#   Writes debug message to stderr when DEBUG >= 1.
# Returns:
#   0 always
#######################################
cleanup() {
	local -a job_pids=()

	trap '' EXIT HUP INT TERM ABRT PIPE
	log DEBUG1 'Cleaning up processes and temporary files...'

	mapfile -t job_pids < <(jobs -pr)
	if (( ${#job_pids[@]} > 0 )); then
		kill -TERM "${job_pids[@]}" 2>/dev/null || true
		wait "${job_pids[@]}" 2>/dev/null || true
	fi

	sleep "${CLEANUP_SLEEP_SECONDS}"

	if [[ -n "${FIFO}" ]]; then
		fuser -k "${FIFO}" 2>/dev/null || true
		rm -f "${FIFO}"
	fi
}

#######################################
# Check whether a value consists solely of ASCII digits.
# Globals:
#   None
# Arguments:
#   $1 - Value to test.
# Outputs:
#   None
# Returns:
#   0 if numeric, 1 otherwise
#######################################
is_numeric() {
	[[ "$1" =~ ^[0-9]+$ ]]
}

#######################################
# Convert a target dimension into an even FFmpeg expression.
# Globals:
#   None
# Arguments:
#   $1 - Dimension in pixels or '-1'.
# Outputs:
#   Writes FFmpeg expression to stdout.
# Returns:
#   0 always
#######################################
round_even() {
	local value="$1"
	if [[ "${value}" == '-1' ]]; then
		printf '%s\n' '-1'
	else
		printf 'trunc(%s/2)*2\n' "${value}"
	fi
}

#######################################
# Check whether FFmpeg provides a given encoder.
# Globals:
#   FFMPEG
# Arguments:
#   $1 - Encoder name.
# Outputs:
#   None
# Returns:
#   0 if supported, 1 otherwise
#######################################
ffmpeg_has_encoder() {
	local target="$1"
	local encoder

	while read -r _ encoder _; do
		if [[ "${encoder}" == "${target}" ]]; then
			return 0
		fi
	done < <("${FFMPEG}" -hide_banner -encoders 2>/dev/null)
	return 1
}

#######################################
# Send HTTP response headers and create the output FIFO reader.
# Globals:
#   SERVER_PROTOCOL
#   REQUEST_METHOD
#   REMOTE_ADDR
#   CONTENT_TYPE
#   FIFO
# Arguments:
#   None
# Outputs:
#   Writes HTTP headers and stream body to stdout; logs disconnect to stderr.
# Returns:
#   0 on success; exits 0 on HEAD or 1 if FIFO creation fails.
#######################################
start_reply() {
	local line

	if [[ "${SERVER_PROTOCOL:-}" == 'HTTP' ]]; then
		printf 'Content-type: %s\r\n\r\n' "${CONTENT_TYPE}"
		if [[ "${REQUEST_METHOD:-}" == 'HEAD' ]]; then
			exit 0
		fi
	fi

	FIFO="$(mktemp -u /tmp/externremux.XXXXXX.fifo)"
	mkfifo "${FIFO}" || error 'Failed to create FIFO'

	cat "${FIFO}" <&- 2> >(
		while IFS= read -r line; do
			if [[ "${line}" == *'Broken pipe'* ]] \
				|| [[ "${line}" == *'write error'* ]]; then
				log INFO "Stream closed (${REMOTE_ADDR:-client} disconnected)"
			else
				log ERROR "cat: ${line}"
			fi
		done
	) &
}

#######################################
# Pass-through remux using cat.
# Globals:
#   DEBUG
#   FIFO
# Arguments:
#   None
# Outputs:
#   Streams stdin unchanged to FIFO.
# Returns:
#   0 always
#######################################
remux_cat() {
	start_reply
	exec 3<&0

	if (( DEBUG == 0 )); then
		cat <&3 >"${FIFO}" 2>/dev/null &
	else
		cat <&3 >"${FIFO}" &
	fi
}

#######################################
# Perform live remux/transcoding using FFmpeg.
# Globals:
#   FFMPEG, FFMPEG_PRESET, FFMPEG_LOGLEVEL, FFMPEG_ANALYZEDURATION
#   FFMPEG_PROBESIZE, FFMPEG_CRF, FFMPEG_GOP, FFMPEG_MAX_BITRATE
#   FFMPEG_BUF_SIZE, FFMPEG_DI_NV, FFMPEG_DI_VA, FFMPEG_DI_QS, FFMPEG_DI_SW
#   HWACCEL, DEBUG, FIFO, WIDTH, HEIGHT, VBR, ABR, ABR_MONO, DEINTERLACE
#   VC, AC, FFMPEG_PID, REMUX_PARAM_FFMPEG_LOGLEVEL, REMUX_VTYPE
# Arguments:
#   None
# Outputs:
#   Writes transcoded MPEG-TS stream to FIFO and logs diagnostics to stderr.
# Returns:
#   0 always (sets global FFMPEG_PID)
#######################################
remux_ffmpeg() {
	local ac="${AC}"
	local vc="${VC}"
	local orig_vc
	local codec_base=''
	local hw_vc=''
	local hwaccel="${HWACCEL}"
	local hw_mode='none'
	local hwdec=''
	local hwdev=''
	local hwenc_active=false
	local vc_mode='fixed'
	local deinterlace=false
	local ff_loglevel
	local gop="${FFMPEG_GOP}"
	local max_bitrate="${FFMPEG_MAX_BITRATE}"
	local buf_size="${FFMPEG_BUF_SIZE}"
	local crf="${FFMPEG_CRF}"
	local nv_preset
	local w="${WIDTH:-'-1'}"
	local h="${HEIGHT:-'-1'}"
	local qw
	local qh
	local sw
	local sh
	local qsv_deint=''
	local vf_string=''
	local line
	local -a a_opts=()
	local -a filter_opts=()
	local -a hw_input_params=()
	local -a input_params=()
	local -a v_opts=()
	local -a ff_args=()

	if [[ "${DEINTERLACE}" =~ ^(true|1)$ ]]; then
		deinterlace=true
	fi

	# Video codec decision
	case "${vc}" in
		auto-h264|auto-hevc)
			vc_mode="${vc}"
			if [[ "${vc}" == 'auto-h264' ]]; then
				if [[ "${REMUX_VTYPE:-}" == '27' && -z "${WIDTH}" \
					&& "${deinterlace}" == 'false' ]]; then
					vc='copy'
				else
					vc='libx264'
				fi
			else
				if [[ "${REMUX_VTYPE:-}" == '36' && -z "${WIDTH}" \
					&& "${deinterlace}" == 'false' ]]; then
					vc='copy'
				else
					vc='libx265'
				fi
			fi
			;;
	esac

	if [[ "${vc}" == 'copy' && "${hwaccel}" != 'none' ]]; then
		log DEBUG1 'Hardware acceleration disabled (vc=copy).'
		hwaccel='none'
	fi

	# Determine FFmpeg log level
	if [[ -n "${REMUX_PARAM_FFMPEG_LOGLEVEL:-}" ]]; then
		ff_loglevel="${REMUX_PARAM_FFMPEG_LOGLEVEL}"
	else
		case "${DEBUG}" in
			0) ff_loglevel="${FFMPEG_LOGLEVEL}" ;;
			1) ff_loglevel='warning' ;;
			2) ff_loglevel='info' ;;
			*) ff_loglevel='debug' ;;
		esac
	fi

	input_params=(
		'-loglevel' "${ff_loglevel}"
		'-nostats'
		'-fflags' '+genpts+igndts+discardcorrupt'
		'-analyzeduration' "${FFMPEG_ANALYZEDURATION}"
		'-probesize' "${FFMPEG_PROBESIZE}"
	)

	# Hardware acceleration setup (validate encoder before mutating inputs)
	if [[ "${hwaccel}" != 'none' && "${vc}" != 'copy' ]]; then
		orig_vc="${vc}"
		case "${vc}" in
			libx264) codec_base='h264' ;;
			libx265) codec_base='hevc' ;;
			*) codec_base='' ;;
		esac

		if [[ -n "${codec_base}" ]]; then
			case "${hwaccel}" in
				vaapi)
					hw_vc="${codec_base}_vaapi"
					hwdec='vaapi'
					hwdev='/dev/dri/renderD128'
					hw_input_params=(
						'-init_hw_device' "vaapi=myva:${hwdev}"
						'-filter_hw_device' 'myva'
					)
					;;
				nvenc)
					hw_vc="${codec_base}_nvenc"
					hwdec='cuda'
					;;
				qsv)
					hw_vc="${codec_base}_qsv"
					hwdec='qsv'
					hw_input_params=(
						'-init_hw_device' 'qsv=hw'
						'-filter_hw_device' 'hw'
					)
					;;
				*)
					log WARNING "Unsupported HWACCEL=${HWACCEL}; using SW."
					hwaccel='none'
					;;
			esac
		else
			hwaccel='none'
		fi

		if [[ "${hwaccel}" != 'none' ]]; then
			if ffmpeg_has_encoder "${hw_vc}"; then
				vc="${hw_vc}"
				hw_mode="${hwaccel}"
				hwenc_active=true
				input_params+=("${hw_input_params[@]}")
				input_params+=('-hwaccel' "${hwdec}")
				if [[ -n "${hwdev}" && "${hwaccel}" != 'vaapi' ]]; then
					input_params+=('-hwaccel_device' "${hwdev}")
				fi
			else
				log WARNING \
					"Encoder ${hw_vc} not found, falling back to ${orig_vc}."
				vc="${orig_vc}"
				hwaccel='none'
				hw_mode='none'
			fi
		fi
	fi

	log DEBUG1 "Video (${vc_mode}): VTYPE=${REMUX_VTYPE:-unset} -> vc=${vc}"

	# Video options
	if [[ "${vc}" == 'copy' ]]; then
		v_opts+=('-c:v' 'copy' '-flags:v' '+global_header')
		if [[ "${REMUX_VTYPE:-}" == '27' ]]; then
			v_opts+=('-bsf:v' 'h264_metadata=delete_filler=1,h264_mp4toannexb')
		elif [[ "${REMUX_VTYPE:-}" == '36' ]]; then
			v_opts+=('-bsf:v' 'hevc_mp4toannexb')
		fi
	else
		v_opts+=('-c:v' "${vc}" '-g' "${gop}" '-sc_threshold' '0')

		case "${hw_mode}" in
			nvenc)
				case "${FFMPEG_PRESET}" in
					ultrafast) nv_preset='p1' ;;
					superfast) nv_preset='p2' ;;
					veryfast)  nv_preset='p3' ;;
					faster)    nv_preset='p4' ;;
					fast)      nv_preset='p5' ;;
					medium)    nv_preset='p6' ;;
					slow)      nv_preset='p7' ;;
					*)         nv_preset='p4' ;;
				esac
				v_opts+=(
					'-preset' "${nv_preset}"
					'-tune' 'll'
					'-forced-idr' '1'
					'-delay' '0'
				)
				;;
			qsv)
				v_opts+=('-forced_idr' '1')
				;;
			vaapi)
				# VAAPI does not accept x264 -preset / -tune zerolatency flags.
				;;
			*)
				v_opts+=('-preset' "${FFMPEG_PRESET}" '-tune' 'zerolatency')
				;;
		esac

		if [[ -n "${VBR}" ]]; then
			v_opts+=(
				'-b:v' "${VBR}k"
				'-maxrate' "${VBR}k"
				'-bufsize' "$((VBR * 2))k"
			)
		else
			case "${hw_mode}" in
				nvenc) v_opts+=('-rc' 'vbr' '-cq' "${crf}") ;;
				vaapi) v_opts+=('-rc' 'vbr' '-global_quality' "${crf}") ;;
				*)     v_opts+=('-crf' "${crf}") ;;
			esac
			v_opts+=('-maxrate' "${max_bitrate}" '-bufsize' "${buf_size}")
		fi
	fi

	# Audio options
	if [[ "${ac}" == 'copy' || -z "${ABR}" ]]; then
		a_opts+=('-c:a' 'copy')
	else
		a_opts+=('-acodec' "${ac}" '-b:a' "${ABR}k")
		if is_numeric "${ABR}" && (( ABR > 0 && ABR < ABR_MONO )); then
			a_opts+=('-ac' '1')
		else
			a_opts+=('-ac' '2')
		fi
	fi

	# Filters (deinterlacing & scaling)
	if [[ "${vc}" != 'copy' ]]; then
		w="${WIDTH:--1}"
		h="${HEIGHT:--1}"
		log DEBUG2 "Filter: w=${w}, h=${h}, deinterlace=${deinterlace}"

		case "${hw_mode}" in
			nvenc)
				filter_opts+=('hwupload_cuda')
				if [[ "${deinterlace}" == 'true' ]]; then
					filter_opts+=("${FFMPEG_DI_NV:-bwdif_cuda=mode=0:deint=1}")
				fi
				w="$(round_even "${w}")"
				h="$(round_even "${h}")"
				if [[ "${w}" != '-1' || "${h}" != '-1' ]]; then
					filter_opts+=("scale_cuda=${w}:${h}")
				fi
				;;
			vaapi)
				filter_opts+=('format=nv12' 'hwupload')
				if [[ "${deinterlace}" == 'true' ]]; then
					filter_opts+=("${FFMPEG_DI_VA:-deinterlace_vaapi}")
				fi
				w="$(round_even "${w}")"
				h="$(round_even "${h}")"
				if [[ "${w}" != '-1' || "${h}" != '-1' ]]; then
					filter_opts+=("scale_vaapi=${w}:${h}")
				fi
				;;
			qsv)
				if [[ "${deinterlace}" == 'true' ]]; then
					qsv_deint="${FFMPEG_DI_QS:-deinterlace=1}"
				fi
				qw="${w}"
				qh="${h}"
				[[ "${qw}" == '-1' ]] && qw='iw'
				[[ "${qh}" == '-1' ]] && qh='ih'
				filter_opts+=(
					"vpp_qsv=${qsv_deint:+${qsv_deint}:}w=${qw}:h=${qh}"
				)
				;;
			*)
				if [[ "${deinterlace}" == 'true' ]]; then
					filter_opts+=("${FFMPEG_DI_SW:-yadif=0:-1:1}")
				fi
				if [[ "${w}" != '-1' || "${h}" != '-1' ]]; then
					sw="${w}"
					sh="${h}"
					[[ "${sw}" == '-1' ]] && sw='-2'
					[[ "${sh}" == '-1' ]] && sh='-2'
					filter_opts+=("scale=${sw}:${sh}")
				fi
				;;
		esac
	fi

	if (( ${#filter_opts[@]} > 0 )); then
		vf_string="$(IFS=,; printf '%s' "${filter_opts[*]}")"
	fi

	# Execute FFmpeg
	start_reply
	exec 3<&0

	ff_args=(
		"${input_params[@]}"
		'-i' '-'
		"${v_opts[@]}"
		"${a_opts[@]}"
	)
	if [[ -n "${vf_string}" ]]; then
		ff_args+=('-vf' "${vf_string}")
	fi
	ff_args+=('-f' 'mpegts' '-y' "${FIFO}")

	if (( DEBUG >= 1 )); then
		if [[ "${hwenc_active}" == 'true' ]]; then
			log DEBUG1 "HW acceleration active: ${hwaccel}"
		fi
		log DEBUG1 "FFmpeg command: ${FFMPEG} ${ff_args[*]}"
	fi

	"${FFMPEG}" "${ff_args[@]}" <&3 >/dev/null 2> >(
		while IFS= read -r line; do
			printf 'FFmpeg: %s\n' "${line}" >&2
		done
	) &

	FFMPEG_PID=$!
	log DEBUG1 "FFmpeg started with PID ${FFMPEG_PID}"
}

# -----------------------------------------------------------------------------
# Execution
# -----------------------------------------------------------------------------

DEBUG="${REMUX_PARAM_DEBUG:-${DEBUG}}"

if [[ -n "${LOGGER}" ]]; then
	exec 2> >("${LOGGER}" -t "vdr: [$$] ${0##*/}")
fi

trap cleanup EXIT HUP INT TERM ABRT PIPE

readonly INFO_CLIENT="${REMOTE_ADDR:+ to ${REMOTE_ADDR}}"
readonly INFO_SERVER=\
"${SERVER_NAME:+ via ${SERVER_NAME}}${SERVER_PORT:+:${SERVER_PORT}}"
readonly INFO_PROTO=\
" [${SERVER_PROTOCOL:-HTTP}${SERVER_SOFTWARE:+ / ${SERVER_SOFTWARE}}]"

if (( DEBUG >= 1 )); then
	log INFO \
		"Starting externremux (pid=$$)${INFO_CLIENT}${INFO_SERVER}${INFO_PROTO}"
	log DEBUG1 '--- Incoming parameters ---'
	for param_name in $(compgen -v REMUX_PARAM_); do
		log DEBUG1 "${param_name}=${!param_name}"
	done
	log DEBUG1 '-------------------------------'
else
	log INFO "Starting externremux (pid=$$)${INFO_CLIENT}${INFO_PROTO}"
fi

if (( ${REMUX_VPID:-0} <= 1 )); then
	CONTENT_TYPE='audio/mpeg'
else
	CONTENT_TYPE='video/mp2t'
fi

QUALITY="${REMUX_PARAM_QUALITY:-${QUALITY}}"
log DEBUG1 "Quality Profile: ${QUALITY}"
QUALITY="${QUALITY,,}"

VC="${FFMPEG_VC}"
AC="${FFMPEG_AC}"

# Profile definitions and parameter mapping:
#
# Core Parameters:
#   VBR: Video bitrate (kbps). If empty, uses Smart-Bitrate (CRF/CQ).
#   ABR: Audio bitrate (kbps). If empty, audio is copied.
#   WIDTH/HEIGHT: Target resolution. Empty or -1 keeps original/aspect ratio.
#
# Internal Logic Switches (REMUX_PARAM_*):
#   VC (Video Codec):
#     - copy, libx264, libx265, h264_nvenc, hevc_vaapi, etc.
#     - auto-h264 / auto-hevc: Smart detection (copies if source matches).
#   AC (Audio Codec):
#     - copy, aac, mp2, libfdk_aac, etc.
case "${QUALITY}" in
	# Smart profiles
	h264smart)  VBR='';   ABR=192; WIDTH='';   VC='auto-h264'; AC='aac'  ;;
	hevcsmart)  VBR='';   ABR=192; WIDTH='';   VC='auto-hevc'; AC='aac'  ;;

	# Fixed resolutions
	1080p)      VBR=8000; ABR=192; WIDTH=1920 ;;
	720p)       VBR=4500; ABR=128; WIDTH=1280 ;;
	540p)       VBR=2000; ABR=96;  WIDTH=960  ;;

	# Special modes
	copy)       VBR='';   ABR='';  WIDTH='';   VC='copy';      AC='copy' ;;
	live|web)   VBR='';   ABR=192; WIDTH='';   VC='copy';      AC='aac'  ;;

	# Mobile
	5g)         VBR=8000; ABR=160; WIDTH=1920 ;;
	lte)        VBR=3500; ABR=128; WIDTH=1280 ;;
	mobilesafe) VBR=1500; ABR=96;  WIDTH=960  ;;

	# Legacy
	dsl1000)    VBR=96;   ABR=16;  WIDTH=160  ;;
	dsl2000)    VBR=128;  ABR=16;  WIDTH=160  ;;
	dsl3000)    VBR=256;  ABR=16;  WIDTH=320  ;;
	dsl6000)    VBR=378;  ABR=32;  WIDTH=320  ;;
	dsl16000)   VBR=512;  ABR=32;  WIDTH=480  ;;
	wlan11)     VBR=768;  ABR=64;  WIDTH=640  ;;
	wlan54)     VBR=2048; ABR=128; WIDTH=''   ;;
	lan10)      VBR=4096; ABR='';  WIDTH='';   AC='copy' ;;

	*)          error "Unknown quality '${QUALITY}'" ;;
esac

# Parameter overrides and normalization
ABR="${REMUX_PARAM_ABR:-${ABR}}"
AC="${REMUX_PARAM_AC:-${AC}}"
DEINTERLACE="${REMUX_PARAM_DEINTERLACE:-${DEINTERLACE}}"
HEIGHT="${REMUX_PARAM_HEIGHT:-${HEIGHT}}"
HWACCEL="${REMUX_PARAM_HWACCEL:-${HWACCEL}}"
PROG="${REMUX_PARAM_PROG:-${PROG}}"
VBR="${REMUX_PARAM_VBR:-${VBR}}"
VC="${REMUX_PARAM_VC:-${VC}}"
WIDTH="${REMUX_PARAM_WIDTH:-${WIDTH}}"

AC="${AC,,}"
DEINTERLACE="${DEINTERLACE,,}"
HWACCEL="${HWACCEL,,}"
PROG="${PROG,,}"
VC="${VC,,}"

# Advanced URL filter overrides
FFMPEG_DI_NV="${REMUX_PARAM_DI_NV:-${FFMPEG_DI_NV}}"
FFMPEG_DI_VA="${REMUX_PARAM_DI_VA:-${FFMPEG_DI_VA}}"
FFMPEG_DI_QS="${REMUX_PARAM_DI_QS:-${FFMPEG_DI_QS}}"
FFMPEG_DI_SW="${REMUX_PARAM_DI_SW:-${FFMPEG_DI_SW}}"

# Check dependencies after resolving PROG override
if [[ "${PROG}" != 'cat' ]] && ! command -v "${FFMPEG}" >/dev/null 2>&1; then
	error "Executable '${FFMPEG}' not found. Please install ffmpeg."
fi

case "${PROG}" in
	cat)              remux_cat ;;
	ffmpeg|mencoder)  remux_ffmpeg ;;
	*)                error "Unknown remuxer program '${PROG}'" ;;
esac

if [[ -n "${FFMPEG_PID}" ]]; then
	wait "${FFMPEG_PID}"
	readonly EXIT_STATUS=$?

	# 0=OK, 130=SIGINT, 143=SIGTERM, 224=AVERROR(EPIPE) on client disconnect
	if (( EXIT_STATUS == 0 || EXIT_STATUS == 130 || EXIT_STATUS == 143 \
		|| EXIT_STATUS == 224 )); then
		log INFO \
			"FFmpeg ${FFMPEG_PID} exited normally (status ${EXIT_STATUS})."
	else
		log ERROR "FFmpeg process ${FFMPEG_PID} failed (status ${EXIT_STATUS})."
		exit "${EXIT_STATUS}"
	fi
else
	wait
fi

exit 0


# vim: ts=4 sw=4 noet:
# kate: space-indent off; indent-width 4; mixed-indent off;
