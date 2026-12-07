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
    if [[ -z "${AGENTS_ROOT:-}" ]]; then
        from_env="$(sed -n 's/^WORKSPACE_ROOT=//p' /etc/environment 2>/dev/null | tail -1)"
        if [[ "$from_env" == /*/workspace ]]; then
            AGENTS_ROOT="${from_env%/workspace}"
        fi
    fi
    AGENTS_ROOT="${AGENTS_ROOT:-/agents}"
    if [[ "$AGENTS_ROOT" != /?* ]]; then
        echo "ERROR: AGENTS_ROOT must be an absolute path below /" >&2
        exit 2
    fi
    AGENTS_ROOT="${AGENTS_ROOT%/}"
    WORKSPACE_ROOT="${AGENTS_ROOT}/workspace"
    HOME_ROOT="${AGENTS_ROOT}/home"
    STATE_ROOT="${AGENTS_ROOT}/state"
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
