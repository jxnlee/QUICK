#!/usr/bin/env bash
set -euo pipefail

# require input file
if [[ $# -lt 1 ]]; then
	echo "usage: $0 <quick_input_file> [kernel_1 kernel_2 .. kernel_N]"
	echo " - No kernels specified: profiles full timeline with Nsight Systems (nsys)"
	echo " - >= 1 kernel specified: profiles target kernels with Nsight compute (ncu)"
	echo " - QUICK_EXE selects the QUICK binary (default: quick.cuda on PATH)"
	exit 1
fi

INPUT="$1"
shift # ensure remaining args ($@) are optional kernel names

if [[ ! -f "$INPUT" ]]; then
	echo "Error: Input file '$INPUT' not found." >&2
	exit 1
fi

# resolve the binary before changing directory
QUICK_EXE="${QUICK_EXE:-quick.cuda}"
if ! QUICK_BIN=$(command -v "$QUICK_EXE"); then
	echo "Error: QUICK binary '$QUICK_EXE' not found (source <install>/quick.rc or set QUICK_EXE)." >&2
	exit 1
fi
[[ "$QUICK_BIN" = /* ]] || QUICK_BIN="$PWD/$QUICK_BIN"

# Everything (reports, stats, QUICK .out) is written next to the input file.
# QUICK names its output by cutting the input path at the first '.', so run it
# from the input's directory on the bare file name.
OUT_DIR=$(cd "$(dirname "$INPUT")" && pwd)
IN_FILE=$(basename "$INPUT")
NAME="${IN_FILE%.in}"
REP_PATH="${OUT_DIR}/${NAME}"
cd "$OUT_DIR"

if [[ $# -eq 0 ]]; then
	echo "Mode   : Nsight Systems (nsys)"
	echo "Binary : ${QUICK_BIN}"
	echo "Input  : ${OUT_DIR}/${IN_FILE}"
	echo "Output : ${REP_PATH}.out"
	echo "Report : ${REP_PATH}.nsys-rep"
	echo "Stats  : ${REP_PATH}.nsys-stats"

	nsys profile \
		--output="${REP_PATH}" \
		--force-overwrite=true \
		--stats=true \
		"${QUICK_BIN}" "${IN_FILE}"

	nsys stats "${REP_PATH}.nsys-rep" --force-export true > "${REP_PATH}.nsys-stats"

	echo "Done. Inspect timeline on host device with:"
	echo "  nsys-ui ${REP_PATH}.nsys-rep"
	echo "You can view summary stats at: ${REP_PATH}.nsys-stats"
else
	# get all provided kernels
	KERNELS=$(IFS='|'; echo "$*")

	LAUNCH_SKIP="${LAUNCH_SKIP:-2}"
	LAUNCH_COUNT="${LAUNCH_COUNT:-2}"
	NCU_SET="${NCU_SET:-full}"

	echo "Mode           : Nsight Compute (ncu)"
	echo "Binary         : ${QUICK_BIN}"
	echo "Input          : ${OUT_DIR}/${IN_FILE}"
	echo "Output         : ${REP_PATH}.out"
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
		"${QUICK_BIN}" "${IN_FILE}"

	if [[ ! -f "${REP_PATH}.ncu-rep" ]]; then
		echo "Error: ncu wrote no report (no kernel matched the filter?)." >&2
		exit 1
	fi
	ncu -i "${REP_PATH}.ncu-rep" > "${REP_PATH}.ncu-stats"

	echo "Done."
	echo "You can view summary stats at ${REP_PATH}.ncu-stats"
fi
