#!/bin/sh
# Generate the mint corpus on the source box.
#
#   sh gen-mint.sh [slices] [rows_per_slice] [baseline_rows]
#
# Every PAN is 4111111111110000 + card-base + (seq % cards), so a file whose
# -cards equals its -rows holds all-distinct cards, and a -card-base past every
# range used before holds cards no vault has ever seen. That is what makes a
# run a mint: each row assigns a new token rather than finding one.
#
# The slices are disjoint from each other and from the baseline, so a run can
# take a fresh slice and know its result is not contaminated by an earlier run
# having already minted those cards. A sweep needs one unused slice per point.
set -eu
SLICES=${1:-20}
ROWS=${2:-10000000}
BASE_ROWS=${3:-0}
W=/srv/xogta
JOBS=${JOBS:-$(nproc)}
# Past the baseline's 0..BASE_ROWS range with room to spare.
# Default: one distinct customer per row across the whole corpus, which is the
# heaviest case for keyring — a DEK minted for every record. Set it lower to
# separate custody's minting from keyring's.
CUSTOMERS=${CUSTOMERS:-$((SLICES * ROWS))}
MINT_ORIGIN=${MINT_ORIGIN:-200000000}
G=/opt/xogta/dist/xogta-gen

mkdir -p "$W/mint"
"$G" -rows 0 -copybook "$W/cust.cpy" 2>/dev/null
echo "copybook: $W/cust.cpy"

# One generator per core, tiling the row range; every field is a function of the
# record number alone, so the slices concatenate into the file one generator
# would have written.
#
# seq_origin is what keeps the customers disjoint. CUST-ID is seq % customers
# and there is no -customer-base to match -card-base, so giving every slice its
# own stretch of record numbers and setting -customers to the whole corpus makes
# CUST-ID globally distinct. Without it each slice repeats the previous slice's
# customers, only the first slice ever mints a DEK, and a mint benchmark
# silently measures the resolve path on the keyring side.
gen_file() {
	out=$1; rows=$2; cards=$3; cbase=$4; origin=${5:-0}
	[ -s "$out" ] && { echo "  $(basename "$out") exists, skipping"; return; }
	per=$(( (rows + JOBS - 1) / JOBS ))
	# j, not i: a shell function shares the caller's variables, and naming this
	# counter i left the caller's loop index at JOBS, so exactly one slice was
	# ever generated and the script then reported success.
	j=0
	while [ "$j" -lt "$JOBS" ]; do
		b=$((j * per)); this=$per
		[ $((b + this)) -gt "$rows" ] && this=$((rows - b))
		[ "$this" -gt 0 ] && "$G" -rows "$this" -seq-base $((origin + b)) -cards "$cards" \
			-card-base "$cbase" -customers "$CUSTOMERS" -data "$out.part-$j" 2>/dev/null &
		j=$((j + 1))
	done
	wait
	: > "$out"
	j=0
	while [ "$j" -lt "$JOBS" ]; do
		[ -f "$out.part-$j" ] && { cat "$out.part-$j" >> "$out"; rm -f "$out.part-$j"; }
		j=$((j + 1))
	done
	echo "  $(basename "$out"): $(du -h "$out" | cut -f1) cards=$cards base=$cbase"
}

# A separate resolve baseline is redundant: the first run over a slice is the
# cold mint, and running the same slice again is the warm resolve, on exactly
# the same rows. Pass a non-zero third argument only if a distinct file is
# wanted for some other reason.
if [ "$BASE_ROWS" -gt 0 ]; then
	echo "== baseline (resolve): $BASE_ROWS rows"
	gen_file "$W/base-100m.dat" "$BASE_ROWS" "$BASE_ROWS" 0
fi

echo "== mint slices: $SLICES x $ROWS rows, disjoint cards and customers ($CUSTOMERS distinct)"
i=0
while [ "$i" -lt "$SLICES" ]; do
	gen_file "$W/mint/slice-$i.dat" "$ROWS" "$ROWS" $((MINT_ORIGIN + i * ROWS)) $((i * ROWS))
	i=$((i + 1))
done

echo
echo "corpus: $(du -sh $W/mint | cut -f1) in $(ls $W/mint/*.dat 2>/dev/null | wc -l) slices"
df -h "$W" | tail -1
