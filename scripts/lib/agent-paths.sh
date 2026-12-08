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
# setup-ai-user.sh and remove-ai-user.sh also call check_recorded_root and
# check_workspace_not_link, since they act on the workspaces, and use
# lock_dir and lock_orphans.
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
    echo "       Then remove the old record, and run this script again:" >&2
    echo "         sed -i '/^WORKSPACE_ROOT=/d' /etc/environment" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Lock a workspace or a home that has no account: everything in it goes to
# root, and the top directory to mode 700. A new account gets the lowest
# free UID, so files that keep the IDs of an account that is gone would
# belong to the next agent made. setup-ai-user.sh --adopt-workspace gives
# the files of a workspace to the new account of the name. A home is not
# adopted: it stays root's until a person deletes it.
#   lock_dir <dir>
# ---------------------------------------------------------------------------
lock_dir() {
    # The top directory first, so that the directory is closed while the
    # pass over its files runs, and stays closed if the pass is interrupted.
    # g-s is explicit: chmod keeps the setgid bit of a directory otherwise.
    # -h changes a link itself, not what it points to, as in the adoption
    # pass of setup-ai-user.sh.
    chown root:root "$1"
    chmod u=rwx,go=,g-s "$1"
    chown -R -h root:root "$1"
}

# ---------------------------------------------------------------------------
# Lock each directory in a root of workspaces or homes that a new account
# could get by its numeric IDs. A directory is left alone when root owns it,
# or when the account of its name owns it. Of the others, one is locked when
# its owner is no one on this VM.
#
# When the owner is a user on this VM, the lock would take the owners of all
# the files, and they cannot be put back. Such a directory can be one that
# the admin user made. Only its group is a risk: when the group is no one on
# this VM, the files go to the group root, and keep their owners.
#
# A directory that an agent of another name owns depends on the kind of root:
#
#   workspace   A warning and no lock. No new account can get its owner,
#               since that ID is in use, and the directory can be one that a
#               person made for that agent. The agent can read it, so the
#               warning shows how to lock it by hand.
#   home        A lock. A home holds the credentials of its account, and the
#               agent that owns it can read them. The home that the passwd
#               database gives for that agent is its own, and is left.
#   lock_orphans <root> workspace|home [<name to skip>]
# ---------------------------------------------------------------------------
lock_orphans() {
    local entry name uid gid owner
    [[ -d "$1" ]] || return 0
    while IFS= read -r entry; do
        name="${entry##*/}"
        [[ "$name" == "lost+found" || "$name" == "${3:-}" ]] && continue
        read -r uid gid < <(stat -c '%u %g' "$entry")
        [[ "$uid" == 0 ]] && continue
        # id takes a number as a UID, so only a real user name is looked up.
        if [[ "$name" =~ ^[a-z_][a-z0-9_-]*$ ]] && id "$name" &>/dev/null \
              && [[ "$uid" == "$(id -u "$name")" ]]; then
            continue
        fi
        owner="$(getent passwd "$uid" | cut -d: -f1 || true)"
        if [[ -z "$owner" ]]; then
            echo "    Locking ${entry}: its owner ${uid} is no user on this VM"
            lock_dir "$entry"
            continue
        fi
        if [[ -e "${NFT_USER_PREFIX}${owner}.nft" ]]; then
            if [[ "$2" == home ]]; then
                if ! [[ "$(getent passwd "$owner" | cut -d: -f6)" -ef "$entry" ]]; then
                    echo "    Locking ${entry}: it belongs to the agent ${owner}, not to a" \
                         "user ${name}, and ${owner} can read the credentials in it"
                    lock_dir "$entry"
                    continue
                fi
            else
                echo "WARNING: ${entry} belongs to the agent ${owner}, not to a user ${name}." >&2
                echo "         ${owner} can read it. It is left as it is. If it holds the" >&2
                echo "         files of another agent, lock it:" >&2
                echo "           chown -R root:root ${entry} && chmod 700 ${entry}" >&2
            fi
        fi
        if ! getent group "$gid" >/dev/null; then
            echo "    Giving ${entry} to the group root: its group ${gid} is no group" \
                 "on this VM. Its owner ${owner} stays"
            chgrp -R -h root "$entry"
        fi
    done < <(find "$1" -mindepth 1 -maxdepth 1 -type d)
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
# Stop when the workspace of the agent is a symbolic link. stat and find
# examine the link and not the directory that it points to, so the adoption,
# the lock and the purge would miss the files. set_agent_paths must have run.
# ---------------------------------------------------------------------------
check_workspace_not_link() {
    local target
    [[ -L "$USER_WORKSPACE" ]] || return 0
    target="$(realpath -m -- "$USER_WORKSPACE")"
    echo "ERROR: ${USER_WORKSPACE} is a symbolic link to ${target}." >&2
    echo "       A workspace must be a directory. Put the directory in the place" >&2
    echo "       of the link, then run this script again:" >&2
    echo "         rm ${USER_WORKSPACE}" >&2
    if [[ -d "$target" ]]; then
        echo "         mv ${target} ${USER_WORKSPACE}" >&2
    fi
    exit 1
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
