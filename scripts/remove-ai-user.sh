#!/usr/bin/env bash
#
# Removes an agent user that setup-ai-user.sh made, and undoes its share of
# the hardening. Run as a sudo-capable user:
#
#   sudo ./remove-ai-user.sh <username>                      Keep the workspace
#   sudo ./remove-ai-user.sh --keep-dotfiles <username>      Keep the workspace and
#                                                            the dotfile changes
#   sudo ./remove-ai-user.sh --purge-workspace <username>    Delete the workspace too
#
# The account, its home, its network namespace, and its entries in nftables,
# sudoers, cron.deny, at.deny and the pam_namespace user list are removed.
# The dotfile sync state in /var/lib/slopbot goes with the home.
#
# The workspace is kept, with its files untouched, unless --purge-workspace is given.
# Its files stay owned by the numeric IDs of the removed account. To make the
# account again and give it the files back:
#
#   sudo ./setup-ai-user.sh --adopt-workspace <username>
#
# --keep-dotfiles exports the local changes to the distributed dotfiles, and
# the files filled in from templates such as .bash_secrets, before the home
# goes. sync-ai-user.sh --export does the work. The export sits in
# <agents root>/state/<username>/dotfiles, which is root's, and
# setup-ai-user.sh imports it when it makes the account again.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PURGE=0
KEEP_DOTFILES=0
USER_NAME=""
for arg in "$@"; do
    case "$arg" in
        --purge-workspace) PURGE=1 ;;
        --keep-dotfiles) KEEP_DOTFILES=1 ;;
        -*)
            echo "ERROR: unknown option '${arg}'" >&2
            exit 2
            ;;
        *)
            if [[ -n "$USER_NAME" ]]; then
                echo "ERROR: one user name only" >&2
                exit 2
            fi
            USER_NAME="$arg"
            ;;
    esac
done
if [[ -z "$USER_NAME" ]]; then
    echo "Usage: sudo $(basename "$0") [--keep-dotfiles] [--purge-workspace] <username>" >&2
    exit 2
fi
if [[ ! "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "ERROR: '${USER_NAME}' is not a valid user name" >&2
    exit 2
fi
if (( PURGE && KEEP_DOTFILES )); then
    echo "ERROR: --purge-workspace and --keep-dotfiles do not go together" >&2
    exit 2
fi
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: run as root" >&2
    exit 2
fi

# The workspace root is the one the VM uses, from /etc/environment. The
# AGENTS_ROOT override works as in setup-ai-user.sh.
if [[ -n "${AGENTS_ROOT:-}" ]]; then
    WORKSPACE_ROOT="${AGENTS_ROOT%/}/workspace"
else
    WORKSPACE_ROOT="$(sed -n 's/^WORKSPACE_ROOT=//p' /etc/environment 2>/dev/null | tail -1)"
    WORKSPACE_ROOT="${WORKSPACE_ROOT:-/agents/workspace}"
fi
USER_WORKSPACE="${WORKSPACE_ROOT}/${USER_NAME}"
STATE_ROOT="$(dirname "$WORKSPACE_ROOT")/state"
USER_STATE="${STATE_ROOT}/${USER_NAME}"
DOTFILES_EXPORT="${USER_STATE}/dotfiles"

NFT_FILE="/etc/nftables.d/90-agent-user-${USER_NAME}.nft"
SUDOERS_FILE="/etc/sudoers.d/90-agent-user-${USER_NAME}"
NETNS_CONF="/etc/slopbot/netns/${USER_NAME}"
STATE_DIR="/var/lib/slopbot/dotfiles/${USER_NAME}"

# Only an account that setup-ai-user.sh made is removed. The nftables file
# is the record of which agents exist, and the sudoers file is the other
# mark it leaves. An account with neither is somebody else's.
USER_EXISTS=0
if id "$USER_NAME" &>/dev/null; then
    USER_EXISTS=1
    if [[ ! -e "$NFT_FILE" && ! -e "$SUDOERS_FILE" ]]; then
        echo "ERROR: ${USER_NAME} was not set up by setup-ai-user.sh. Nothing done." >&2
        exit 1
    fi
    if [[ "$(id -u "$USER_NAME")" -eq 0 || "$USER_NAME" == "${SUDO_USER:-}" ]]; then
        echo "ERROR: refusing to remove ${USER_NAME}" >&2
        exit 1
    fi
    USER_UID="$(id -u "$USER_NAME")"
    USER_GID="$(id -g "$USER_NAME")"
    USER_GROUP="$(id -gn "$USER_NAME")"
    USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
elif [[ ! -e "$NFT_FILE" && ! -e "$SUDOERS_FILE" && ! -e "$NETNS_CONF" && ! -d "$STATE_DIR" ]]; then
    echo "There is no user ${USER_NAME}, and nothing of one is left."
    [[ -d "$USER_WORKSPACE" ]] && echo "The workspace ${USER_WORKSPACE} is still there."
    exit 0
else
    echo "There is no user ${USER_NAME}. Removing what is left of one."
    USER_UID="$(sed -n 's/.*{ *\([0-9]*\) *}.*/\1/p' "$NFT_FILE" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# Stop everything that runs as the agent
# ---------------------------------------------------------------------------
if (( USER_EXISTS )); then
    echo "==> Stopping the processes of ${USER_NAME}"
    loginctl terminate-user "$USER_NAME" 2>/dev/null || true
    loginctl disable-linger "$USER_NAME" 2>/dev/null || true
    if pgrep -u "$USER_NAME" >/dev/null; then
        pkill -u "$USER_NAME" || true
        for _ in 1 2 3 4 5; do
            pgrep -u "$USER_NAME" >/dev/null || break
            sleep 1
        done
        pkill -KILL -u "$USER_NAME" 2>/dev/null || true
    fi
fi

# ---------------------------------------------------------------------------
# Dotfiles
#
# An export from an earlier removal goes, whether or not a new one is made,
# so that what setup-ai-user.sh imports is from this account and no other.
# ---------------------------------------------------------------------------
rm -rf "$DOTFILES_EXPORT"
if (( KEEP_DOTFILES )); then
    if (( USER_EXISTS )); then
        install -d -m 700 -o root -g root "$STATE_ROOT" "$USER_STATE"
        bash "${SCRIPT_DIR}/sync-ai-user.sh" --export "$DOTFILES_EXPORT" "$USER_NAME"
    else
        echo "WARNING: --keep-dotfiles: there is no home to export from" >&2
    fi
fi

# ---------------------------------------------------------------------------
# Network namespace
# ---------------------------------------------------------------------------
echo "==> Removing the network namespace"
systemctl disable --now "agent-netns@${USER_NAME}" 2>/dev/null || true
if [[ -e "/run/netns/agent-${USER_NAME}" && -x /usr/local/sbin/agent-netns ]]; then
    /usr/local/sbin/agent-netns down "$USER_NAME" || true
fi
rm -f "$NETNS_CONF"

# ---------------------------------------------------------------------------
# nftables: the UID file, and the element in the live set
# ---------------------------------------------------------------------------
echo "==> Removing the nftables entry"
rm -f "$NFT_FILE"
if [[ -n "${USER_UID:-}" ]]; then
    nft delete element inet agentfilter agent_uids "{ ${USER_UID} }" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# sudoers, cron and at
# ---------------------------------------------------------------------------
echo "==> Removing the sudoers, cron and at entries"
rm -f "$SUDOERS_FILE"
for f in /etc/cron.deny /etc/at.deny; do
    [[ -f "$f" ]] && sed -i "/^${USER_NAME}\$/d" "$f"
done

# ---------------------------------------------------------------------------
# Private /tmp: the instances, and the user list
#
# The list is rebuilt from the nftables files that remain, as setup-ai-user.sh
# builds it. With no agent left the file goes, since a list that names no one
# has no meaning. The pam_namespace module stays in common-session and does
# nothing without a list.
# ---------------------------------------------------------------------------
echo "==> Removing the private /tmp and /var/tmp"
rm -rf "/tmp/.inst/${USER_NAME}" "/var/tmp/.inst/${USER_NAME}"
AGENTS="$(for f in /etc/nftables.d/90-agent-user-*.nft; do
    [[ -e "$f" ]] && basename "$f" .nft | sed 's/^90-agent-user-//'
done | paste -sd,)"
if [[ -n "$AGENTS" ]]; then
    cat > /etc/security/namespace.d/agent-users.conf <<CONF
# Written by setup-ai-user.sh. Each listed agent gets its own instance of
# the directory, at <instance_prefix><username>.
# polydir    instance_prefix    method    users (~ means only these)
/tmp         /tmp/.inst/        user      ~${AGENTS}
/var/tmp     /var/tmp/.inst/    user      ~${AGENTS}
CONF
else
    rm -f /etc/security/namespace.d/agent-users.conf
fi

# ---------------------------------------------------------------------------
# Dotfile sync state
# ---------------------------------------------------------------------------
rm -rf "$STATE_DIR"

# ---------------------------------------------------------------------------
# The account, its home and its group
# ---------------------------------------------------------------------------
if (( USER_EXISTS )); then
    echo "==> Removing the user ${USER_NAME} and the home ${USER_HOME}"
    # deluser removes the private group with the user only when the group is
    # empty, so ubuntu and anyone else leave it first.
    if [[ "$USER_GROUP" == "$USER_NAME" ]]; then
        for member in $(getent group "$USER_GROUP" | cut -d: -f4 | tr ',' ' '); do
            gpasswd -d "$member" "$USER_GROUP" >/dev/null || true
        done
    fi
    deluser --remove-home "$USER_NAME"
    if getent group "$USER_NAME" >/dev/null; then
        delgroup "$USER_NAME" 2>/dev/null || true
    fi
fi

# ---------------------------------------------------------------------------
# Workspace
# ---------------------------------------------------------------------------
if (( PURGE )); then
    rm -rf "$USER_STATE"
elif [[ -d "$DOTFILES_EXPORT" ]]; then
    echo "==> Keeping the dotfile changes in ${DOTFILES_EXPORT}"
    echo "    setup-ai-user.sh imports them when it makes ${USER_NAME} again."
fi
rmdir --ignore-fail-on-non-empty "$USER_STATE" "$STATE_ROOT" 2>/dev/null || true

if [[ -d "$USER_WORKSPACE" ]]; then
    if (( PURGE )); then
        echo "==> Deleting the workspace ${USER_WORKSPACE}"
        rm -rf "$USER_WORKSPACE"
    else
        echo "==> Keeping the workspace ${USER_WORKSPACE}"
        echo "    Its files keep their owner${USER_UID:+, ${USER_UID}:${USER_GID:-?}}. Nothing was changed in it."
        echo "    To make ${USER_NAME} again with these files:"
        echo "      setup-ai-user.sh --adopt-workspace ${USER_NAME}"
        echo "    To delete it:  rm -rf ${USER_WORKSPACE}"
    fi
fi

echo
echo "==> Done. A login of ubuntu that is open still lists the group"
echo "    ${USER_NAME} until the next login."
