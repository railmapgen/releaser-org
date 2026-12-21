#!/bin/bash
set -euo pipefail

staging_dir=""
current_manifest=""

init_config() {
    if [ -z "${1:-}" ]; then
        echo "Usage: $0 <repository-name> [target-dir]"
        exit 1
    fi

    repo_name="$1"
    custom_target_dir="${2:-}"
    remote_url="git@github.com:railmapgen/${repo_name}.git"
    workspace="/root/${repo_name}"
    target_dir="${custom_target_dir:-/www/${repo_name}}"
    target_dir="${target_dir%/}"
    state_dir="/root/.release-manifests"
    manifest_file="${state_dir}/${repo_name}${target_dir//\//_}.txt"
}

cleanup() {
    if [ -n "${staging_dir}" ]; then
        rm -rf "${staging_dir}"
    fi
    if [ -n "${current_manifest}" ]; then
        rm -f "${current_manifest}"
    fi
}

# Replace dst with src on the same filesystem so updates avoid a delete-before-copy window.
swap_path() {
    local src="$1"
    local dst="$2"

    if [ ! -d "${dst}" ] && [ ! -d "${src}" ]; then
        mv -f "${src}" "${dst}"
        return
    fi

    if [ -e "${dst}" ] || [ -L "${dst}" ]; then
        local backup
        backup="$(dirname "${dst}")/.$(basename "${dst}").old.$$"
        rm -rf "${backup}"
        mv "${dst}" "${backup}"
        if ! mv "${src}" "${dst}"; then
            mv "${backup}" "${dst}" || true
            exit 1
        fi
        rm -rf "${backup}"
    else
        mv "${src}" "${dst}"
    fi
}

# Always fetch and reset to origin/gh-pages so workspaces left on `main` cannot deploy raw source.
sync_gh_pages_repo() {
    if [ ! -d "${workspace}/.git" ]; then
        echo "Cloning new repository..."
        rm -rf "${workspace}"
        git clone --single-branch --branch gh-pages "${remote_url}" "${workspace}" --depth 1
        return
    fi

    echo "Updating existing repository..."
    git -C "${workspace}" remote set-url origin "${remote_url}" 2>/dev/null \
        || git -C "${workspace}" remote add origin "${remote_url}"
    git -C "${workspace}" fetch --depth 1 origin gh-pages
    git -C "${workspace}" checkout -B gh-pages FETCH_HEAD
    git -C "${workspace}" clean -fdx
}

# Create staging dir on the same filesystem as target_dir so mv is a rename.
prepare_staging_dir() {
    if [ -z "${custom_target_dir}" ]; then
        mkdir -p "$(dirname "${target_dir}")"
        staging_dir="$(mktemp -d "$(dirname "${target_dir}")/.${repo_name}.staging.XXXXXX")"
        chmod 755 "${staging_dir}"
    else
        mkdir -p "${target_dir}"
        staging_dir="$(mktemp -d "${target_dir}/.${repo_name}.staging.XXXXXX")"
    fi
}

stage_release_files() {
    local source_path entry
    shopt -s dotglob nullglob
    for source_path in "${workspace}"/*; do
        entry="$(basename "${source_path}")"
        case "${entry}" in
            .git|.github|.gitignore|.gitattributes|.prettierrc|.prettierignore|.eslintrc|.eslintrc.dev.json|.eslintignore|.npmrc|.gitlab-ci.yml)
                continue
                ;;
        esac
        cp -a "${source_path}" "${staging_dir}/"
    done
    shopt -u dotglob nullglob
}

patch_org_instance() {
    if [ -f "${staging_dir}/info.json" ]; then
        echo "Patching info.json..."
        python3 -c "import json, sys; p=sys.argv[1]; f=open(p, 'r+', encoding='utf-8'); info=json.load(f); info['instance']='Org'; f.seek(0); json.dump(info, f, indent=2); f.write('\n'); f.truncate(); f.close()" "${staging_dir}/info.json"
    fi
}

set_staging_permissions() {
    chown -R www-data:www-data "${staging_dir}"
}

# Dedicated app dir (e.g. /www/rmp): swap the whole directory so stale files are purged too.
deploy_dedicated_dir() {
    swap_path "${staging_dir}" "${target_dir}"
    staging_dir=""
    rm -f "${manifest_file}"
}

prune_removed_entries() {
    local entry
    if [ ! -f "${manifest_file}" ]; then
        return
    fi

    while IFS= read -r entry || [ -n "${entry}" ]; do
        if [ -n "${entry}" ] && ! grep -Fxq -- "${entry}" "${current_manifest}"; then
            rm -rf "${target_dir:?}/${entry}"
        fi
    done < "${manifest_file}"
}

# Shared dir (e.g. /www): swap non-HTML assets before HTML, then prune removed manifest entries.
deploy_shared_dir() {
    local staged_path entry
    mkdir -p "${state_dir}"
    current_manifest="$(mktemp)"

    shopt -s dotglob nullglob
    for staged_path in "${staging_dir}"/*; do
        entry="$(basename "${staged_path}")"
        printf '%s\n' "${entry}" >> "${current_manifest}"
        if [[ "${entry}" != *.html ]]; then
            swap_path "${staged_path}" "${target_dir}/${entry}"
        fi
    done
    for staged_path in "${staging_dir}"/*.html; do
        entry="$(basename "${staged_path}")"
        swap_path "${staged_path}" "${target_dir}/${entry}"
    done
    shopt -u dotglob nullglob

    prune_removed_entries
    mv "${current_manifest}" "${manifest_file}"
    current_manifest=""
}

main() {
    init_config "$@"
    trap cleanup EXIT

    sync_gh_pages_repo
    prepare_staging_dir
    stage_release_files
    patch_org_instance
    set_staging_permissions

    echo "Syncing ${repo_name} to ${target_dir}..."
    if [ -z "${custom_target_dir}" ]; then
        deploy_dedicated_dir
    else
        deploy_shared_dir
    fi

    echo "Update completed successfully."
}

main "$@"
