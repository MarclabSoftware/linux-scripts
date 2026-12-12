#!/usr/bin/env bash

# Repository checks. Use --static/--tests to avoid the optional secret scans.
# No arguments also scans committable files, staged content and Git history.

set -Eeuo pipefail
IFS=$'\n\t'

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT
cd -- "${REPO_ROOT}"

die() {
    printf 'check: %s\n' "$*" >&2
    exit 1
}

# Keep NUL-delimited filenames and check the producer even after partial output.
read_repository_files() {
    local listing_fd listing_pid

    # The producer status is collected explicitly by wait below.
    # shellcheck disable=SC2312
    exec {listing_fd}< <(git ls-files -z "${inventory[@]}" "$@")
    listing_pid=$!
    mapfile -d '' -t candidates <&"${listing_fd}" || die 'could not read repository file list'
    exec {listing_fd}<&-
    wait "${listing_pid}" || die 'could not enumerate repository files'
}

# Selectors can be combined. No arguments preserves the complete release check.
strict=false
tracked_only=false
inventory=(--cached --others --exclude-standard)
run_static=false
run_tests=false
run_secrets=false
if (($# == 0)); then
    run_static=true
    run_tests=true
    run_secrets=true
fi
for option in "$@"; do
    case "${option}" in
        --static) run_static=true ;;
        --tracked-only)
            tracked_only=true
            inventory=(--cached)
            ;;
        --strict) strict=true ;;
        --tests) run_tests=true ;;
        --secrets) run_secrets=true ;;
        -h | --help)
            printf '%s\n' \
                'Usage: ./check.sh [--static] [--tests] [--secrets] [--tracked-only] [--strict]' \
                'No arguments: all checks. Selectors can be combined.' \
                '--static   Lint, syntax, formatting and executable modes.' \
                '--tests    Run all tests; report PASS, FAIL and SKIP (exit 77).' \
                '--tracked-only   Limit static checks and test discovery to tracked files.' \
                '--strict         Include preview and type checks, fail on skipped tests.' \
                '--secrets  Scan committable files, staged changes and Git history.'
            exit 0
            ;;
        *) die "unknown option: ${option}; see --help" ;;
    esac
done

# Scope modifiers alone must never implicitly request a history scan.
if [[ ${run_static} == false && ${run_tests} == false && ${run_secrets} == false ]]; then
    run_static=true
fi
[[ ${tracked_only} != true || ${run_secrets} != true ]] ||
    die '--secrets includes history and cannot be combined with --tracked-only'

# Inventory, filesystem and isolation errors stay fatal. Independent diagnostics
# can all be reported in one pass, including failures from more than one tool.
failures=0
run_validator() {
    local status
    "$@" || {
        status=$?
        printf 'FAIL %s (exit %d)\n' "$1" "${status}" >&2
        ((++failures))
    }
}

commands=(bash)
[[ ${tracked_only} != true ]] || commands+=(git)
if [[ ${run_static} == true && ${strict} == true ]]; then
    commands+=(ty)
fi
[[ ${run_static} != true ]] || commands+=(awk checkbashisms dash git grep python3 ruff shellcheck shfmt udevadm)
[[ ${run_secrets} != true ]] || commands+=(cat git gitleaks)
for command_name in "${commands[@]}"; do
    command -v "${command_name}" >/dev/null 2>&1 ||
        die "required command not found: ${command_name}"
done
if [[ ${run_static} == true || ${run_secrets} == true ]]; then
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
        die "repository root not found: ${REPO_ROOT}"
fi

if [[ ${run_static} == true ]]; then
    read_repository_files -- '*.sh'
    scripts=()
    for file in "${candidates[@]}"; do
        [[ ! -L ${file} ]] || die "symbolic-link input rejected: ${file}"
        [[ -f ${file} ]] && scripts+=("${file}")
    done
    ((${#scripts[@]} > 0)) || die "no shell scripts found"

    printf 'Checking %d shell scripts\n' "${#scripts[@]}"
    run_validator shellcheck --external-sources --severity=style --enable=all "${scripts[@]}"
    run_validator shfmt -d "${scripts[@]}"
    if [[ ${strict} == true ]]; then
        run_validator shfmt -s -d -i 4 -ci "${scripts[@]}"
    fi

    scratch=$(mktemp -d)
    trap 'rm -rf -- "${scratch}"' EXIT
    for file in "${scripts[@]}"; do
        IFS= read -r shebang <"${file}" || shebang=
        case ${shebang} in
            '#!/bin/sh')
                run_validator dash -n "${file}"
                run_validator checkbashisms --posix --extra "${file}"
                ;;
            *bash*)
                run_validator bash -n "${file}"
                ;;
            *)
                die "unsupported or missing shebang: ${file}"
                ;;
        esac

        # PY is the reserved quoted delimiter for executable Python snippets.
        if [[ ${file} == src/* ]]; then
            awk -v dir="${scratch}" -v script="${file##*/}" '
                inside && $0 == "PY" {close(output); inside=0; next}
                inside {print >output; next}
                /python3 .*<<\047PY\047/ {
                    output = dir "/" script "-" FNR ".py"
                    inside = 1
                }
                END {exit inside}
            ' "${file}"
        fi
    done
    shopt -s nullglob
    snippets=("${scratch}"/*.py)
    if ((${#snippets[@]})); then
        run_validator ruff check --isolated --no-cache --target-version py39 --select E9,F,I,PLE "${snippets[@]}"
    fi

    # Git executable bits are part of the release: a fresh clone must be directly
    # usable even when the current worktree happens to have permissive modes.
    entrypoints=(build.sh check.sh src/bootstrap.sh src/init/init.sh)
    for file in "${scripts[@]}"; do
        case ${file} in
            src/scripts/firewall_common.sh | src/scripts/media/media_common.sh | src/init/* | tests/*) ;;
            src/scripts/*) entrypoints+=("${file}") ;;
            *) ;;
        esac
    done
    for file in "${entrypoints[@]}"; do
        [[ -x ${file} ]] || die "entry point is not executable: ${file}"
        # Untracked scripts have no index entry yet; their filesystem mode is
        # checked above and Git will record it when they are added.
        index_entry=$(git ls-files -s -- "${file}")
        case ${index_entry} in
            "" | 100755\ *) ;;
            *) die "entry point is not executable in Git: ${file}" ;;
        esac
    done

    if grep -nHE '[[:blank:]]+$' "${scripts[@]}"; then
        die "trailing whitespace found"
    fi
    if grep -l $'\r$' "${scripts[@]}"; then
        die "CRLF line endings found"
    fi

    read_repository_files -- '*.env.example'
    env_examples=()
    for file in "${candidates[@]}"; do
        [[ ! -L ${file} ]] || die "symbolic-link input rejected: ${file}"
        [[ -f ${file} ]] && env_examples+=("${file}")
    done
    if ((${#env_examples[@]})); then
        run_validator shellcheck --shell=bash --severity=style --enable=all "${env_examples[@]}"
        run_validator shfmt -d -ln bash -i 4 -ci "${env_examples[@]}"
        for file in "${env_examples[@]}"; do run_validator bash -n "${file}"; done
    fi

    read_repository_files -- '*.py'
    python_files=()
    for file in "${candidates[@]}"; do
        [[ ! -L ${file} ]] || die "symbolic-link input rejected: ${file}"
        [[ -f ${file} ]] && python_files+=("${file}")
    done
    if ((${#python_files[@]})); then
        run_validator ruff check --no-cache "${python_files[@]}"
        run_validator ruff format --check --no-cache "${python_files[@]}"
        if [[ ${strict} == true ]]; then
            run_validator ruff check --preview --no-cache "${python_files[@]}"
            run_validator python3 -m mypy --strict --no-incremental --cache-dir="${scratch}/mypy" "${python_files[@]}"
            run_validator ty check --python-version 3.9 --error all "${python_files[@]}"
        fi
    fi

    if ((${#python_files[@]} + ${#snippets[@]})); then
        run_validator python3 -I -Werror -c '
import sys
from pathlib import Path
for name in sys.argv[1:]:
    compile(Path(name).read_bytes(), name, "exec")
' "${python_files[@]}" "${snippets[@]}"
    fi

    # udev requires installed filenames ending in .rules.
    read_repository_files -- 'udev/*.rules.example'
    for file in "${candidates[@]}"; do
        [[ ! -L ${file} ]] || die "symbolic-link input rejected: ${file}"
        [[ -f ${file} ]] || continue
        name="${file##*/}"
        cp -- "${file}" "${scratch}/${name%.example}"
        run_validator udevadm verify "${scratch}/${name%.example}"
    done
    printf 'Static checks: %d failed\n' "${failures}"

fi

if [[ ${run_tests} == true ]]; then
    shopt -s nullglob
    if [[ ${tracked_only} == true ]]; then
        read_repository_files -- 'tests/test_*.sh'
        tests=("${candidates[@]}")
    else
        tests=(tests/test_*.sh)
    fi
    ((${#tests[@]} > 0)) || die "no tests found"
    printf 'Running %d tests\n' "${#tests[@]}"
    passed=0
    failed=0
    skipped=0
    for test_file in "${tests[@]}"; do
        [[ -f ${test_file} && ! -L ${test_file} ]] || die "invalid test: ${test_file}"
        if bash "${test_file}"; then
            printf 'PASS %s\n' "${test_file}"
            passed=$((passed + 1))
        else
            status=$?
            if ((status == 77)); then
                printf 'SKIP %s\n' "${test_file}"
                skipped=$((skipped + 1))
            else
                printf 'FAIL %s (exit %d)\n' "${test_file}" "${status}" >&2
                failed=$((failed + 1))
            fi
        fi
    done
    printf 'Tests: %d passed, %d failed, %d skipped\n' "${passed}" "${failed}" "${skipped}"
    failures=$((failures + failed))
    if [[ ${strict} == true ]]; then failures=$((failures + skipped)); fi
fi

if [[ ${run_secrets} == true ]]; then

    # Scan every file that Git could commit, including untracked units and
    # documentation, while naturally excluding ignored private inventories.
    read_repository_files
    repository_files=()
    for file in "${candidates[@]}"; do
        [[ ! -L ${file} ]] || die "symbolic-link input rejected: ${file}"
        [[ -f ${file} ]] && repository_files+=("${file}")
    done

    {
        for file in "${repository_files[@]}"; do
            printf '\n# file: %s\n' "${file}"
            cat -- "${file}"
        done
    } | gitleaks stdin --no-banner --redact
    git diff --cached --no-ext-diff --no-textconv |
        gitleaks stdin --no-banner --redact
    gitleaks git --no-banner --redact .

fi

((failures == 0)) || die "${failures} required checks failed or skipped"
printf 'Selected checks passed\n'
