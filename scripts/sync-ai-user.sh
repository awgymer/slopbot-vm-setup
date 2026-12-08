#!/usr/bin/env bash
#
# Installs an agent user's dotfiles, and backs up any local changes first.
# Run as root from the root of this repo:
#   sudo ./scripts/sync-ai-user.sh [--dry-run] <username>
#
# The agent user gets copies, not symlinks, because this repo is in the
# ubuntu home, which is mode 700.
#
# Every run installs the repo version. A copy of each version installed is
# kept in STATE_DIR, and that is what tells a local change from a file that
# is only out of date:
#
#   No local change      The repo version goes in.
#   Local change         The file on disk moves to a dated folder in
#                        ~/.dotfile-backups, next to <file>.base, the version
#                        it was changed from. The repo version goes in.
#   No copy kept yet     As for a local change, since the two cannot be told
#                        apart. This happens once per file.
#
# Only the newest BACKUP_KEEP backup folders are kept. A folder that --import
# made, <date>-imported, is always kept.
#
# Every read and write inside the home runs as the agent user, not as root.
# The agent owns the home, and can put a symlink there that points outside
# it. Root would follow the link. The agent cannot, because the kernel
# checks its permissions. The agent cannot read the repo or STATE_DIR, so
# the copies that go from root into the home arrive on stdin.
#
# ~/.gitconfig belongs to the VM, not the repo: `gh auth setup-git` writes
# credential settings into it at each login. The repo's git settings go to
# ~/.config/git/config, which git also reads.
#
# Options:
#   --dry-run         Report what would happen, and change nothing.
#   --export <dir>    Copy the local changes to the distributed dotfiles into
#                     <dir>, and install nothing. Nothing else in the home is
#                     read. A new account, on this VM or another, takes them
#                     with --import. remove-ai-user.sh --keep-dotfiles uses
#                     this before it deletes the home.
#   --import <dir>    Take the changes that --export wrote. A file filled in
#                     from a template, such as .bash_secrets, goes into the
#                     home as it is. A changed repo dotfile goes to a backup
#                     folder with its .base, as a sync puts a local change,
#                     for a diff or merge. Nothing else is installed.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
USER_NAME=""   # required; set from the arguments below
USER_HOME=""
SRC_DIR="${REPO_DIR}/dotfiles-ai"
BACKUP_KEEP=2

USAGE="Usage: sudo $(basename "$0") [--dry-run] [--export <dir> | --import <dir>] <username>"
DRY_RUN=0
EXPORT_DIR=""
IMPORT_DIR=""
while (( $# )); do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --export|--import)
            if [[ -z "${2:-}" ]]; then
                echo "ERROR: $1 needs a directory" >&2
                exit 2
            fi
            if [[ "$1" == --export ]]; then
                EXPORT_DIR="$2"
            else
                IMPORT_DIR="$2"
            fi
            shift
            ;;
        -h|--help)
            echo "$USAGE"
            exit 0
            ;;
        -*)
            echo "ERROR: unknown option '$1'" >&2
            exit 2
            ;;
        *)
            if [[ -n "$USER_NAME" ]]; then
                echo "ERROR: give one user name, not '${USER_NAME}' and '$1'" >&2
                exit 2
            fi
            USER_NAME="$1"
            ;;
    esac
    shift
done
if [[ -z "$USER_NAME" ]]; then
    echo "ERROR: give the user name — ${USAGE}" >&2
    exit 2
fi
if [[ -n "$EXPORT_DIR" && -n "$IMPORT_DIR" ]]; then
    echo "ERROR: --export and --import do not go together" >&2
    exit 2
fi

if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: run this script as root — sudo $(basename "$0")" >&2
    exit 1
fi
if [[ ! -d "$SRC_DIR" ]]; then
    echo "ERROR: no dotfiles directory at ${SRC_DIR}" >&2
    exit 1
fi
if ! id "$USER_NAME" &>/dev/null; then
    echo "ERROR: user '${USER_NAME}' does not exist — run setup-ai-user.sh first" >&2
    exit 1
fi
# Take the home directory from the account, rather than assume /home/<name>.
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [[ -z "$USER_HOME" || ! -d "$USER_HOME" ]]; then
    echo "ERROR: no home directory for '${USER_NAME}'" >&2
    exit 1
fi

# The versions installed last. Root's, so the agent user cannot change them.
# The path comes from lib/agent-paths.sh, as in the other agent scripts.
# shellcheck source=lib/agent-paths.sh
source "${SCRIPT_DIR}/lib/agent-paths.sh"
resolve_agents_root
set_agent_paths "$USER_NAME"
BACKUP_ROOT="${USER_HOME}/.dotfile-backups"
BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y-%m-%dT%H-%M-%S)"
BACKED_UP=()

# ---------------------------------------------------------------------------
# Run a command as the agent user. runuser keeps the rest of the environment,
# so HOME is set here and every path below is explicit.
# ---------------------------------------------------------------------------
as_user() {
    runuser -u "$USER_NAME" -- env HOME="$USER_HOME" "$@"
}

# ---------------------------------------------------------------------------
# Write stdin to a file in the home, as the agent user. The file is made
# new, so a symlink in its place is removed and not followed.
#   write_as_user <dest> <mode> < <source>
# ---------------------------------------------------------------------------
write_as_user() {
    as_user sh -c 'rm -f -- "$1" && umask 077 && cat > "$1" && chmod "$2" "$1"' _ "$1" "$2"
}

# ---------------------------------------------------------------------------
# Move a file into this run's backup folder, with the version it came from.
# ---------------------------------------------------------------------------
backup_file() {
    local rel="$1"

    BACKED_UP+=("$rel")
    (( DRY_RUN )) && return
    as_user mkdir -p "$(dirname "${BACKUP_DIR}/${rel}")"
    as_user mv "${USER_HOME}/${rel}" "${BACKUP_DIR}/${rel}"
    if [[ -f "${STATE_DIR}/${rel}" ]]; then
        write_as_user "${BACKUP_DIR}/${rel}.base" 644 < "${STATE_DIR}/${rel}"
    fi
}

# ---------------------------------------------------------------------------
# Install one file, and back up the file on disk if it has local changes.
# ---------------------------------------------------------------------------
install_dotfile() {
    local src="$1" rel="$2"
    local dest="${USER_HOME}/${rel}" last="${STATE_DIR}/${rel}" note dry

    if ! as_user test -e "$dest"; then
        note="installed"
        dry="would install"
    elif as_user cmp -s - "$dest" < "$src"; then
        note="no change"
        dry="no change"
    elif [[ -f "$last" ]] && as_user cmp -s - "$dest" < "$last"; then
        note="updated"
        dry="would update"
    elif [[ -f "$last" ]]; then
        note="local changes backed up, then updated"
        dry="local changes — would back up, then update"
        backup_file "$rel"
    else
        note="no record of the last version — backed up, then updated"
        dry="no record of the last version — would back up, then update"
        backup_file "$rel"
    fi

    if (( DRY_RUN )); then
        echo "    ${dest} (${dry})"
        return
    fi
    if [[ "$note" != "no change" ]]; then
        as_user mkdir -p "$(dirname "$dest")"
        write_as_user "$dest" 644 < "$src"
    fi
    install -D -m 600 "$src" "$last"
    echo "    ${dest} (${note})"
}

# ---------------------------------------------------------------------------
# Export: copy the local changes to the distributed dotfiles out of the home,
# for a new account on this VM or another. Nothing else in the home is read.
#
#   backup/<rel>         A repo dotfile that differs from the version
#   backup/<rel>.base    installed last, and from the repo. The .base is the
#                        version it was changed from, or the repo version
#                        when no copy was kept.
#   install/<rel>        A file made from an .example template, such as
#                        .bash_secrets, that differs from the template.
#
# The reads in the home run as the agent, as everywhere here. Root writes
# the export, and --import reads it as root, so the directory must be out of
# the agent's reach: a symlink that the agent put on the path would send the
# files elsewhere, or bring in a file that the agent chose. Every directory
# on the path that exists must be owned by root, with no write bit for group
# or others. That rules out the home, the workspace and /tmp by what they
# are, not by their names. ACLs are not examined.
# ---------------------------------------------------------------------------
check_root_only_path() {
    local canon prefix="" comp owner mode
    local -a parts
    canon="$(realpath -m -- "$1")"
    IFS=/ read -ra parts <<< "${canon#/}"
    for comp in "${parts[@]}"; do
        prefix="${prefix}/${comp}"
        [[ -e "$prefix" ]] || break
        read -r owner mode < <(stat -c '%u %a' -- "$prefix")
        # The last two octal digits are group and other. 2, 3, 6 and 7 have
        # the write bit.
        if [[ "$owner" != 0 || "$mode" =~ [2367][0-7]$ || "$mode" =~ [2367]$ ]]; then
            echo "ERROR: ${prefix} is open to others than root (owner ${owner}, mode ${mode})." >&2
            echo "       Root reads and writes the export, so every directory on the" >&2
            echo "       way to it must be root's and not writable by group or others." >&2
            exit 2
        fi
    done
}

export_dotfiles() {
    local dir="$1" src rel dest last base count=0

    if [[ "$dir" != /* ]]; then
        echo "ERROR: --export needs an absolute path" >&2
        exit 2
    fi
    # Write to the path that the check examines. The path as given can go
    # through a symlink, which the check would resolve and the writes would
    # follow again later.
    dir="$(realpath -m -- "$dir")"
    check_root_only_path "$dir"
    if [[ -e "$dir" && -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        echo "ERROR: ${dir} exists and is not empty" >&2
        exit 1
    fi
    umask 077
    (( DRY_RUN )) || install -d -m 700 -o root -g root "$dir"

    echo "==> Exporting the local dotfile changes of ${USER_NAME} to ${dir}"
    while IFS= read -r src; do
        rel="${src#"${SRC_DIR}"/}"
        dest="${USER_HOME}/${rel}"
        last="${STATE_DIR}/${rel}"
        as_user test -f "$dest" || continue
        # The same as the repo: nothing to carry.
        as_user cmp -s - "$dest" < "$src" && continue
        # The same as the version installed last: only out of date.
        [[ -f "$last" ]] && as_user cmp -s - "$dest" < "$last" && continue
        base="$last"
        [[ -f "$base" ]] || base="$src"
        count=$((count + 1))
        if (( DRY_RUN )); then
            echo "    ~/${rel} (local changes — would export)"
            continue
        fi
        mkdir -p "$(dirname "${dir}/backup/${rel}")"
        as_user cat -- "$dest" > "${dir}/backup/${rel}"
        cp "$base" "${dir}/backup/${rel}.base"
        echo "    ~/${rel} (local changes)"
    done < <(find "$SRC_DIR" -type f ! -name "*.example" | sort)

    while IFS= read -r src; do
        rel="${src#"${SRC_DIR}"/}"
        rel="${rel%.example}"
        dest="${USER_HOME}/${rel}"
        as_user test -f "$dest" || continue
        # Still the template: nothing was filled in.
        as_user cmp -s - "$dest" < "$src" && continue
        count=$((count + 1))
        if (( DRY_RUN )); then
            echo "    ~/${rel} (filled in from the template — would export)"
            continue
        fi
        mkdir -p "$(dirname "${dir}/install/${rel}")"
        as_user cat -- "$dest" > "${dir}/install/${rel}"
        echo "    ~/${rel} (filled in from the template)"
    done < <(find "$SRC_DIR" -type f -name "*.example" | sort)

    if (( ! count )); then
        echo "    (no local changes to export)"
        (( DRY_RUN )) || rmdir "$dir"
    fi
}

# ---------------------------------------------------------------------------
# Import: take what --export wrote. The files from templates go into the
# home as they are, over the copies made from the templates. One that was
# filled in again after the export is kept, and the import goes to the
# backup folder instead. The changed repo dotfiles go to a dated backup
# folder, as a sync puts a local change,
# and the diff commands are listed. The home must already have its dotfiles,
# so run this after a sync. The export is left where it is.
# ---------------------------------------------------------------------------
import_dotfiles() {
    local dir="$1" f rel dest tmpl bdir="${BACKUP_DIR}-imported" count=0 open

    # Read from the path that the checks examine, as the export does.
    dir="$(realpath -m -- "$dir")"
    if [[ ! -d "$dir" ]]; then
        echo "ERROR: no export at ${dir}" >&2
        exit 1
    fi
    # Root reads the files of the export. If the agent can change an entry in
    # it, the agent can put a symlink in the place of a file or a directory
    # after find lists it, and root then reads a file that the agent chose.
    # So the path gets the check of --export, and each entry in the export
    # must be root's and not writable by group or others. A symlink is not
    # read, so its mode does not count.
    check_root_only_path "$dir"
    open="$(find "$dir" -mindepth 1 \( ! -uid 0 -o \( ! -type l -perm /022 \) \) \
                -print -quit)"
    if [[ -n "$open" ]]; then
        echo "ERROR: ${open} is open to others than root." >&2
        echo "       Root reads the export, so each file and directory in it must" >&2
        echo "       be root's and not writable by group or others." >&2
        exit 2
    fi

    if [[ -d "${dir}/install" ]]; then
        echo "==> Installing the files of ${USER_NAME} from ${dir}/install"
        while IFS= read -r f; do
            rel="${f#"${dir}/install/"}"
            dest="${USER_HOME}/${rel}"
            tmpl="${SRC_DIR}/${rel}.example"
            count=$((count + 1))
            if as_user test -e "$dest" && as_user cmp -s - "$dest" < "$f"; then
                echo "    ~/${rel} (no change)"
            elif as_user test -e "$dest" \
                  && ! { [[ -f "$tmpl" ]] && as_user cmp -s - "$dest" < "$tmpl"; }; then
                # The file in the home is not the template and not the
                # import: somebody filled it in after the export. It holds
                # credentials, so it stays, and the import goes next to the
                # other imported changes.
                if (( DRY_RUN )); then
                    echo "    ~/${rel} (filled in already — would keep it, and put" \
                         "the import in the backup folder)"
                    continue
                fi
                as_user mkdir -p "$(dirname "${bdir}/${rel}")"
                write_as_user "${bdir}/${rel}" 600 < "$f"
                echo "    ~/${rel} (filled in already — kept. The import is in" \
                     "${bdir}/${rel})"
            elif (( DRY_RUN )); then
                echo "    ~/${rel} (would install)"
            else
                as_user mkdir -p "$(dirname "$dest")"
                write_as_user "$dest" 600 < "$f"
                echo "    ~/${rel} (installed)"
            fi
        done < <(find "${dir}/install" -type f | sort)
    fi

    if [[ -d "${dir}/backup" ]]; then
        echo "==> Putting the local changes from ${dir}/backup in ${bdir}"
        while IFS= read -r f; do
            rel="${f#"${dir}/backup/"}"
            count=$((count + 1))
            if (( DRY_RUN )); then
                echo "    ~/${rel} (would be put in the backup folder)"
                continue
            fi
            as_user mkdir -p "$(dirname "${bdir}/${rel}")"
            write_as_user "${bdir}/${rel}" 644 < "$f"
            [[ "$rel" == *.base ]] || echo "    diff ${bdir}/${rel} ${USER_HOME}/${rel}"
        done < <(find "${dir}/backup" -type f | sort)
        (( DRY_RUN )) || echo "    Each <file>.base is the version your changes were made to."
    fi

    (( count )) || echo "    (nothing in ${dir})"
}

if [[ -n "$EXPORT_DIR" ]]; then
    export_dotfiles "$EXPORT_DIR"
    exit 0
fi
if [[ -n "$IMPORT_DIR" ]]; then
    import_dotfiles "$IMPORT_DIR"
    exit 0
fi

# ---------------------------------------------------------------------------
# The repo's git settings moved from ~/.gitconfig to ~/.config/git/config. On
# the first run after that, ~/.gitconfig still holds the old repo settings,
# which would override the new file. Back it up and start it empty;
# `gh auth setup-git` puts its settings back at the next login.
# ---------------------------------------------------------------------------
if as_user test -f "${USER_HOME}/.gitconfig" \
      && [[ -f "${SRC_DIR}/.config/git/config" && ! -f "${STATE_DIR}/.config/git/config" ]]; then
    echo "==> Moving the git settings to ~/.config/git/config"
    backup_file ".gitconfig"
    if (( DRY_RUN )); then
        echo "    ${USER_HOME}/.gitconfig (would be backed up and emptied)"
    else
        echo "    ${USER_HOME}/.gitconfig (backed up and emptied)"
    fi
fi

echo "==> Installing dotfiles for ${USER_NAME}"
while IFS= read -r src; do
    install_dotfile "$src" "${src#"${SRC_DIR}"/}"
done < <(find "$SRC_DIR" -type f ! -name "*.example" | sort)

# ---------------------------------------------------------------------------
# Example files hold credentials. Supply them once and never touch them again.
# ---------------------------------------------------------------------------
echo "==> Installing example configs for ${USER_NAME}"
while IFS= read -r src; do
    rel="${src#"${SRC_DIR}"/}"
    dest="${USER_HOME}/${rel%.example}"
    if as_user test -f "$dest"; then
        echo "    ${dest} (already exists, skipping)"
    elif (( DRY_RUN )); then
        echo "    ${dest} (would install from example)"
    else
        as_user mkdir -p "$(dirname "$dest")"
        write_as_user "$dest" 600 < "$src"
        echo "    ${dest} (from example — fill in your values)"
    fi
done < <(find "$SRC_DIR" -type f -name "*.example" | sort)

if (( ! DRY_RUN )); then
    # git config --global writes to ~/.config/git/config when ~/.gitconfig
    # does not exist. Make sure it exists, so gh writes there instead.
    as_user sh -c '[ -e "$1" ] || touch "$1"' _ "${USER_HOME}/.gitconfig"
    if ! as_user grep -q 'bashrc.local' "${USER_HOME}/.bashrc" 2>/dev/null; then
        as_user sh -c 'echo "source ~/.bashrc.local" >> "$1"' _ "${USER_HOME}/.bashrc"
    fi

    # Keep only the newest backup folders. Their names sort by date. A
    # folder that --import made is not counted and not removed: it can hold
    # the only copy of an imported credentials file.
    if as_user test -d "$BACKUP_ROOT"; then
        while IFS= read -r old; do
            as_user rm -rf -- "$old"
            echo "    ${old} (old backup removed)"
        done < <(as_user find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d ! -name '*-imported' | sort | head -n -"$BACKUP_KEEP")
    fi
fi

# ---------------------------------------------------------------------------
# Report what was backed up, and how to compare it.
# ---------------------------------------------------------------------------
if (( ${#BACKED_UP[@]} )); then
    echo
    if (( DRY_RUN )); then
        echo "==> These files would be backed up to ${BACKUP_DIR}:"
        for rel in "${BACKED_UP[@]}"; do
            echo "    ~/${rel}"
        done
    else
        echo "==> Local changes were backed up to ${BACKUP_DIR}"
        echo "    To compare with the new version:"
        for rel in "${BACKED_UP[@]}"; do
            new="${USER_HOME}/${rel}"
            # ~/.gitconfig starts empty. The repo's settings are elsewhere.
            [[ "$rel" == ".gitconfig" ]] && new="${USER_HOME}/.config/git/config"
            echo "    diff ${BACKUP_DIR}/${rel} ${new}"
        done
        if [[ -n "$(as_user find "$BACKUP_DIR" -name "*.base" -print -quit)" ]]; then
            echo "    Each <file>.base is the version your changes were made to."
        fi
    fi
fi

echo
echo "Done."
