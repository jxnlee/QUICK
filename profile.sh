#!/usr/bin/env bash 
set -euo pipefail

# requrie input file
if [[ $# -lt 1 ]]; then
	echo "usage: $0 <quick_input_file [kernel_1 kernel_2 .. kernel_N]"
	echo " - No kernels specified: profiles full timeline with Nsight Systems (nsys)"
	echo " - >= 1 kernel specified: profiles target kernels with Nsight compute (ncu)"
	exit 1
fi

INPUT="$1"
shift # ensure remaining args ($@) are optional kernel names

if [[ ! -f "$INPUT" ]]; then
	echo "Error: Input file '$INPUT' not found." >&2
	exit 1
fi

NAME=$(basename "$INPUT" .in)

mkdir -p "./profiling"
if [[ $# -eq 0 ]]; then
	OUT_DIR="./profiling/nsys"
	mkdir -p "$OUT_DIR"
	REP_PATH="${OUT_DIR}/${NAME}"
	
	echo "Mode   : Nsight Systems (nsys)"
	echo "Input  : ${INPUT}"
	echo "Report : ${REP_PATH}.nsys-rep"
	echo "Stats  : ${REP_PATH}.nsys-stats"

	nsys profile \
		--output="${REP_PATH}" \
		--force-overwrite=true \
		--stats=true \
		quick.cuda "${INPUT}"

	nsys stats "${REP_PATH}.nsys-rep" --force-export true > "${REP_PATH}.nsys-stats"

	echo "Done. Inspect timeline on host device with:"
	echo "  nsys-ui ${REP_PATH}.nsys-rep"
	echo "You can view summary stats at: ${REP_PATH}.nsys-stats"
else
	OUT_DIR="./profiling/ncu"
	mkdir -p "$OUT_DIR"
	REP_PATH="${OUT_DIR}/${NAME}"

	# get all provided kernels
	KERNELS=$(IFS='|'; echo "$*")

	LAUNCH_SKIP="${LAUNCH_SKIP:-2}"
	LAUNCH_COUNT="${LAUNCH_COUNT:-2}"
	NCU_SET="${NCU_SET:-full}"

	echo "Mode           : Nsight Compute (ncu)"
    	echo "Input          : ${INPUT}"
    	echo "Target Kernels : regex:\"${KERNELS}\""
    	echo "Report         : ${REP_PATH}.ncu-rep"
	echo "Stats          : ${REP_PATH}.ncu-stats"

	ncu \
		--set "${NCU_SET}" \
		-k "regex:${KERNELS}" \
		--launch-skip "${LAUNCH_SKIP}" \
		--launch-count "${LAUNCH_COUNT}" \
		--import-source yes \
		--kill yes \
		-f \
		-o "${REP_PATH}" \
		quick.cuda "${INPUT}"
	
	ncu -i "${REP_PATH}.ncu-rep" > "${REP_PATH}.ncu-stats"

	echo "Done."
	echo "You can view summary stats at ${REP_PATH}.ncu-stats"
fi
