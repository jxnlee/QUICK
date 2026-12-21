#!/usr/bin/env bash
#
# Build several QUICK branches and profile every exp/*.in input with each one,
# so the same experiment can be repeated on any CUDA machine with one command.
#
#   exp/run_experiments.sh [label]
#
# Results go to exp/<label>/<branch>/ (input copy, QUICK .out, nsys report and
# stats, console log), plus exp/<label>/system.txt and exp/<label>/summary.tsv.
# label defaults to the GPU name, e.g. "NVIDIA_A100-SXM4-80GB".
#
# Each branch is checked out in its own git worktree under .exp-work/ and built
# there, so the current checkout is never switched. A branch is only rebuilt
# when its commit, the GPU architecture or the compiler changes.
#
# Optional environment variables:
#   BRANCHES         branches to compare      (default: "exp-baseline exp-xcopt")
#   INPUTS           input files              (default: exp/*.in)
#   QUICK_USER_ARCH  QUICK GPU arch name      (default: from the GPU's compute capability)
#   COMPILER         QUICK -DCOMPILER value   (default: GNU)
#   CMAKE_EXTRA      extra cmake arguments    (default: none)
#   JOBS             build parallelism        (default: nproc)
#   WORK_DIR         worktrees/builds/installs (default: <repo>/.exp-work)
#   FORCE_BUILD=1    rebuild even if the install is up to date
#   NSYS=0           skip Nsight Systems, just run QUICK (also used if nsys is missing)
#   GPU              nvidia-smi index or UUID of the GPU to use (default: 0, or the
#                    first entry of CUDA_VISIBLE_DEVICES)
#   COMMIT=1         commit exp/<label> to the current branch at the end
#   SUMMARY_ONLY=1   only rebuild exp/<label>/summary.tsv from existing results
#                    (no GPU or toolchain needed), e.g. SUMMARY_ONLY=1 exp/run_experiments.sh giddyup
#
# On a cluster, load the toolchain first (e.g. module load gcc cuda cmake) or
# submit it as a batch job, for example with SLURM:
#   sbatch -p <gpu-partition> -A <account> --gpus=1 -c 8 -t 02:00:00 \
#          --wrap "module load gcc cuda cmake; exp/run_experiments.sh"
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"

BRANCHES=${BRANCHES:-"exp-baseline exp-xcopt"}
COMPILER=${COMPILER:-GNU}
JOBS=${JOBS:-$(nproc)}
WORK_DIR=${WORK_DIR:-$REPO/.exp-work}
NSYS=${NSYS:-1}
CMAKE_EXTRA=${CMAKE_EXTRA:-}

die()  { echo "Error: $*" >&2; exit 1; }
note() { echo "==> $*"; }

# ----------------------------------------------------------------- summary
# total time and energy from the QUICK output; XC kernel time from nsys stats
summarize() {
	local b=$1 name=$2 dir="$OUT_ROOT/$1" out stats t e xc
	out="$dir/$name.out"; stats="$dir/$name.nsys-stats"
	t=$(awk '/TOTAL TIME/ {print $NF; exit}' "$out" 2> /dev/null)
	e=$(awk '/TOTAL ENERGY/ {print $NF; exit}' "$out" 2> /dev/null)
	xc="-	-"
	if [[ -f "$stats" ]]; then
		# the kernel table is "CUDA GPU Kernel Summary (cuda_gpu_kern_sum)" in new
		# nsys and "(gpukernsum)" in old ones; some versions print 1,234,567
		xc=$(awk '
			/CUDA GPU Kernel Summary/ {f = 1; next}
			f && /^ *-+ / {g = 1; next}
			g && NF == 0 {exit}
			g {ns = $2; gsub(/,/, "", ns); all += ns; if ($0 ~ /getxc|density/) xc += ns}
			END {if (all > 0) printf "%.1f\t%.1f", xc / 1e6, 100 * xc / all; else printf "-\t-"}' "$stats")
	fi
	printf "%s\t%s\t%s\t%s\t%s\n" "$name" "$b" "${t:--}" "${e:--}" "$xc"
}

write_summary() {
	local in_file name b
	{
		printf "input\tbranch\ttotal_s\tenergy\txc_kernels_ms\txc_pct_of_gpu\n"
		for in_file in "${INPUT_LIST[@]}"; do
			name=$(basename "$in_file" .in)
			for b in $BRANCHES; do summarize "$b" "$name"; done
		done
	} > "$OUT_ROOT/summary.tsv"

	echo
	column -t -s $'\t' "$OUT_ROOT/summary.tsv" 2> /dev/null || cat "$OUT_ROOT/summary.tsv"

	# flag energies that differ between branches by more than 1e-6 Hartree
	awk -F'\t' 'NR > 1 && $4 != "-" {
			if ($1 in ref) {d = $4 - ref[$1]; if (d < 0) d = -d; if (d > 1e-6) printf "WARNING: %s energy differs by %.2e between branches\n", $1, d}
			else ref[$1] = $4
		}' "$OUT_ROOT/summary.tsv"
}

if [[ "${SUMMARY_ONLY:-0}" == 1 ]]; then
	[[ $# -ge 1 ]] || die "SUMMARY_ONLY=1 needs the label of existing results, e.g. $0 giddyup"
	OUT_ROOT="$REPO/exp/$1"
	[[ -d "$OUT_ROOT" ]] || die "no results in $OUT_ROOT"
	mapfile -t INPUT_LIST < <(for f in "$OUT_ROOT"/*/*.in; do basename "$f"; done | sort -u)
	write_summary
	exit 0
fi

# ---------------------------------------------------------------- preflight
for tool in git cmake nvcc nvidia-smi; do
	command -v "$tool" > /dev/null || die "'$tool' not found on PATH (load your CUDA/compiler modules first)."
done
if [[ "$NSYS" == 1 ]] && ! command -v nsys > /dev/null; then
	echo "Warning: nsys not found, running QUICK without profiling." >&2
	NSYS=0
fi

# Pick one GPU and make QUICK use exactly that one. By default CUDA numbers
# devices fastest-first while nvidia-smi uses PCI order, so on a machine with
# mixed GPUs "device 0" can be two different cards (the build would then target
# the wrong architecture). Use PCI order and expose only the chosen GPU.
export CUDA_DEVICE_ORDER=PCI_BUS_ID
GPU_ID=${GPU:-${CUDA_VISIBLE_DEVICES:-0}}; GPU_ID=${GPU_ID%%,*}
GPU_NAME=$(nvidia-smi -i "$GPU_ID" --query-gpu=name --format=csv,noheader | head -1)
GPU_CC=$(nvidia-smi -i "$GPU_ID" --query-gpu=compute_cap --format=csv,noheader | head -1)
[[ -n "$GPU_CC" ]] || die "could not read the GPU compute capability from nvidia-smi."
export CUDA_VISIBLE_DEVICES=$GPU_ID

if [[ -z "${QUICK_USER_ARCH:-}" ]]; then
	case "$GPU_CC" in
		3.*)            QUICK_USER_ARCH=kepler ;;
		5.*)            QUICK_USER_ARCH=maxwell ;;
		6.*)            QUICK_USER_ARCH=pascal ;;
		7.0|7.2)        QUICK_USER_ARCH=volta ;;
		7.5)            QUICK_USER_ARCH=turing ;;
		8.0|8.6|8.7)    QUICK_USER_ARCH=ampere ;;
		8.9)            QUICK_USER_ARCH=adalovelace ;;
		9.*)            QUICK_USER_ARCH=hopper ;;
		10.*|11.*)      QUICK_USER_ARCH=blackwell ;;
		12.*)           QUICK_USER_ARCH=blackwell2 ;;
		*) die "no QUICK arch for compute capability $GPU_CC; set QUICK_USER_ARCH." ;;
	esac
fi

CUDA_VER=$(nvcc --version | sed -n 's/.*release \([0-9]*\.[0-9]*\).*/\1/p')
case "$CUDA_VER" in
	12.[5-9]|13.[3-9]) die "QUICK rejects CUDA $CUDA_VER (supported: 8.0-12.4 and 13.0-13.2). Load another CUDA module." ;;
esac

LABEL=${1:-$(echo "$GPU_NAME" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/_*$//')}
OUT_ROOT="$REPO/exp/$LABEL"
mkdir -p "$OUT_ROOT" "$WORK_DIR"

if [[ -n "${INPUTS:-}" ]]; then read -r -a INPUT_LIST <<< "$INPUTS"; else INPUT_LIST=("$REPO"/exp/*.in); fi
[[ -f "${INPUT_LIST[0]}" ]] || die "no input files found (INPUTS=${INPUTS:-exp/*.in})."

note "GPU $GPU_NAME (cc $GPU_CC) -> QUICK_USER_ARCH=$QUICK_USER_ARCH, CUDA $CUDA_VER"
note "branches: $BRANCHES"
note "results:  $OUT_ROOT"

# Resolve every branch to a commit once. Branches missing locally (e.g. on a
# fresh clone) are fetched from origin in a single git fetch, so there is at
# most one SSH connection / key prompt per run.
declare -A COMMIT
missing=()
for b in $BRANCHES; do
	git rev-parse -q --verify "refs/heads/$b^{commit}" > /dev/null \
		|| missing+=("+refs/heads/$b:refs/remotes/origin/$b")
done
if (( ${#missing[@]} )); then
	note "fetching ${#missing[@]} branch(es) from origin"
	git fetch -q origin "${missing[@]}" \
		|| die "could not fetch from origin (are the branches pushed, and can this machine reach origin?)."
fi
for b in $BRANCHES; do
	COMMIT[$b]=$(git rev-parse -q --verify "refs/heads/$b^{commit}" \
		|| git rev-parse -q --verify "refs/remotes/origin/$b^{commit}") \
		|| die "branch '$b' not found locally or on origin."
done

# ------------------------------------------------------------- system info
{
	echo "date:      $(date -Is)"
	echo "host:      $(hostname)"
	echo "gpu:       $GPU_NAME (cc $GPU_CC, index $GPU_ID)"
	nvidia-smi --query-gpu=index,name,compute_cap --format=csv,noheader | sed 's/^/all gpus:  /'
	echo "driver:    $(nvidia-smi -i "$GPU_ID" --query-gpu=driver_version --format=csv,noheader)"
	echo "cuda:      $CUDA_VER"
	echo "arch:      $QUICK_USER_ARCH"
	echo "compiler:  $COMPILER ($(${CXX:-g++} --version 2> /dev/null | head -1))"
	echo "cpu:       $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
	echo "nsys:      $([[ "$NSYS" == 1 ]] && nsys --version || echo disabled)"
	for b in $BRANCHES; do echo "branch:    $b ${COMMIT[$b]}"; done
} > "$OUT_ROOT/system.txt"

# ------------------------------------------------------------------ builds
build_branch() {
	local b=$1 commit src bld inst stamp want
	commit=${COMMIT[$b]}
	src="$WORK_DIR/src-$b"; bld="$WORK_DIR/build-$b"; inst="$WORK_DIR/install-$b"
	stamp="$inst/.exp-build-stamp"
	want="$commit $QUICK_USER_ARCH $COMPILER $CUDA_VER $CMAKE_EXTRA"

	if [[ "${FORCE_BUILD:-0}" != 1 && -f "$stamp" && "$(cat "$stamp")" == "$want" ]]; then
		note "[$b] install is up to date ($commit)"
		return
	fi

	if [[ -d "$src" ]]; then
		git -C "$src" checkout -q --detach "$commit"
	else
		git worktree prune
		git worktree add -q --detach "$src" "$commit"
	fi

	note "[$b] building $commit (log: $bld/build.log)"
	rm -rf "$bld" "$inst"
	mkdir -p "$bld"
	# shellcheck disable=SC2086
	if ! { cmake -S "$src" -B "$bld" -DCOMPILER="$COMPILER" -DCUDA=TRUE \
			-DQUICK_USER_ARCH="$QUICK_USER_ARCH" -DENABLEF=FALSE \
			-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$inst" $CMAKE_EXTRA \
		&& cmake --build "$bld" --parallel "$JOBS" \
		&& cmake --install "$bld"; } > "$bld/build.log" 2>&1; then
		tail -20 "$bld/build.log" >&2
		die "[$b] build failed, see $bld/build.log"
	fi
	echo "$want" > "$stamp"
}

for b in $BRANCHES; do build_branch "$b"; done

# -------------------------------------------------------------------- runs
nfail=0
for b in $BRANCHES; do
	inst="$WORK_DIR/install-$b"
	dest="$OUT_ROOT/$b"
	mkdir -p "$dest"
	for in_file in "${INPUT_LIST[@]}"; do
		name=$(basename "$in_file" .in)
		cp -f "$in_file" "$dest/$name.in"
		rm -f "$dest/$name.out" "$dest/$name.nsys-stats"
		note "[$b] $name ($(date +%T))"
		(
			set +u; source "$inst/quick.rc"; set -u
			if [[ "$NSYS" == 1 ]]; then
				QUICK_EXE="$inst/bin/quick.cuda" "$REPO/profile.sh" "$dest/$name.in"
			else
				cd "$dest" && "$inst/bin/quick.cuda" "$name.in"
			fi
		) > "$dest/$name.profile.log" 2>&1 || true

		# nsys exits 0 even when QUICK dies, so judge the run by its output
		if ! grep -q "TOTAL ENERGY" "$dest/$name.out" 2> /dev/null; then
			nfail=$((nfail + 1))
			echo "    FAILED: $(grep -m1 -hE '\[ERROR\]|^\| Error:' "$dest/$name.profile.log" "$dest/$name.out" 2> /dev/null || echo 'no energy in output')"
			echo "    see $dest/$name.profile.log"
		elif [[ "$NSYS" == 1 && ! -s "$dest/$name.nsys-stats" ]]; then
			echo "    WARNING: no nsys stats written, see $dest/$name.profile.log"
		fi
		used=$(awk -F: '/CUDA DEVICE NAME/ {sub(/^ */, "", $2); print $2; exit}' "$dest/$name.out" 2> /dev/null)
		if [[ -n "$used" && "$used" != "$GPU_NAME" ]]; then
			echo "    WARNING: QUICK ran on '$used', not '$GPU_NAME'"
		fi
	done
done

write_summary
(( nfail == 0 )) || echo "WARNING: $nfail run(s) failed, see the FAILED lines above."

if [[ "${COMMIT:-0}" == 1 ]]; then
	git add "exp/$LABEL"   # respects .gitignore (keeps .sqlite out)
	git commit -q -m "exp: results for $LABEL" && note "committed exp/$LABEL to $(git branch --show-current)"
fi
note "done: $OUT_ROOT"
