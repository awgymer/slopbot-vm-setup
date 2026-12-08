# shellcheck shell=bash
# shellcheck disable=SC2034  # the variables are for the scripts that source this file
#
# The paths that the agent scripts share, in one place, so that
# setup-ai-user.sh, remove-ai-user.sh and sync-ai-user.sh agree on where
# everything is. Each sources this file, then:
#
#   resolve_agents_root          sets AGENTS_ROOT, WORKSPACE_ROOT, HOME_ROOT,
#                                STATE_ROOT
#   set_agent_paths <username>   sets the paths of one agent
#
# setup-ai-user.sh and remove-ai-user.sh also call check_root_mounted,
# check_recorded_root, check_no_links and check_not_protected, since they
# act on the accounts and the workspaces. classify_dir is the one place that reads the state of a
# workspace or a home from its owner, group and mode. lock_orphans, the
# removal, the scan of the workspace root and the adoption act on its answer.
#
# agent-netns.sh is installed to /usr/local/sbin and runs at boot with no
# repo present, so it keeps its own copy of NETNS_CONF_DIR.

# Fixed locations.
NFT_DIR="/etc/nftables.d"
NFT_BASE="${NFT_DIR}/80-agentfilter.nft"
# One file per agent, and the record of which agents exist.
NFT_USER_PREFIX="${NFT_DIR}/90-agent-user-"
SUDOERS_USER_PREFIX="/etc/sudoers.d/90-agent-user-"
NETNS_CONF_DIR="/etc/slopbot/netns"
NETNS_DEFAULTS="/etc/default/agent-netns"
DOTFILE_STATE_ROOT="/var/lib/slopbot/dotfiles"
NAMESPACE_CONF="/etc/security/namespace.d/agent-users.conf"

# ---------------------------------------------------------------------------
# The root of everything that belongs to the agents: the homes, the
# workspaces and the state. One volume mounted there holds them all, while
# the admin home stays on the boot disk. Taken, in order, from:
#   1. AGENTS_ROOT in the environment:
#        sudo AGENTS_ROOT=/data ./setup-ai-user.sh claude
#   2. WORKSPACE_ROOT in /etc/environment, which setup-ai-user.sh writes on
#      every run. Its parent is the root, so a later run needs no override.
#   3. /agents
# ---------------------------------------------------------------------------
resolve_agents_root() {
    local from_env
    # check_recorded_root gives other advice for a root that was given.
    AGENTS_ROOT_GIVEN=0
    [[ -n "${AGENTS_ROOT:-}" ]] && AGENTS_ROOT_GIVEN=1
    if [[ -z "${AGENTS_ROOT:-}" ]]; then
        from_env="$(recorded_workspace_root)"
        if [[ "$from_env" == /*/workspace ]]; then
            AGENTS_ROOT="${from_env%/workspace}"
        fi
    fi
    AGENTS_ROOT="${AGENTS_ROOT:-/agents}"
    # Make the path canonical before the check, so that // or /data/.. is
    # seen as /. The -s option keeps a symbolic link as it is:
    # setup-ai-user.sh refuses a root that is one.
    if [[ "$AGENTS_ROOT" == /* ]]; then
        AGENTS_ROOT="$(realpath -ms -- "$AGENTS_ROOT")"
    fi
    if [[ "$AGENTS_ROOT" != /?* ]]; then
        echo "ERROR: AGENTS_ROOT must be an absolute path below /" >&2
        exit 2
    fi
    WORKSPACE_ROOT="${AGENTS_ROOT}/workspace"
    HOME_ROOT="${AGENTS_ROOT}/home"
    STATE_ROOT="${AGENTS_ROOT}/state"
}

# ---------------------------------------------------------------------------
# Stop when /etc/fstab has a mount point at the agents root, at a directory
# above it, or at a directory below it, such as <root>/workspace, and
# nothing is mounted there. A volume that did not attach at boot, with the
# nofail option, leaves an empty directory on the boot disk.
# setup-ai-user.sh would make the homes and the workspaces there, and the
# volume would hide them when it is mounted. remove-ai-user.sh would not
# find the workspace, and would not lock it. A mount that a systemd unit
# makes, with no line in /etc/fstab, is not examined. findmnt shows a space
# in a path as \x20, and printf %b turns it back. findmnt shows the path as
# fstab has it, so realpath removes a slash at the end. Lines such as swap
# have no absolute path, and do not count. resolve_agents_root must have
# run.
# ---------------------------------------------------------------------------
check_root_mounted() {
    local target
    while IFS= read -r target; do
        target="$(printf '%b' "$target")"
        [[ "$target" == /* ]] || continue
        target="$(realpath -ms -- "$target")"
        [[ "$target" == / ]] && continue
        [[ "$AGENTS_ROOT" == "$target" || "$AGENTS_ROOT" == "$target"/* \
              || "$target" == "$AGENTS_ROOT"/* ]] || continue
        mountpoint -q -- "$target" && continue
        echo "ERROR: /etc/fstab mounts a filesystem at ${target}, but nothing is mounted" >&2
        echo "       there. That filesystem holds the agents root ${AGENTS_ROOT}," >&2
        echo "       or a part of it. Mount it, then run this script again:" >&2
        echo "         mount ${target}" >&2
        echo "       If the volume is gone for good, remove its line from /etc/fstab." >&2
        exit 1
    done < <(findmnt --fstab -rn -o TARGET 2>/dev/null || true)
}

# ---------------------------------------------------------------------------
# The workspace root that /etc/environment records, or nothing. pam_env
# accepts a value in quotes, and a person can add a slash at the end. So the
# quotes go, and the path is made canonical. resolve_agents_root and
# check_recorded_root then compare the same value.
# ---------------------------------------------------------------------------
recorded_workspace_root() {
    local value
    value="$(sed -n 's/^WORKSPACE_ROOT=//p' /etc/environment 2>/dev/null | tail -1)"
    # One pair of quotes, double or single, around the full value.
    if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
    fi
    if [[ "$value" == /* ]]; then
        value="$(realpath -ms -- "$value")"
    fi
    echo "$value"
}

# ---------------------------------------------------------------------------
# Stop when /etc/environment records a workspace root other than the one in
# use. That is a VM from before the agents root, with WORKSPACE_ROOT=/workspace,
# or an override that does not agree with an earlier run. To go on would give
# each agent a new, empty workspace and leave its files where they were.
# resolve_agents_root must have run.
# ---------------------------------------------------------------------------
check_recorded_root() {
    local recorded
    recorded="$(recorded_workspace_root)"
    if [[ -z "$recorded" || "$recorded" == "$WORKSPACE_ROOT" ]]; then
        return
    fi
    echo "ERROR: /etc/environment has WORKSPACE_ROOT=${recorded}, but the workspaces" >&2
    echo "       go in ${WORKSPACE_ROOT}. The agents of this VM use ${recorded}." >&2
    # A root that was given, against a record that the scripts can read back:
    # the usual cause is a wrong value, and the cure is to leave it out.
    if (( AGENTS_ROOT_GIVEN )) && [[ "$recorded" == /*/workspace ]]; then
        echo "       AGENTS_ROOT=${AGENTS_ROOT} was given. To use the recorded root, run" >&2
        echo "       this script again without AGENTS_ROOT." >&2
        echo "       To move the workspaces to ${WORKSPACE_ROOT} instead, stop the" >&2
        echo "       agents, then for each agent:" >&2
    else
        echo "       To move them, stop the agents, then for each agent:" >&2
    fi
    echo "         mkdir -p ${WORKSPACE_ROOT}" >&2
    echo "         mv ${recorded}/<username> ${WORKSPACE_ROOT}/<username>" >&2
    # The new root goes on record at once. A record that is only deleted
    # lets a run without AGENTS_ROOT take the default root, and give each
    # agent an empty workspace there. One sed command deletes the old line
    # and adds the new one, so that sudo in front of it is enough, and a
    # failure cannot leave the file with no record. The a command takes its
    # text as it is, also & and |. %q quotes the path for the shell.
    echo "       Then replace the record, and run this script again:" >&2
    echo "         sed -i -e '\$a WORKSPACE_ROOT='$(printf '%q' "$WORKSPACE_ROOT")" \
         "-e '/^WORKSPACE_ROOT=/d' /etc/environment" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Stop when the agents root, the home root, the workspace root or the
# workspace of the agent is a symbolic link. find does not go through a link
# that is its start point, and stat examines the link, not the directory. So
# lock_orphans, the scan of the workspace root, the adoption, the lock and
# the purge would not see the files. set_agent_paths must have run.
# ---------------------------------------------------------------------------
check_no_links() {
    local path target
    for path in "$AGENTS_ROOT" "$HOME_ROOT" "$WORKSPACE_ROOT" "$USER_WORKSPACE"; do
        [[ -L "$path" ]] || continue
        target="$(realpath -m -- "$path")"
        echo "ERROR: ${path} is a symbolic link to ${target}." >&2
        if [[ ! -d "$target" ]]; then
            # The usual cause is a disk that is not mounted. After an rm, the
            # scripts would make a new, empty directory, and the files on
            # that disk would stay out of reach of the lock.
            echo "       ${target} does not exist. If it is on a disk that is not" >&2
            echo "       mounted, mount the disk, then run this script again." >&2
            echo "       Remove the link only if the directory is gone for good." >&2
            exit 1
        fi
        echo "       It must be a directory. Put the directory in the place of the" >&2
        echo "       link, then run this script again:" >&2
        if [[ "$(stat -c '%d' -- "$target")" == "$(stat -c '%d' -- "$(dirname -- "$path")")" ]]; then
            # The same filesystem: mv only renames the directory.
            echo "         rm ${path}" >&2
            echo "         mv ${target} ${path}" >&2
        else
            # Another filesystem, often the reason for the link: mv would
            # copy every file. A bind mount copies nothing.
            echo "         rm ${path}" >&2
            echo "         mkdir ${path}" >&2
            echo "         mount --bind ${target} ${path}" >&2
            echo "       Add the bind mount to /etc/fstab as well, so that it is there" >&2
            echo "       after a reboot." >&2
        fi
        # With a root on record, another root stops check_recorded_root, so
        # this advice is only for a VM that has no agents yet.
        if [[ "$path" == "$AGENTS_ROOT" && -z "$(recorded_workspace_root)" ]]; then
            echo "       Or give the directory as the root: AGENTS_ROOT=${target}" >&2
        fi
        exit 1
    done
}

# ---------------------------------------------------------------------------
# Stop for a name that an agent cannot have: root, ubuntu, the user who ran
# sudo, or an account outside the range 1000 to 59999, in which adduser
# makes a normal account, such as a system account or nobody.
# setup-ai-user.sh would take the groups of the account, such as sudo, and
# remove-ai-user.sh would delete it. The scripts give ubuntu the workspace
# root and every agent group, so the name ubuntu is refused also when there
# is no such account.
#   check_not_protected <username>
# ---------------------------------------------------------------------------
check_not_protected() {
    local uid refuse=0
    if [[ "$1" == root || "$1" == ubuntu || "$1" == "${SUDO_USER:-}" ]]; then
        refuse=1
    fi
    if id "$1" &>/dev/null; then
        uid="$(id -u "$1")"
        if (( uid < 1000 || uid > 59999 )); then
            refuse=1
        fi
    fi
    if (( refuse )); then
        echo "ERROR: ${1} is root, ubuntu, the user who ran sudo, or a system" >&2
        echo "       account. It cannot be an agent. Nothing done." >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# What a workspace or a home is, from its owner, group and mode. This is the
# one place that reads that state. The callers decide what to do with it.
#   classify_dir <dir>
# The name of the directory is the name of the agent that it is for. Sets
# DIR_CLASS to one of:
#   locked   Root owns it, and group and others have no access. lock_dir
#            made it so, or the adoption closed it.
#   root     Root owns it, and it is open to group or others. A person made
#            it. It is not locked, and not deleted.
#   own      The account with the name of the directory owns it.
#   orphan   Its owner is no one on this VM. The next account made can get
#            that UID, and with it the files.
#   agent    Its owner is an agent of another name.
#   user     Its owner is a user of another name that is not an agent.
# Also sets:
#   DIR_UID, DIR_GID    The numeric IDs.
#   DIR_OWNER           The name of the owner, or the UID when there is none.
#   DIR_GROUP_FREE      1 when the group is no group on this VM. The next
#                       account made can get that GID, and reach the files.
#   DIR_OWNER_HOME      1 when the directory is the home of its owner in the
#                       passwd database.
# ---------------------------------------------------------------------------
classify_dir() {
    local name mode home
    name="${1##*/}"
    read -r DIR_UID DIR_GID mode < <(stat -c '%u %g %a' -- "$1")
    DIR_OWNER="$DIR_UID"
    DIR_GROUP_FREE=0
    DIR_OWNER_HOME=0
    getent group "$DIR_GID" >/dev/null || DIR_GROUP_FREE=1
    if [[ "$DIR_UID" == 0 ]]; then
        DIR_OWNER=root
        # The last two octal digits are group and others.
        if (( (8#$mode & 8#077) == 0 )); then
            DIR_CLASS=locked
        else
            DIR_CLASS=root
        fi
        return 0
    fi
    # id takes a number as a UID, so only a real user name is looked up.
    if [[ "$name" =~ ^[a-z_][a-z0-9_-]*$ ]] && id "$name" &>/dev/null \
          && [[ "$DIR_UID" == "$(id -u "$name")" ]]; then
        DIR_OWNER="$name"
        DIR_CLASS=own
        return 0
    fi
    DIR_OWNER="$(getent passwd "$DIR_UID" | cut -d: -f1 || true)"
    if [[ -z "$DIR_OWNER" ]]; then
        DIR_OWNER="$DIR_UID"
        DIR_CLASS=orphan
        return 0
    fi
    home="$(getent passwd "$DIR_OWNER" | cut -d: -f6 || true)"
    if [[ -n "$home" && "$home" -ef "$1" ]]; then
        DIR_OWNER_HOME=1
    fi
    if [[ -e "${NFT_USER_PREFIX}${DIR_OWNER}.nft" ]]; then
        DIR_CLASS=agent
    else
        DIR_CLASS=user
    fi
}

# ---------------------------------------------------------------------------
# Close a directory: root:root, and no access for group or others. Then
# nobody but root can enter it or change its entries. classify_dir reads
# the result as locked. go= also clears the sticky bit, and g-s is explicit,
# since chmod keeps the setgid bit of a directory otherwise.
#   close_dir <dir>
# ---------------------------------------------------------------------------
close_dir() {
    chown root:root "$1"
    chmod u=rwx,go=,g-s "$1"
}

# ---------------------------------------------------------------------------
# Lock a workspace or a home: everything in it goes to root, and the top
# directory is closed. A new account gets the lowest free UID, so files that
# keep the IDs of an account that is gone would belong to the next agent
# made. setup-ai-user.sh --adopt-workspace gives the files of a workspace to
# the new account of the name. A home is not adopted: it stays root's until
# a person deletes it.
#   lock_dir <dir>
# ---------------------------------------------------------------------------
lock_dir() {
    # The top directory first, so that the directory is closed while the
    # pass over its files runs, and stays closed if the pass is interrupted.
    # -h changes a link itself, not what it points to, as in the adoption
    # pass of setup-ai-user.sh.
    close_dir "$1"
    chown -R -h root:root "$1"
}

# ---------------------------------------------------------------------------
# Lock each directory in a root of workspaces or homes that a new account
# could get by its numeric IDs. setup-ai-user.sh calls this before it makes
# an account. By the class that classify_dir gives:
#
#   orphan   A lock.
#   agent,   In a home root, a lock, unless the directory is the home of its
#   user     owner in the passwd database. A home holds the credentials of an
#            account, and its owner can read them. The owner has the UID of
#            the old account only by chance.
#            In a workspace root, no lock: no new account can get the owner,
#            since that ID is in use, and the directory can be one that a
#            person made for that user. A workspace that an agent owns gets
#            a warning, since the agent can read it.
#   own,     Nothing.
#   root,
#   locked
#
# A directory that is not locked, and whose group is no group on this VM,
# goes to the group root. Its files keep their owners: the lock would take
# them, and they cannot be put back.
#   lock_orphans <root> workspace|home [<name to skip>]
# ---------------------------------------------------------------------------
lock_orphans() {
    local entry name
    [[ -d "$1" ]] || return 0
    while IFS= read -r entry; do
        name="${entry##*/}"
        [[ "$name" == "lost+found" || "$name" == "${3:-}" ]] && continue
        classify_dir "$entry"
        case "$DIR_CLASS" in
            orphan)
                echo "    Locking ${entry}: its owner ${DIR_OWNER} is no user on this VM"
                lock_dir "$entry"
                continue
                ;;
            agent|user)
                if [[ "$2" == home ]] && (( ! DIR_OWNER_HOME )); then
                    echo "    Locking ${entry}: it belongs to ${DIR_OWNER}, not to a user" \
                         "${name}, and ${DIR_OWNER} can read the credentials in it"
                    lock_dir "$entry"
                    continue
                fi
                if [[ "$2" == workspace && "$DIR_CLASS" == agent ]]; then
                    echo "WARNING: ${entry} belongs to the agent ${DIR_OWNER}, not to a user ${name}." >&2
                    echo "         ${DIR_OWNER} can read it. It is left as it is. If it holds the" >&2
                    echo "         files of another agent, lock it:" >&2
                    echo "           chown -R root:root ${entry} && chmod 700 ${entry}" >&2
                fi
                ;;
        esac
        group_rule "$entry"
    done < <(find "$1" -mindepth 1 -maxdepth 1 -type d)
}

# ---------------------------------------------------------------------------
# The group rule, for a directory that is not locked. When its group is no
# group on this VM, the next account made can get that GID, and reach the
# files through the group. The files go to the group root, and keep their
# owners. classify_dir must have run on the directory.
#   group_rule <dir>
# ---------------------------------------------------------------------------
group_rule() {
    (( DIR_GROUP_FREE )) || return 0
    echo "    Giving ${1} to the group root: its group ${DIR_GID} is no group" \
         "on this VM. Its owner ${DIR_OWNER} stays"
    chgrp -R -h root "$1"
}

# ---------------------------------------------------------------------------
# The paths of one agent. resolve_agents_root must have run.
# ---------------------------------------------------------------------------
set_agent_paths() {
    local user="$1"
    USER_WORKSPACE="${WORKSPACE_ROOT}/${user}"
    USER_STATE="${STATE_ROOT}/${user}"
    DOTFILES_EXPORT="${USER_STATE}/dotfiles"
    NFT_FILE="${NFT_USER_PREFIX}${user}.nft"
    SUDOERS_FILE="${SUDOERS_USER_PREFIX}${user}"
    NETNS_CONF="${NETNS_CONF_DIR}/${user}"
    STATE_DIR="${DOTFILE_STATE_ROOT}/${user}"
}

# ---------------------------------------------------------------------------
# The agents that exist, one per line, from their nftables files.
# ---------------------------------------------------------------------------
list_agents() {
    local f name prefix="${NFT_USER_PREFIX##*/}"
    for f in "${NFT_USER_PREFIX}"*.nft; do
        [[ -e "$f" ]] || continue
        name="${f##*/}"
        name="${name#"$prefix"}"
        echo "${name%.nft}"
    done
}

# ---------------------------------------------------------------------------
# The pam_namespace list: every agent that exists gets its own /tmp and
# /var/tmp. With no agent left the file goes, since a list that names no
# one has no meaning. The module stays in common-session and does nothing
# without a list.
# ---------------------------------------------------------------------------
write_namespace_conf() {
    local agents
    agents="$(list_agents | paste -sd,)"
    if [[ -z "$agents" ]]; then
        rm -f "$NAMESPACE_CONF"
        return
    fi
    mkdir -p "$(dirname "$NAMESPACE_CONF")"
    cat > "$NAMESPACE_CONF" <<CONF
# Written by the agent scripts. Each listed agent gets its own instance of
# the directory, at <instance_prefix><username>.
# polydir    instance_prefix    method    users (~ means only these)
/tmp         /tmp/.inst/        user      ~${agents}
/var/tmp     /var/tmp/.inst/    user      ~${agents}
CONF
}
