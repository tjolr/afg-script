#!/bin/bash
#
# merge_images_to_pdf.sh
# Compresses JPG images and merges them into a single PDF.
# Targets a final PDF size of 20-24MB by adjusting resolution and JPEG quality.
#
# Requirements: sips (macOS built-in), img2pdf (pip install img2pdf)
#
# Usage:
#   ./merge_images_to_pdf.sh [input_dir] [output.pdf] [target_mb]
#
# Examples:
#   ./merge_images_to_pdf.sh                          # Current dir, auto-named PDF, 22MB target
#   ./merge_images_to_pdf.sh ./images                 # Specific input dir
#   ./merge_images_to_pdf.sh ./images output.pdf      # Specific output name
#   ./merge_images_to_pdf.sh ./images output.pdf 15   # Custom target size (MB)

set -euo pipefail

INPUT_DIR="${1:-.}"
TARGET_MB="${3:-22}"

# Resolve input dir to absolute path
INPUT_DIR="$(cd "$INPUT_DIR" && pwd)"

# Default output name: parent folder name + .pdf, placed in the input dir
if [[ -n "${2:-}" ]]; then
    OUTPUT_PDF="$2"
    # Make relative paths relative to current working dir (not input dir)
    [[ "$OUTPUT_PDF" != /* ]] && OUTPUT_PDF="$(pwd)/$OUTPUT_PDF"
else
    DIRNAME="$(basename "$INPUT_DIR")"
    OUTPUT_PDF="$INPUT_DIR/${DIRNAME}.pdf"
fi

# --- Collect and sort images ---
# Finds all JPG/JPEG/PNG files, sorts them naturally (numbers in correct order)
IMAGES=()
while IFS= read -r f; do
    IMAGES+=("$f")
done < <(find "$INPUT_DIR" -maxdepth 1 \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \) | sort -V)

if [[ ${#IMAGES[@]} -eq 0 ]]; then
    echo "Error: No images found in $INPUT_DIR"
    exit 1
fi

echo "Found ${#IMAGES[@]} images in $INPUT_DIR"
echo "Target PDF size: ~${TARGET_MB}MB"
echo "Output: $OUTPUT_PDF"

# --- Calculate total original size ---
TOTAL_BYTES=0
for img in "${IMAGES[@]}"; do
    SIZE=$(stat -f%z "$img")
    TOTAL_BYTES=$((TOTAL_BYTES + SIZE))
done
TOTAL_MB=$(echo "scale=1; $TOTAL_BYTES / 1048576" | bc)
echo "Total original size: ${TOTAL_MB}MB"

# --- Determine compression settings ---
# Strategy: resize width + JPEG quality to hit target size.
# We start with a reasonable guess and do one adjustment pass if needed.
RATIO=$(echo "scale=3; $TARGET_MB / $TOTAL_MB" | bc)

# Get original width from first image
ORIG_WIDTH=$(sips -g pixelWidth "${IMAGES[0]}" 2>/dev/null | tail -1 | awk '{print $2}')

if (( $(echo "$RATIO >= 1.0" | bc -l) )); then
    # Images already small enough, use originals
    RESIZE_WIDTH=$ORIG_WIDTH
    QUALITY=90
else
    # Scale width proportionally (compression is roughly quadratic with dimension reduction)
    # and also reduce quality
    SCALE=$(echo "scale=3; sqrt($RATIO) * 1.3" | bc)
    if (( $(echo "$SCALE > 1.0" | bc -l) )); then
        SCALE="1.0"
    fi
    RESIZE_WIDTH=$(echo "$ORIG_WIDTH * $SCALE" | bc | cut -d. -f1)
    # Set quality based on how much compression is needed
    if (( $(echo "$RATIO < 0.15" | bc -l) )); then
        QUALITY=65
    elif (( $(echo "$RATIO < 0.3" | bc -l) )); then
        QUALITY=75
    elif (( $(echo "$RATIO < 0.5" | bc -l) )); then
        QUALITY=80
    else
        QUALITY=85
    fi
fi

# Minimum width to keep things readable
[[ $RESIZE_WIDTH -lt 1200 ]] && RESIZE_WIDTH=1200

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

compress_images() {
    local width=$1
    local quality=$2
    rm -f "$TMPDIR"/*.jpg "$TMPDIR"/*.jpeg "$TMPDIR"/*.png
    local i=0
    for img in "${IMAGES[@]}"; do
        # Zero-pad index so sort order is preserved
        local padded=$(printf "%04d" $i)
        local ext="${img##*.}"
        local outfile="$TMPDIR/${padded}.jpg"
        # Convert PNG to JPG; resize and compress JPGs
        sips --resampleWidth "$width" -s format jpeg -s formatOptions "$quality" "$img" --out "$outfile" 2>/dev/null
        i=$((i + 1))
    done
}

get_compressed_size() {
    local total=0
    for f in "$TMPDIR"/*.jpg; do
        local s=$(stat -f%z "$f")
        total=$((total + s))
    done
    echo $total
}

# --- First pass ---
echo ""
echo "Pass 1: width=${RESIZE_WIDTH}px, quality=${QUALITY}..."
compress_images "$RESIZE_WIDTH" "$QUALITY"
COMPRESSED_BYTES=$(get_compressed_size)
COMPRESSED_MB=$(echo "scale=1; $COMPRESSED_BYTES / 1048576" | bc)
echo "  Result: ${COMPRESSED_MB}MB"

TARGET_BYTES=$((TARGET_MB * 1048576))
LOW_BYTES=$(( (TARGET_MB - 2) * 1048576 ))
HIGH_BYTES=$(( (TARGET_MB + 2) * 1048576 ))

# --- Adjustment passes (up to 3) ---
for attempt in 1 2 3; do
    if [[ $COMPRESSED_BYTES -ge $LOW_BYTES && $COMPRESSED_BYTES -le $HIGH_BYTES ]]; then
        break
    fi

    # Adjust: scale width proportionally to hit target
    ADJUST=$(echo "scale=3; sqrt($TARGET_BYTES / $COMPRESSED_BYTES)" | bc)
    RESIZE_WIDTH=$(echo "$RESIZE_WIDTH * $ADJUST" | bc | cut -d. -f1)
    [[ $RESIZE_WIDTH -lt 1200 ]] && RESIZE_WIDTH=1200
    [[ $RESIZE_WIDTH -gt $ORIG_WIDTH ]] && RESIZE_WIDTH=$ORIG_WIDTH

    # Also nudge quality
    if [[ $COMPRESSED_BYTES -lt $LOW_BYTES ]]; then
        QUALITY=$((QUALITY + 5))
        [[ $QUALITY -gt 95 ]] && QUALITY=95
    elif [[ $COMPRESSED_BYTES -gt $HIGH_BYTES ]]; then
        QUALITY=$((QUALITY - 5))
        [[ $QUALITY -lt 30 ]] && QUALITY=30
    fi

    echo "Pass $((attempt + 1)): width=${RESIZE_WIDTH}px, quality=${QUALITY}..."
    compress_images "$RESIZE_WIDTH" "$QUALITY"
    COMPRESSED_BYTES=$(get_compressed_size)
    COMPRESSED_MB=$(echo "scale=1; $COMPRESSED_BYTES / 1048576" | bc)
    echo "  Result: ${COMPRESSED_MB}MB"
done

# --- Merge into PDF ---
echo ""
echo "Merging into PDF..."
SORTED_IMAGES=($(ls "$TMPDIR"/*.jpg | sort))
img2pdf "${SORTED_IMAGES[@]}" -o "$OUTPUT_PDF"

FINAL_SIZE=$(stat -f%z "$OUTPUT_PDF")
FINAL_MB=$(echo "scale=1; $FINAL_SIZE / 1048576" | bc)
echo ""
echo "Done! Created: $OUTPUT_PDF"
echo "Final size: ${FINAL_MB}MB (${#IMAGES[@]} pages)"
