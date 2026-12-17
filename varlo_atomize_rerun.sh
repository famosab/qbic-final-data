#!/usr/bin/env bash
#
# Rerun the varlociraptor calling steps of the sarek-311 run on ATOMIZED
# freebayes candidates. Reused from that run: scenario yaml,
# alignment-properties json, merged candidates, recalibrated CRAMs, images.
# See README.md for what is recomputed and why.
#
#   ./varlo_atomize_rerun.sh images      locate sarek's singularity images
#   ./varlo_atomize_rerun.sh check       verify the inputs of all four cases
#   ./varlo_atomize_rerun.sh sbatch-all  submit one SLURM job per case
#   ./varlo_atomize_rerun.sh status      job states + tail of each log
#
# Output layout (everything under PROJECT_DIR):
#   atomization/<case>/          atomized vcf, observations bcf, called vcf, final vcf
#   atomization/logs/<case>/     commands.log for that case
#   atomization/logs/            slurm logs, job scripts, submitted.txt
#   atomization/sif/             container images
#
# Every path below is overridable by environment; ATOMI_DIR and LOG_DIR are the
# output roots (deliberately not called WORK, which the cluster predefines).
set -euo pipefail
umask 002

# ------------------------------------------------------------------ config
PROJECT_DIR=${PROJECT_DIR:-/mnt/lustre/groups/nahnsen/nahbu450/pm4onco/2026-06/qbic-final-data}
ATOMI_DIR=${ATOMI_DIR:-$PROJECT_DIR/atomization}   # data: atomized vcfs, bcf, final vcfs
LOG_DIR=${LOG_DIR:-$ATOMI_DIR/logs}                # slurm logs, job scripts, command logs
SIF_DIR=${SIF_DIR:-$ATOMI_DIR/sif}                 # container images, beside the results

SAREK_OUT=${SAREK_OUT:-/mnt/lustre/groups/nahnsen/nahbu450/pm4onco/2026-10/sarek-311/sarek-311-results}
VARLO_DIR=${VARLO_DIR:-$SAREK_OUT/variant_calling/varlociraptor}
CRAM_DIR=${CRAM_DIR:-$SAREK_OUT/preprocessing/recalibrated}
CAND_DIR=${CAND_DIR:-$SAREK_OUT/variant_calling/freebayes}
FASTA=${FASTA:-/mnt/lustre/datasets/igenomes/Homo_sapiens/GATK/GRCh38/Sequence/WholeGenomeFasta/Homo_sapiens_assembly38.fasta}

SOM_EVENTS=${SOM_EVENTS:-"somatic_tumor_high somatic_tumor_low"}
GERM_EVENTS=${GERM_EVENTS:-germline}
FDR=${FDR:-0.05}
FORCE=${FORCE:-0}   # 1 = recompute even if a result already exists

# cpu1 by default: sarek's 470G was a per-chunk request for 1/15 of the exome,
# so it says nothing about this job, and asking for >460G is precisely what
# routes a job into the contended cpu2-hm queue. Slurm does not reserve --mem if
# it is omitted, so memory is not requested at all unless you set it; the jobs
# are then charged for what they use. Set SBATCH_MEM=64G etc. to enforce a cap.
SBATCH_PARTITION=${SBATCH_PARTITION:-cpu1}
SBATCH_MEM=${SBATCH_MEM:-}
SBATCH_TIME=${SBATCH_TIME:-23:00:00}  # cpu2-hm allows at most 24 h
SBATCH_CPUS=${SBATCH_CPUS:-8}

VARLO_SIF=${VARLO_SIF:-$SIF_DIR/varlociraptor-8.12.0.sif}
BCFTOOLS_SIF=${BCFTOOLS_SIF:-$SIF_DIR/bcftools_htslib-1.23.1.sif}
VARLO_WAVE=${VARLO_WAVE:-https://community-cr-prod.seqera.io/docker/registry/v2/blobs/sha256/47/4788613cdc4faf20c5ebb24da24575ec3d80a8a52a0daf1c986b742444fe6c99/data}
BCFTOOLS_WAVE=${BCFTOOLS_WAVE:-https://community-cr-prod.seqera.io/docker/registry/v2/blobs/sha256/0b/0b4d52ca9a56d07be3f78a12af654e5116f5112908dba277e6796fd9dfb83fe5/data}

SCRIPT=$( cd "$(dirname "$0")" && printf '%s/%s' "$PWD" "$(basename "$0")" )
CASES_SOMATIC="tumor-wes_vs_normal-wes tumor-ffpe_vs_normal-ffpe"
CASES_GERMLINE="normal-wes normal-ffpe"

say() { printf '%s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ images
need_engine() {
    [[ -n ${NO_CONTAINER:-} ]] && return 0
    command -v singularity >/dev/null && { SING=singularity; return; }
    type module >/dev/null 2>&1 || for f in /etc/profile.d/lmod.sh /etc/profile.d/modules.sh; do
        [[ -s $f ]] && source "$f" && break
    done
    type module >/dev/null 2>&1 && { module load singularity 2>/dev/null || module load apptainer 2>/dev/null || true; }
    if   command -v singularity >/dev/null; then SING=singularity
    elif command -v apptainer   >/dev/null; then SING=apptainer
    else die "neither singularity nor apptainer on PATH (module load singularity)"; fi
}

img_cmd() {   # img_cmd <sif> <cmd...>
    local sif=$1; shift
    "$SING" exec --bind "$PROJECT_DIR,$SAREK_OUT,$(dirname "$FASTA")" "$sif" "$@"
}
varlo() { img_cmd "$VARLO_SIF"    varlociraptor "$@"; }
bcf()   { img_cmd "$BCFTOOLS_SIF" bcftools "$@"; }

# local testing without containers: NO_CONTAINER=1 with both binaries on PATH
if [[ -n ${NO_CONTAINER:-} ]]; then
    varlo() { command varlociraptor "$@"; }
    bcf()   { command bcftools "$@"; }
fi

version_of() {   # name images by asking them, never by their file name
    img_cmd "$1" bash -c 'varlociraptor --version 2>/dev/null || bcftools --version 2>/dev/null' \
        2>/dev/null | head -1
}

# Nextflow names each cached image after its source URL, with the sha256 of the
# blob in the name, e.g.
#   .../sarek-311-work/singularity/community-cr-prod.seqera.io-docker-registry-
#      v2-blobs-sha256-47-4788613cdc...fe6c99-data.img
# so the known hashes below identify them directly, without opening anything.
VARLO_HASH=4788613cdc4faf20c5ebb24da24575ec3d80a8a52a0daf1c986b742444fe6c99
BCFTOOLS_HASH=0b4d52ca9a56d07be3f78a12af654e5116f5112908dba277e6796fd9dfb83fe5

# Nextflow writes into <work>/singularity and only reads from
# NXF_SINGULARITY_CACHEDIR, so both the run's own work dir and the users' cache
# locations are searched. The work dir is a sibling of the results dir
# (.../sarek-311/sarek-311-work), which is why the whole parent is scanned.
image_roots() {
    local base d
    base=$(dirname "$SAREK_OUT")
    for d in "${NXF_SINGULARITY_CACHEDIR:-}" "${APPTAINER_CACHEDIR:-}" \
             "${SINGULARITY_CACHEDIR:-}" \
             "$base"/*/singularity "$base"/singularity \
             "$base"/*/*/singularity \
             "$HOME/.apptainer/cache" "$HOME/.apptainer" \
             "$HOME/.singularity/cache" "$HOME/.singularity" \
             "$PROJECT_DIR/.singularity" "$PROJECT_DIR/.apptainer" \
             "$SIF_DIR"; do
        [[ -d $d ]] && printf '%s\n' "$d"
    done | awk '!seen[$0]++'
}

find_image_files() {
    find "$@" -maxdepth 3 -follow -type f -size +20M \
        \( -name '*.sif' -o -name '*.img' -o -name '*.simg' -o -name data \) \
        -print 2>/dev/null
}

# by hash first (instant, no execution), by asking the image as a fallback
link_hashed_images() {
    local roots=() d img hit=0
    while IFS= read -r d; do roots+=("$d"); done < <(image_roots)
    ((${#roots[@]})) || return 1
    if [[ ! -s $VARLO_SIF ]]; then
        img=$(find_image_files "${roots[@]}" | grep -F "sha256-${VARLO_HASH:0:2}-${VARLO_HASH}" | head -1) || img=
        img=${img:-$(find "${roots[@]}" -maxdepth 3 -follow -type f -size +20M -name '*varlociraptor*' 2>/dev/null | head -1)}
        [[ -n $img ]] && { ln -sf "$img" "$VARLO_SIF"; say "varlociraptor: $img"; hit=1; }
    fi
    if [[ ! -s $BCFTOOLS_SIF ]]; then
        img=$(find_image_files "${roots[@]}" | grep -F "sha256-${BCFTOOLS_HASH:0:2}-${BCFTOOLS_HASH}" | head -1) || img=
        img=${img:-$(find "${roots[@]}" -maxdepth 3 -follow -type f -size +20M -name '*bcftools*' 2>/dev/null | head -1)}
        [[ -n $img ]] && { ln -sf "$img" "$BCFTOOLS_SIF"; say "bcftools: $img"; hit=1; }
    fi
    [[ $hit == 1 ]]
}

find_images() {
    [[ -n ${NO_CONTAINER:-} ]] && return 0
    need_engine
    if [[ -s $VARLO_SIF && -s $BCFTOOLS_SIF ]]; then
        say "images ready: $(basename "$VARLO_SIF"), $(basename "$BCFTOOLS_SIF")"
        return 0
    fi
    mkdir -p "$SIF_DIR" 2>/dev/null || die "cannot create $SIF_DIR"
    link_hashed_images || true   # returns 1 when nothing matched; not an error yet
    [[ -s $VARLO_SIF && -s $BCFTOOLS_SIF ]] && return 0
    local roots=() img v n=0
    while IFS= read -r d; do roots+=("$d"); done < <(image_roots)
    ((${#roots[@]})) || die "no singularity cache dir found; run '$0 pull'"
    say "scanning ${#roots[@]} dir(s) and asking each image what it is"
    while IFS= read -r img; do
        n=$((n+1)); [[ $n -le 20 ]] && say "  trying $(basename "$img")"
        v=$(version_of "$img") || continue
        case $v in
            varlociraptor*) [[ -s $VARLO_SIF    ]] || { ln -sf "$img" "$VARLO_SIF";    say "varlociraptor: $img"; } ;;
            bcftools*)      [[ -s $BCFTOOLS_SIF ]] || { ln -sf "$img" "$BCFTOOLS_SIF"; say "bcftools: $img"; } ;;
        esac
        [[ -s $VARLO_SIF && -s $BCFTOOLS_SIF ]] && return 0
    done < <(find_image_files "${roots[@]}")
    say "tried $n candidate(s)"
    die "images not found. Run '$0 pull' (~240 MB, needs network) or set VARLO_SIF=... BCFTOOLS_SIF=..."
}

pull_images() {
    mkdir -p "$SIF_DIR"
    say "downloading images into $SIF_DIR (~240 MB)"
    curl -f -L -o "$VARLO_SIF"    "$VARLO_WAVE"
    curl -f -L -o "$BCFTOOLS_SIF" "$BCFTOOLS_WAVE"
}

# ------------------------------------------------------------------ steps
run() { printf '+ %s\n' "$*" >> "${CMDLOG:-/dev/null}"; "$@"; }

# Atomize the candidate VCF and prove it is atomic before anything consumes it.
atomize() {   # atomize <candidates.vcf.gz> <out-prefix>
    local out=$2.vcf.gz left
    if [[ $FORCE != 1 && -s $out && $out -nt $1 ]]; then
        say "reusing $(basename "$out")"
    else
        say "atomizing $(basename "$1")"
        printf '+ bcftools norm -f %s --atomize --check-ref s --rm-dup exact -m-any --atom-overlaps . %s | bcftools sort -Oz --write-index=tbi -o %s\n' \
            "$FASTA" "$1" "$out" >> "${CMDLOG:-/dev/null}"
        bcf norm -f "$FASTA" --atomize --check-ref s --rm-dup exact -m-any \
            --atom-overlaps . -Ou "$1" | bcf sort -Oz --write-index=tbi -o "$out" -
    fi
    # Refuse to hand varlociraptor an empty or still-blocky candidate set. A
    # record whose REF and ALT are equally long and longer than 1 bp is an
    # unatomized block (freebayes emits those); there must be none left.
    local nrec left
    nrec=$(bcf query -f '%POS\n' "$out" | wc -l)
    (( nrec > 0 )) || die "$(basename "$out") is empty - atomization failed"
    left=$(bcf query -f '%REF\t%ALT\n' "$out" \
           | awk -F'\t' 'length($1)>1 && length($1)==length($2)' | wc -l)
    (( left == 0 )) || die "$(basename "$out"): $left record(s) still non-atomic"
    CAND=$out
    say "  $(basename "$out"): $nrec records, all atomic"
}

preprocess() {   # preprocess <cram> <json> <candidates> <out.bcf>
    run varlo preprocess variants "$FASTA" --alignment-properties "$2" \
        --bam "$1" --candidates "$3" --atomic-candidate-variants --output "$4"
}

callvariants() {   # callvariants <scenario> <out.bcf> <alias=bcf...>
    local scen=$1 out=$2; shift 2
    run varlo call variants --output "$out" generic --scenario "$scen" --obs "$@"
}

filterfdr() {   # filterfdr <called.vcf.gz> <events> <out.vcf.gz>
    run varlo filter-calls control-fdr --mode local-smart "$1" \
        --events $2 --fdr "$FDR" > "$3.bcf"
    bcf sort -Oz --write-index=tbi -o "$3" "$3.bcf"
    rm -f "$3.bcf"
}

# ------------------------------------------------------------------ lookup
pick() {   # pick <dir> <glob> <what>
    local f
    f=$(ls "$1"/$2 2>/dev/null | head -1) || true
    [[ -s $f ]] || die "missing $3 in $1"
    printf '%s' "$f"
}

is_case() { [[ -d ${1%/} ]] && compgen -G "${1%/}/*.scenario.varlociraptor.yaml" >/dev/null; }

resolve_case() {   # <case name|path> -> case dir under VARLO_DIR
    local d=${1%/} s b
    is_case "$d" && { printf '%s' "$d"; return; }
    b=$(basename "$d")
    for s in "$VARLO_DIR" "$PROJECT_DIR" "$PWD"; do
        is_case "$s/$b" && { printf '%s' "$s/$b"; return; }
        is_case "$s/$d" && { printf '%s' "$s/$d"; return; }
    done
    die "no case dir for '$1' (searched $VARLO_DIR, $PROJECT_DIR)
       Expected a dir holding *.scenario.varlociraptor.yaml, e.g.
       $VARLO_DIR/tumor-wes_vs_normal-wes"
}

resolve_cram() {   # <sample|path> -> CRAM
    local c
    [[ -s $1 ]] && { printf '%s' "$1"; return; }
    for c in "$CRAM_DIR/$1/$1.recal.cram" "$CRAM_DIR/$1.recal.cram" "$CRAM_DIR/$1"; do
        [[ -s $c ]] && { printf '%s' "$c"; return; }
    done
    die "cannot resolve CRAM '$1' (CRAM_DIR=$CRAM_DIR; have: $(ls "$CRAM_DIR" 2>/dev/null | tr '\n' ' '))"
}

# ------------------------------------------------------------------ cases
somatic() {   # somatic <case> <tumor> <normal>
    local dir t n id out scen cand tj nj p
    dir=$(resolve_case "$1"); id=$(basename "$dir")
    t=$(resolve_cram "$2"); n=$(resolve_cram "$3")
    scen=$(pick "$dir" '*.scenario.varlociraptor.yaml' scenario)
    cand=$(pick "$dir" '*.freebayes.merged.vcf.gz' 'merged freebayes VCF')
    tj=$(pick "$dir" '*.tumor.alignment-properties.json'  'tumor json')
    nj=$(pick "$dir" '*.normal.alignment-properties.json' 'normal json')

    out=$ATOMI_DIR/$id
    [[ $FORCE != 1 && -s $out/$id.freebayes.somatic.varlociraptor.vcf.gz ]] && {
        say "skip $id (FORCE=1 to redo)"; return 0; }
    mkdir -p "$out"
    CMDLOG=$LOG_DIR/$id/commands.log; mkdir -p "$LOG_DIR/$id"; : > "$CMDLOG"
    printf '# case %s (somatic)\n# scenario %s\n# candidates %s\n# tumor %s / %s\n# normal %s / %s\n' \
        "$id" "$scen" "$cand" "$t" "$tj" "$n" "$nj" >> "$CMDLOG"
    say "== $id"

    # File names follow sarek's own prefixes (conf/modules/varlociraptor.config)
    # so every intermediate can be matched to the process that produced it.
    # sarek also embeds ${meta.chunk}; there is one chunk here, so .0 is used,
    # which keeps sarek's <id>.<caller>.<step>.<chunk> shape intact.
    local p=$out/$id.freebayes
    atomize     "$cand"      "$p.atomized"
    preprocess  "$t" "$tj"   "$CAND"   "$p.preprocess.tumor.0.bcf"
    preprocess  "$n" "$nj"   "$CAND"   "$p.preprocess.normal.0.bcf"
    callvariants "$scen" "$p.call.0.bcf" \
        "normal=$p.preprocess.normal.0.bcf" "tumor=$p.preprocess.tumor.0.bcf"
    bcf sort -Oz --write-index=tbi -o "$p.sort.called.vcf.gz" "$p.call.0.bcf"
    filterfdr   "$p.sort.called.vcf.gz" "$SOM_EVENTS" "$p.somatic.varlociraptor.vcf.gz"
    say "done: $p.somatic.varlociraptor.vcf.gz"
}

germline() {   # germline <case> <cram>
    local dir id out scen cram aj cand p
    dir=$(resolve_case "$1"); id=$(basename "$dir")
    cram=$(resolve_cram "$2")
    scen=$(pick "$dir" '*.scenario.varlociraptor.yaml' scenario)
    aj=$(pick "$dir" '*.alignment-properties.json' 'alignment-properties json')
    cand=$CAND_DIR/$id/$id.freebayes.filtered.vcf.gz
    [[ -s $cand ]] || die "missing germline candidates $cand"

    out=$ATOMI_DIR/$id
    [[ $FORCE != 1 && -s $out/$id.freebayes.germline.varlociraptor.vcf.gz ]] && {
        say "skip $id (FORCE=1 to redo)"; return 0; }
    mkdir -p "$out"
    CMDLOG=$LOG_DIR/$id/commands.log; mkdir -p "$LOG_DIR/$id"; : > "$CMDLOG"
    printf '# case %s (germline)\n# scenario %s\n# candidates %s\n# cram %s / %s\n' \
        "$id" "$scen" "$cand" "$cram" "$aj" >> "$CMDLOG"
    say "== $id"

    local p=$out/$id.freebayes
    atomize     "$cand"   "$p.atomized"
    preprocess  "$cram" "$aj" "$CAND" "$p.preprocess.normal.0.bcf"
    callvariants "$scen" "$p.call.0.bcf" "normal=$p.preprocess.normal.0.bcf"
    bcf sort -Oz --write-index=tbi -o "$p.sort.called.vcf.gz" "$p.call.0.bcf"
    filterfdr   "$p.sort.called.vcf.gz" "$GERM_EVENTS" "$p.germline.varlociraptor.vcf.gz"
    say "done: $p.germline.varlociraptor.vcf.gz"
}

# ------------------------------------------------------------------ slurm
check_all() {
    local d t n bad=0 ok=0
    for d in $CASES_SOMATIC; do
        t=${d%%_vs_*}; n=${d##*_vs_}
        if ( dir=$(resolve_case "$d") && resolve_cram "$t" >/dev/null && resolve_cram "$n" >/dev/null &&
             pick "$dir" '*.freebayes.merged.vcf.gz' merged >/dev/null &&
             pick "$dir" '*.tumor.alignment-properties.json' tj >/dev/null &&
             pick "$dir" '*.normal.alignment-properties.json' nj >/dev/null ) 2>/dev/null; then
            say "OK   somatic  $d"; ok=$((ok+1))
        else say "FAIL somatic  $d"; bad=$((bad+1)); fi
    done
    for d in $CASES_GERMLINE; do
        if ( dir=$(resolve_case "$d") && resolve_cram "$d" >/dev/null &&
             pick "$dir" '*.alignment-properties.json' aj >/dev/null &&
             [[ -s $CAND_DIR/$d/$d.freebayes.filtered.vcf.gz ]] ) 2>/dev/null; then
            say "OK   germline $d"; ok=$((ok+1))
        else say "FAIL germline $d"; bad=$((bad+1)); fi
    done
    say "$ok ok, $bad failed"
    (( bad == 0 ))
}

job_for() {   # job_for <kind> <case dir> <args...> -> job script path
    local kind=$1 dir=$2 name out
    shift 2
    name=$(basename "$dir"); out=$LOG_DIR/$name.job.sh
    mkdir -p "$LOG_DIR"
    {
        printf '#!/usr/bin/env bash\n'
        printf '#SBATCH --job-name=varlo_%s\n' "$name"
        printf '#SBATCH --partition=%s\n' "$SBATCH_PARTITION"
        [[ -n $SBATCH_MEM ]] && printf '#SBATCH --mem=%s\n' "$SBATCH_MEM"
        printf '#SBATCH --time=%s\n#SBATCH --cpus-per-task=%s\n' "$SBATCH_TIME" "$SBATCH_CPUS"
        printf '#SBATCH --output=%s/%s.%%j.log\n#SBATCH --error=%s/%s.%%j.log\n' \
            "$LOG_DIR" "$name" "$LOG_DIR" "$name"
        printf 'set -euo pipefail\n'
        for v in PROJECT_DIR ATOMI_DIR LOG_DIR SIF_DIR SAREK_OUT VARLO_DIR CRAM_DIR CAND_DIR FASTA \
                 VARLO_SIF BCFTOOLS_SIF FDR FORCE; do
            printf 'export %s=%q\n' "$v" "${!v}"
        done
        printf 'cd %q\n' "$PROJECT_DIR"
        printf 'echo "case %s (%s) on $(hostname) $(date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ)"\n' \
            "$name" "$kind"
        printf 'command -v singularity >/dev/null && echo "singularity $(command -v singularity)" || echo "singularity: NOT on PATH"\n'
        printf 'echo "image varlo:    $(ls -l %s 2>&1)\nimage bcftools: $(ls -l %s 2>&1)"\n' \
            "$VARLO_SIF" "$BCFTOOLS_SIF"
        printf 'bash %q %q %q ' "$SCRIPT" "$kind" "$dir"   # find_images is a no-op: sif/ is set
        printf '%q ' "$@"
        printf '\necho "end $(date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ)"\n'
    } > "$out"
    printf '%s' "$out"
}

submit() {   # submit <case name> <job script>
    local out id
    out=$(sbatch "$2" 2>&1) || { say "sbatch failed for $1: $out"; return 1; }
    id=${out##* }
    printf '%-28s job %s\n' "$1" "$id" >&2
    printf '%s\n' "$id" >> "$LOG_DIR/submitted.txt"
}

# The one place that decides which case is which kind. Iterating two lists and
# deriving the kind from the string is how 'tumor-ffpe_vs_normal-ffpe' once got
# submitted as a germline job; the kind is now attached explicitly.
case_specs() {
    local d
    for d in $CASES_SOMATIC;  do printf 'somatic|%s|%s|%s\n'  "$d" "${d%%_vs_*}" "${d##*_vs_}"; done
    for d in $CASES_GERMLINE; do printf 'germline|%s|%s|\n'    "$d" "$d"; done
}

# Never queue a second job for a case that is still running: two jobs writing
# one case dir race on the same output files.
running_cases() {
    command -v squeue >/dev/null 2>&1 || return 0
    squeue -h -u "$USER" -o '%j' 2>/dev/null | sed -n 's/^varlo_//p' | sort -u
}

sbatch_all() {
    local kind d t n script jobs=0 busy
    command -v sbatch >/dev/null || die "sbatch not found - run this on the m3 login node"
    mkdir -p "$LOG_DIR"
    local plimit
    plimit=$(sinfo -h -p "$SBATCH_PARTITION" -o '%l' 2>/dev/null | head -1) || plimit=
    [[ -n $plimit ]] && say "partition $SBATCH_PARTITION allows up to $plimit; requesting $SBATCH_TIME"

    busy=$(running_cases)
    [[ -n $busy ]] && die "jobs already queued for: $(printf '%s ' $busy)
       wait for them, or 'scancel' them first - two jobs writing one case dir clash"

    say "validating inputs"
    check_all || die "inputs incomplete (see FAIL lines above); nothing submitted"
    say "resolving images (once, here - the jobs then just reuse them)"
    find_images || die "cannot resolve images; run '$0 pull' first, nothing submitted"

    : > "$LOG_DIR/submitted.txt"
    while IFS='|' read -r kind d t n; do
        [[ -n $kind ]] || continue
        if [[ $kind == somatic ]]; then
            script=$(job_for somatic "$(resolve_case "$d")" "$t" "$n")
        else
            script=$(job_for germline "$(resolve_case "$d")" "$t")
        fi
        submit "$kind $d" "$script" && jobs=$((jobs+1))
    done < <(case_specs)
    say "$jobs job(s) submitted; logs in $LOG_DIR"
}

status() {
    local id f
    [[ -s $LOG_DIR/submitted.txt ]] || die "no submissions recorded in $LOG_DIR/submitted.txt"
    while IFS= read -r id; do
        printf '== job %s\n' "$id" >&2
        if command -v sacct >/dev/null 2>&1; then
            sacct -n -X -j "$id" --format=JobID,JobName%28,State,Elapsed,MaxRSS,ExitCode 2>/dev/null \
                | sed 's/^/   /' >&2
        fi
        f=$(ls "$LOG_DIR"/*."$id".log 2>/dev/null | head -1) || f=
        [[ -n $f ]] || f=$(ls "$LOG_DIR"/*."$id".out 2>/dev/null | head -1) || f=
        [[ -n $f ]] || { say "   no log file yet (still queued?)"; continue; }
        say "   $f"
        tail -n 15 "$f" | sed 's/^/   | /' >&2
    done < "$LOG_DIR/submitted.txt"
}

# ------------------------------------------------------------------ dispatch
case ${1:-help} in
    images)     find_images ;;
    pull)       pull_images ;;
    check)      find_images; check_all ;;
    sbatch-all) sbatch_all ;;
    status|logs) status ;;
    somatic)    shift; find_images; somatic "$@" ;;
    germline)   shift; find_images; germline "$@" ;;
    help|*)     awk 'NR>1 && /^#/ { print; next } NR>1 { exit }' "$0" ;;
esac
