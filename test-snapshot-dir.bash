#!/usr/bin/env bash
#
# Non-interactive check of httm's ".snapshot" directory (NetApp-style) support.
#
# For each test file, the expected set of unique snapshot versions is computed
# independently by stat-ing <mount>/.snapshot/*/<relative path>, deduplicated
# the way httm does (by size + modify time), and compared to what httm reports.
#
# Usage:
#   test-snapshot-dir.bash [-b /path/to/httm] [-d] [FILE_OR_DIR ...]
#
#   -b  httm binary (default: ./target/release/httm, then httm in PATH)
#   -d  also check deleted-file search (httm -d) on each test file's parent
#       directory against the .snapshot listing, and time a recursive search
#       (httm -d -R; reported only, never a failure; timeout $RECURSIVE_TIMEOUT,
#       default 60 s)
#
# Other users' home directories (anything under /home except /home/$USER) are
# always skipped, whether discovered or passed as arguments.
#
# With no FILE_OR_DIR, every nfs/nfs4 mount in /proc/mounts that has a
# .snapshot directory is probed, and a test file that exists in at least one
# snapshot is picked automatically.  Passing a directory picks a file under it.
#
# Exit status: 0 if every check passed, 1 if any failed, 2 on usage/setup errors.

set -u

HTTM=""
RUN_DELETED=0
FIND_DEPTH=4
FIND_LIMIT=300
RECURSIVE_TIMEOUT=${RECURSIVE_TIMEOUT:-60}

while getopts "b:dh" opt; do
    case "$opt" in
    b) HTTM="$OPTARG" ;;
    d) RUN_DELETED=1 ;;
    *)
        sed -n '2,/^set -u/{/^#/p}' "$0" | sed 's/^# \{0,1\}//'
        exit 2
        ;;
    esac
done
shift $((OPTIND - 1))

if [[ -z "$HTTM" ]]; then
    if [[ -x ./target/release/httm ]]; then
        HTTM=./target/release/httm
    elif command -v httm >/dev/null 2>&1; then
        HTTM=$(command -v httm)
    else
        echo "ERROR: no httm binary found; pass one with -b" >&2
        exit 2
    fi
fi

echo "httm binary: $HTTM ($("$HTTM" --version 2>/dev/null | head -1))"

# keep scratch files off NFS: deleting files there can leave .nfsXXXX files behind
TMPD=$(mktemp -d "${HTTM_TEST_TMP:-/tmp}/httm-test.XXXXXX") || exit 2
trap 'rm -rf "$TMPD"' EXIT

ME=${USER:-$(id -un)}

# never test inside other users' home directories: under /home, only /home/$ME
is_other_home() {
    case "$1/" in
    /home/"$ME"/*) return 1 ;;
    /home/?*) return 0 ;;
    *) return 1 ;;
    esac
}

FAILS=0
PASSES=0
pass() { echo "  PASS: $*"; PASSES=$((PASSES + 1)); }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS + 1)); }

# --- 1. which NFS mounts have a .snapshot directory? ----------------------------
# The entry is checked by name: filers usually hide it from directory listings.
declare -a SNAP_MOUNTS=()
echo
echo "== NFS mounts (from /proc/mounts) =="
while read -r src mnt fstype _rest; do
    case "$fstype" in nfs | nfs4) ;; *) continue ;; esac
    mnt=$(printf '%b' "$mnt") # unescape \040 etc.
    case "/$mnt/" in */.snapshot/*) continue ;; esac # snapshot submounts
    if is_other_home "$mnt"; then
        echo "  $mnt: skipped (another user's home directory)"
        continue
    fi
    if [[ -e "$mnt/.snapshot" ]]; then
        n=$(find "$mnt/.snapshot/" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
        echo "  $mnt ($fstype, $src): .snapshot present, $n snapshots"
        SNAP_MOUNTS+=("$mnt")
    else
        echo "  $mnt ($fstype, $src): no .snapshot"
    fi
done </proc/mounts

if [[ ${#SNAP_MOUNTS[@]} -eq 0 && $# -eq 0 ]]; then
    echo "No NFS mounts with a .snapshot directory found (autofs mounts must be"
    echo "triggered first, e.g. 'ls /path/to/mount'). Pass a file/dir explicitly."
    exit 2
fi

# return the longest .snapshot mount that contains $1
mount_for() {
    local p=$1 best="" m
    for m in "${SNAP_MOUNTS[@]}"; do
        case "$p/" in "$m"/*) [[ ${#m} -gt ${#best} ]] && best=$m ;; esac
    done
    echo "$best"
}

# print a file under $1 (a dir) that has at least one snapshot version
pick_file() {
    local dir=$1 mnt=$2
    find "$dir" -maxdepth "$FIND_DEPTH" -name .snapshot -prune -o -type f -print 2>/dev/null |
        head -n "$FIND_LIMIT" |
        while IFS= read -r f; do
            rel=${f#"$mnt"/}
            for s in "$mnt"/.snapshot/*/; do
                if [[ -e "$s$rel" ]]; then
                    echo "$f"
                    exit 0
                fi
            done
        done | grep .
}

# --- 2. build the list of test files -------------------------------------------
declare -a TEST_FILES=()
TARGETS=("$@")
[[ ${#TARGETS[@]} -eq 0 ]] && TARGETS=("${SNAP_MOUNTS[@]}")

for t in "${TARGETS[@]}"; do
    t=$(readlink -f -- "$t") || { echo "WARN: cannot resolve $t" >&2; continue; }
    if is_other_home "$t"; then
        echo "WARN: $t is in another user's home directory; skipping" >&2
        continue
    fi
    # a mount of /home itself: only search our own home directory
    [[ "$t" == /home ]] && t=/home/$ME
    mnt=$(mount_for "$t")
    if [[ -z "$mnt" ]]; then
        echo "WARN: $t is not on an NFS mount with a .snapshot directory; skipping" >&2
        continue
    fi
    if [[ -d "$t" ]]; then
        if f=$(pick_file "$t" "$mnt"); then
            TEST_FILES+=("$f")
        else
            echo "WARN: no file with a snapshot version found under $t (searched depth $FIND_DEPTH, $FIND_LIMIT files)" >&2
        fi
    else
        TEST_FILES+=("$t")
    fi
done

if [[ ${#TEST_FILES[@]} -eq 0 ]]; then
    echo "ERROR: no test files" >&2
    exit 2
fi

# --- 3. compare httm with an independent enumeration ---------------------------
# %y has nanosecond precision on all GNU stat versions; stat does not follow symlinks
key_of() { stat -c '%s|%y' -- "$1" 2>/dev/null; }

for f in "${TEST_FILES[@]}"; do
    mnt=$(mount_for "$f")
    rel=${f#"$mnt"/}
    echo
    echo "== $f"
    echo "   mount: $mnt   relative: $rel"

    # expected: unique (size, mtime) among snapshot copies
    expected=$(
        for s in "$mnt"/.snapshot/*/; do
            p="$s$rel"
            if [[ -e "$p" || -L "$p" ]]; then key_of "$p"; fi
        done | sort -u
    )
    n_expected=$(grep -c . <<<"$expected")

    start=$(date +%s.%N)
    out=$("$HTTM" --no-live -n -- "$f" 2>"$TMPD/err")
    rc=$?
    end=$(date +%s.%N)
    secs=$(awk -v a="$start" -v b="$end" 'BEGIN{printf "%.2f", b-a}')

    if [[ $rc -ne 0 ]]; then
        fail "httm exited $rc: $(head -3 "$TMPD/err")"
        continue
    fi

    got=$(while IFS= read -r p; do [[ -n "$p" ]] && key_of "$p"; done <<<"$out" | sort -u)
    n_got=$(grep -c . <<<"$out")
    echo "   httm listed $n_got versions in ${secs}s; expected $n_expected unique versions"

    if [[ "$got" == "$expected" && $n_got -eq $n_expected ]]; then
        pass "version list matches"
    else
        fail "version list differs"
        echo "$expected" >"$TMPD/expected"
        echo "$got" >"$TMPD/got"
        echo "     (< expected from .snapshot, > reported by httm; size|mtime)"
        diff "$TMPD/expected" "$TMPD/got" | sed 's/^/     /'
        echo "     per-snapshot detail (size|mtime|inode|path):"
        for s in "$mnt"/.snapshot/*/; do
            p="$s$rel"
            if [[ -e "$p" || -L "$p" ]]; then
                echo "       $(stat -c '%s|%y|%i|%n' -- "$p" 2>&1)"
            fi
        done
        echo "     httm with --dedup-by=disable:"
        "$HTTM" --no-live -n --dedup-by=disable -- "$f" 2>&1 | sed 's/^/       /'
        [[ -s "$TMPD/err" ]] && echo "     httm stderr: $(head -3 "$TMPD/err")"
    fi

    bad_paths=$(grep -v -F -- "$mnt/.snapshot/" <<<"$out" | grep -c .)
    if [[ $bad_paths -eq 0 ]]; then
        pass "all versions are under $mnt/.snapshot/"
    else
        fail "$bad_paths versions are not under $mnt/.snapshot/"
    fi

    for m in -m -m=target -m=relative; do
        [[ $m == -m=relative ]] && want=$rel || want=$mnt
        raw=$("$HTTM" "$m" -- "$f" 2>"$TMPD/err")
        m_rc=$?
        got_m=$(sed 's/.*" : "\(.*\)"$/\1/' <<<"$raw")
        if [[ "$got_m" == "$want" ]]; then
            pass "httm $m reports $want"
        else
            fail "httm $m reported '$got_m', expected '$want' (exit $m_rc)"
            echo "     stdout: $(head -3 <<<"$raw")"
            echo "     stderr: $(head -3 "$TMPD/err")"
        fi
    done

    if [[ $n_expected -gt 0 ]]; then
        last=$("$HTTM" -l -- "$f" 2>/dev/null | sed 's/.*" : "\(.*\)"$/\1/')
        if [[ -n "$last" && -e "$last" ]] && grep -qxF -- "$last" <<<"$out"; then
            pass "httm -l returns one of the listed versions"
        else
            fail "httm -l returned '$last'"
        fi
    fi

    if [[ $RUN_DELETED -eq 1 ]]; then
        dir=$(dirname -- "$f")
        reldir=$(dirname -- "$rel")
        [[ $reldir == . ]] && reldir=""

        # expected: names present in any snapshot of this directory but not live
        for s in "$mnt"/.snapshot/*/; do
            ls -A -- "$s$reldir" 2>/dev/null
        done | sort -u >"$TMPD/snap_names"
        ls -A -- "$dir" 2>/dev/null | sort -u >"$TMPD/live_names"
        comm -23 "$TMPD/snap_names" "$TMPD/live_names" | grep -vxF .snapshot >"$TMPD/expected_deleted"

        d_out=$("$HTTM" -d -n --no-live -- "$dir" 2>"$TMPD/err")
        d_rc=$?
        while IFS= read -r p; do [[ -n "$p" ]] && basename -- "$p"; done <<<"$d_out" |
            sort -u >"$TMPD/got_deleted"
        n_del=$(grep -c . "$TMPD/expected_deleted")

        if [[ $d_rc -ne 0 ]]; then
            fail "httm -d on $dir exited $d_rc: $(head -3 "$TMPD/err")"
        elif cmp -s "$TMPD/expected_deleted" "$TMPD/got_deleted"; then
            pass "httm -d on $dir lists the $n_del deleted names found in .snapshot"
        else
            fail "httm -d on $dir differs from .snapshot listing"
            echo "     (< expected from .snapshot, > reported by httm; names)"
            diff "$TMPD/expected_deleted" "$TMPD/got_deleted" | head -20 | sed 's/^/     /'
        fi

        # recursive search: timing information only, it can legitimately be slow
        # on large trees, as every subdirectory is read in every snapshot
        start=$(date +%s)
        if command -v timeout >/dev/null; then
            timeout "$RECURSIVE_TIMEOUT" "$HTTM" -d -n -R --no-live -- "$dir" >"$TMPD/rec" 2>"$TMPD/err"
            r_rc=$?
        else
            "$HTTM" -d -n -R --no-live -- "$dir" >"$TMPD/rec" 2>"$TMPD/err"
            r_rc=$?
        fi
        n_rec=$(grep -c . "$TMPD/rec")
        secs=$(($(date +%s) - start))
        if [[ $r_rc -eq 124 ]]; then
            echo "  INFO: httm -d -R on $dir still running after ${RECURSIVE_TIMEOUT}s (had printed $n_rec lines); not counted as a failure"
        elif [[ $r_rc -ne 0 ]]; then
            fail "httm -d -R on $dir exited $r_rc: $(head -3 "$TMPD/err")"
        else
            echo "  INFO: httm -d -R on $dir finished in ${secs}s, $n_rec lines"
        fi
    fi
done


echo
echo "== Summary: $PASSES passed, $FAILS failed"
[[ $FAILS -eq 0 ]]
