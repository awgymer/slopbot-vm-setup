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
# The workspace is kept unless --purge-workspace is given. Its content is not
# changed, but every file in it goes to root, and the top directory to mode
# 700. A new account gets the lowest free UID, so files that kept the IDs of
# the removed account would belong to the next agent made. To make the
# account again and give it the files back:
#
#   sudo ./setup-ai-user.sh --adopt-workspace <username>
#
# --keep-dotfiles exports the local changes to the distributed dotfiles, and
# the files filled in from templates such as .bash_secrets, before the home
# goes. sync-ai-user.sh --export does the work. The export sits in
# <agents root>/state/<username>/dotfiles, which is root's, and
# setup-ai-user.sh imports it when it makes the account again. An export
# that setup-ai-user.sh did not import stays, also with --purge-workspace:
# it can hold the only copy of the credentials.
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
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: run as root" >&2
    exit 2
fi

# The paths are the ones setup-ai-user.sh used, from lib/agent-paths.sh. The
# root comes from /etc/environment, or from AGENTS_ROOT as an override.
# shellcheck source=lib/agent-paths.sh
source "${SCRIPT_DIR}/lib/agent-paths.sh"
resolve_agents_root
check_recorded_root
set_agent_paths "$USER_NAME"
check_workspace_not_link

# ---------------------------------------------------------------------------
# The state and the workspace, which is the last step
#
# A function, since a run for an account that is already gone ends here too.
# That completes an earlier run that stopped after it removed the account
# and before it locked the workspace.
# ---------------------------------------------------------------------------
finish_state_and_workspace() {
    local ws_uid ws_gid ws_owner

    # A new export that a run left unfinished holds nothing to keep. An
    # export that was not imported stays, also with --purge-workspace: it
    # can hold the only copy of the credentials.
    rm -rf "${DOTFILES_EXPORT}.new"
    if [[ -d "$DOTFILES_EXPORT" ]]; then
        echo "==> Keeping the dotfile changes in ${DOTFILES_EXPORT}"
        echo "    setup-ai-user.sh imports them when it makes ${USER_NAME} again."
        echo "    To drop them:  rm -rf ${DOTFILES_EXPORT}"
    fi
    rmdir --ignore-fail-on-non-empty "$USER_STATE" "$STATE_ROOT" 2>/dev/null || true

    [[ -d "$USER_WORKSPACE" ]] || return 0
    # The workspace of an account that is gone belongs to IDs that are free
    # now, or to root after an earlier run. When its owner and its group are
    # in use on this VM, it belongs to somebody else, for example after an
    # error in the name. The lock would take the owner of every file, which
    # cannot be put back, and the purge would take the files.
    read -r ws_uid ws_gid < <(stat -c '%u %g' "$USER_WORKSPACE")
    ws_owner="$(getent passwd "$ws_uid" | cut -d: -f1 || true)"
    if [[ "$ws_uid" != 0 && -n "$ws_owner" ]] && getent group "$ws_gid" >/dev/null; then
        echo "WARNING: ${USER_WORKSPACE} belongs to ${ws_owner}, a user on this VM," >&2
        echo "         not to ${USER_NAME}. It is left as it is. If it holds the files" >&2
        if (( PURGE )); then
            echo "         of ${USER_NAME}, delete it:" >&2
            echo "           rm -rf ${USER_WORKSPACE}" >&2
        else
            echo "         of ${USER_NAME}, lock it:" >&2
            echo "           chown -R root:root ${USER_WORKSPACE} && chmod 700 ${USER_WORKSPACE}" >&2
        fi
        return 0
    fi
    if (( PURGE )); then
        echo "==> Deleting the workspace ${USER_WORKSPACE}"
        rm -rf "$USER_WORKSPACE"
    else
        echo "==> Keeping the workspace ${USER_WORKSPACE}"
        # The account is gone, so its IDs are free for the next account.
        lock_dir "$USER_WORKSPACE"
        echo "    Its files now belong to root, and only root can read them."
        echo "    To make ${USER_NAME} again with these files:"
        echo "      setup-ai-user.sh --adopt-workspace ${USER_NAME}"
        echo "    To delete it:  rm -rf ${USER_WORKSPACE}"
    fi
}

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
    USER_GROUP="$(id -gn "$USER_NAME")"
    USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
elif [[ ! -e "$NFT_FILE" && ! -e "$SUDOERS_FILE" && ! -e "$NETNS_CONF" && ! -d "$STATE_DIR" ]]; then
    echo "There is no user ${USER_NAME}, and nothing of one is left."
    if (( KEEP_DOTFILES )); then
        echo "WARNING: --keep-dotfiles: there is no home to export from" >&2
    fi
    finish_state_and_workspace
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
        # deluser refuses an account that still has a process.
        for _ in 1 2 3 4 5; do
            pgrep -u "$USER_NAME" >/dev/null || break
            sleep 1
        done
    fi
fi

# ---------------------------------------------------------------------------
# Dotfiles
#
# setup-ai-user.sh deletes an export once it is imported. An export that is
# still there was not imported, for example because a setup stopped on an
# error before the import. It can hold the only copy of the credentials of
# an earlier account, so it goes only when a new export takes its place. The
# new export is written next to it, and replaces it when it holds something.
# ---------------------------------------------------------------------------
if (( KEEP_DOTFILES )); then
    if (( USER_EXISTS )); then
        NEW_EXPORT="${DOTFILES_EXPORT}.new"
        install -d -m 700 -o root -g root "$STATE_ROOT" "$USER_STATE"
        rm -rf "$NEW_EXPORT"
        bash "${SCRIPT_DIR}/sync-ai-user.sh" --export "$NEW_EXPORT" "$USER_NAME"
        # The export leaves no directory when there is nothing to carry.
        if [[ -d "$NEW_EXPORT" ]]; then
            rm -rf "$DOTFILES_EXPORT"
            mv "$NEW_EXPORT" "$DOTFILES_EXPORT"
        elif [[ -d "$DOTFILES_EXPORT" ]]; then
            echo "    The earlier export in ${DOTFILES_EXPORT} was not imported. It stays."
        fi
    else
        echo "WARNING: --keep-dotfiles: there is no home to export from" >&2
    fi
fi

# ---------------------------------------------------------------------------
# The account, its home and its group
#
# The account goes before its entries in nftables and sudoers. Those files
# are the marks of an agent that setup-ai-user.sh made. If deluser fails,
# the marks and the hardening are still there, and the next run starts
# again. If a later step fails, the next run finds no account and removes
# what is left.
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
# Network namespace
# ---------------------------------------------------------------------------
echo "==> Removing the network namespace"
systemctl disable --now "agent-netns@${USER_NAME}" 2>/dev/null || true
if [[ -e "/run/netns/agent-${USER_NAME}" && -x /usr/local/sbin/agent-netns ]]; then
    /usr/local/sbin/agent-netns down "$USER_NAME" || true
fi
# The down step removes the resolv.conf of the namespace, but only when the
# namespace exists. A namespace that did not start can leave it.
rm -rf "/etc/netns/agent-${USER_NAME}"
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
# The list is rebuilt from the nftables files that remain, the same way
# setup-ai-user.sh builds it. The nftables file of this agent is gone by
# now, so the list no longer names it.
# ---------------------------------------------------------------------------
echo "==> Removing the private /tmp and /var/tmp"
rm -rf "/tmp/.inst/${USER_NAME}" "/var/tmp/.inst/${USER_NAME}"
write_namespace_conf

# ---------------------------------------------------------------------------
# Dotfile sync state
# ---------------------------------------------------------------------------
rm -rf "$STATE_DIR"

finish_state_and_workspace

echo
echo "==> Done. A login of ubuntu that is open still lists the group"
echo "    ${USER_NAME} until the next login."
