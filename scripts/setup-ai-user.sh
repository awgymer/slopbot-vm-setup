#!/usr/bin/env bash
#
# Sets up a locked-down, non-privileged user for running AI agents in a VM.
# Run as a sudo-capable user:  sudo ./setup-ai-user.sh <username>
#
#   --adopt-workspace   Take over a workspace that is not this account's, such
#                       as one from another VM, or one that remove-ai-user.sh
#                       kept and gave to root. Every file in it is given to
#                       the new account. See remove-ai-user.sh for the other
#                       half.
#
# NOTE ON THREAT MODEL:
#   This script reduces blast radius *inside* the VM. It does NOT make the
#   account "unescapable" — that's a kernel/hypervisor property. Treat the VM
#   itself as the security boundary: keep it patched, treat it as disposable,
#   and assume the agent could become root inside it.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_ARGS=("$@")
ADOPT_WORKSPACE=0
USER_NAME=""
for arg in "$@"; do
    case "$arg" in
        --adopt-workspace) ADOPT_WORKSPACE=1 ;;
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
    echo "Usage: sudo $(basename "$0") [--adopt-workspace] <username>" >&2
    exit 2
fi
if [[ ! "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "ERROR: '${USER_NAME}' is not a valid user name" >&2
    exit 2
fi

# Everything that belongs to the agents sits under AGENTS_ROOT, so that one
# volume mounted there holds the homes and the workspaces, and the ubuntu
# home stays on the boot disk. The first run takes the default, /agents, or
# an override, and writes WORKSPACE_ROOT to /etc/environment. Later runs
# read the root back from there. See lib/agent-paths.sh.
#   sudo AGENTS_ROOT=/data ./setup-ai-user.sh claude
# shellcheck source=lib/agent-paths.sh
source "${SCRIPT_DIR}/lib/agent-paths.sh"
resolve_agents_root
check_root_mounted
check_recorded_root
set_agent_paths "$USER_NAME"
check_no_links
check_not_protected "$USER_NAME"

# An account that exists, that this script did not make, and that is in an
# admin group, is the account of a person. The hardening would take its
# admin groups. An agent that this script made has no admin group, since
# the hardening removes them.
if id "$USER_NAME" &>/dev/null && [[ ! -e "$NFT_FILE" && ! -e "$SUDOERS_FILE" ]]; then
    for grp in $(id -nG "$USER_NAME"); do
        if [[ "$grp" == sudo || "$grp" == admin || "$grp" == wheel ]]; then
            echo "ERROR: ${USER_NAME} is in the group ${grp}, and this script did not make" >&2
            echo "       it. It is the account of a person, not an agent. Nothing done." >&2
            exit 1
        fi
    done
fi

# The command that runs this script again, for the messages that ask for
# another run. A root that was given goes in the command: the script records
# the root only after it makes the account, and a run without it takes the
# default. sudo does not keep AGENTS_ROOT from the environment.
#   rerun_command <argument>...
rerun_command() {
    if (( AGENTS_ROOT_GIVEN )); then
        echo "sudo AGENTS_ROOT=${AGENTS_ROOT} $0 $*"
    else
        echo "$(basename "$0") $*"
    fi
}

# An export of remove-ai-user.sh --keep-dotfiles is imported near the end of
# this script, and deleted then. When the script stops on an error before
# that, say that the export is still there, so that nobody deletes it or
# thinks that it is in the home. An error that shows the command for the
# next run puts it in NEXT_COMMAND, so that the warning shows the same one.
NEXT_COMMAND=""
warn_export_not_imported() {
    local status=$?
    if (( status != 0 )) && [[ -d "$DOTFILES_EXPORT" ]]; then
        echo >&2
        echo "WARNING: this script stopped before it imported the dotfile changes in" >&2
        echo "         ${DOTFILES_EXPORT}." >&2
        echo "         They can hold the only copy of ~/.bash_secrets. Do not delete" >&2
        echo "         them. remove-ai-user.sh keeps them too. Correct the error, then" >&2
        echo "         run this script again. The next run imports them:" >&2
        echo "           ${NEXT_COMMAND:-$(rerun_command "${SCRIPT_ARGS[@]}")}" >&2
    fi
}
trap warn_export_not_imported EXIT

# The script makes a new root with root:root, mode 755. It does not change a
# directory that exists. One that is somebody else's, or is open to group or
# others, such as /tmp or a home, is a wrong value. So is one that others
# cannot enter, such as /root: the agents must pass through the root, and a
# change of its mode would open a directory that was closed for a reason.
# check_no_links has refused a root that is a symbolic link.
ROOT_IS_NEW=1
if [[ -e "$AGENTS_ROOT" ]]; then
    ROOT_IS_NEW=0
    read -r ROOT_OWNER ROOT_PERMS < <(stat -c '%u %A' "$AGENTS_ROOT")
    if [[ "$ROOT_OWNER" != 0 || "$ROOT_PERMS" != d????-??-? ]]; then
        echo "ERROR: ${AGENTS_ROOT} is not a directory of root alone" \
             "(owner ${ROOT_OWNER}, ${ROOT_PERMS})." >&2
        echo "       The agents root must be a new path, or a directory that is" >&2
        echo "       root's and not writable by group or others." >&2
        exit 2
    fi
    if [[ "$ROOT_PERMS" != d????-??-[xt] ]]; then
        echo "ERROR: others cannot enter ${AGENTS_ROOT} (${ROOT_PERMS}). The agents must" >&2
        echo "       pass through the agents root, and this script does not change" >&2
        echo "       the mode of a directory that exists. If it is the correct" >&2
        echo "       directory, open it, then run this script again:" >&2
        echo "         chmod 755 ${AGENTS_ROOT}" >&2
        exit 2
    fi
fi

# The record of the root is in /etc/environment, on the boot disk. It does
# not move with the agents volume. On a new VM, a run without AGENTS_ROOT
# takes the default root. If the volume of an earlier VM is mounted at
# another path, the agents would start over in a new, empty root. The old
# homes and workspaces would keep their numeric IDs, and lock_orphans would
# not see them, so the next account made could get an old home with its
# credentials. Stop when this run would make a new root, no root is on
# record, and a mounted filesystem has a home and a workspace directory at
# its top, as an agents root has. A filesystem with /etc at its top is the
# root of a system, such as / or a container that Docker mounted, and is
# not examined. findmnt shows a space in a path as \x20, so such a path does
# not match, and is not examined.
if (( ROOT_IS_NEW && ! AGENTS_ROOT_GIVEN )) && [[ -z "$(recorded_workspace_root)" ]]; then
    while IFS= read -r mnt; do
        [[ "$mnt" == / || -d "${mnt}/etc" ]] && continue
        if [[ -d "${mnt}/home" && -d "${mnt}/workspace" ]]; then
            echo "ERROR: ${mnt} has home and workspace directories, as an agents root has," >&2
            echo "       and no agents root is on record on this VM. This run would make" >&2
            echo "       a new, empty root at ${AGENTS_ROOT}. If ${mnt} is the agents volume" >&2
            echo "       of an earlier VM, give it as the root:" >&2
            echo "         sudo AGENTS_ROOT=${mnt} $0 ${SCRIPT_ARGS[*]}" >&2
            echo "       To make the new root at ${AGENTS_ROOT}, give that as the root:" >&2
            echo "         sudo AGENTS_ROOT=${AGENTS_ROOT} $0 ${SCRIPT_ARGS[*]}" >&2
            exit 1
        fi
    done < <(findmnt -rn -o TARGET 2>/dev/null || true)
fi

# The first two octets of the agent networks: each agent gets one /24 under
# this /16. Change it if it clashes with your VPC. The value of the first
# run is kept in /etc/default/agent-netns and wins over the default after
# that, so every run agrees with the namespaces that exist.
#   sudo AGENT_NET_PREFIX=10.201 ./setup-ai-user.sh claude
if [[ -z "${AGENT_NET_PREFIX:-}" && -f "$NETNS_DEFAULTS" ]]; then
    # shellcheck source=/dev/null
    source "$NETNS_DEFAULTS"
    AGENT_NET_PREFIX="${NET_PREFIX:-}"
fi
AGENT_NET_PREFIX="${AGENT_NET_PREFIX:-10.200}"
if [[ ! "$AGENT_NET_PREFIX" =~ ^[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    echo "ERROR: AGENT_NET_PREFIX must be two octets, such as 10.200" >&2
    exit 2
fi
AGENT_DNS_IP="${AGENT_NET_PREFIX}.0.1"

# ---------------------------------------------------------------------------
# Create user
# ---------------------------------------------------------------------------
echo "==> Creating user"
# The homes of the agents go under HOME_ROOT. It is 751, as the workspace
# root is: an agent can pass through it to its own home, but cannot list it
# to see which other agents exist. Each home is 700, set further down. An
# account that exists keeps the home it has, wherever that is.
#
# A new account gets a new home. A home that is there without an account is
# one from another VM, or from an account that was removed by hand. It holds
# the credentials and the tools of that account, so it is not reused, and
# it is not deleted here either: that is a decision for a person.
mkdir -p "$HOME_ROOT"
if (( ROOT_IS_NEW )); then
    chown root:root "$AGENTS_ROOT"
    chmod 755 "$AGENTS_ROOT"
fi
chown root:root "$HOME_ROOT"
chmod 751 "$HOME_ROOT"

# A workspace or a home from another VM belongs to the numeric IDs that its
# account had there. A new account gets the lowest free UID, so the next
# agent made here could get those IDs, and the directory with them. A home
# holds the credentials of its account. Lock each such directory before any
# account is made: see lock_orphans. remove-ai-user.sh locks the workspace
# that it keeps in the same way. The workspace of this agent is left alone
# only when the adoption follows, since that changes every file once more.
if (( ADOPT_WORKSPACE )); then
    lock_orphans "$WORKSPACE_ROOT" workspace "$USER_NAME"
else
    lock_orphans "$WORKSPACE_ROOT" workspace
fi
lock_orphans "$HOME_ROOT" home

if ! id "$USER_NAME" &>/dev/null; then
    if [[ -e "${HOME_ROOT}/${USER_NAME}" ]]; then
        echo "ERROR: ${HOME_ROOT}/${USER_NAME} exists, but there is no user ${USER_NAME}." >&2
        echo "       A home from another VM, or from a removed account, is not reused." >&2
        echo "       As root, copy what you need out of it. Then remove it, and run" >&2
        echo "       this script again:" >&2
        echo "         rm -rf ${HOME_ROOT}/${USER_NAME}" >&2
        NEXT_COMMAND="$(rerun_command "${SCRIPT_ARGS[@]}")"
        echo "         ${NEXT_COMMAND}" >&2
        exit 1
    fi
    # Stop before the account is made, not after: an account that is made
    # and then left without the hardening is worse than none.
    if [[ -d "$USER_WORKSPACE" ]] && (( ! ADOPT_WORKSPACE )); then
        echo "ERROR: ${USER_WORKSPACE} exists, but there is no user ${USER_NAME}." >&2
        echo "       If the files are from a previous ${USER_NAME}, on this VM or" >&2
        echo "       another, give them to the new account:" >&2
        NEXT_COMMAND="$(rerun_command --adopt-workspace "$USER_NAME")"
        echo "         ${NEXT_COMMAND}" >&2
        exit 1
    fi
    adduser --disabled-password --gecos "" --home "${HOME_ROOT}/${USER_NAME}" "$USER_NAME"
fi
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [[ -z "$USER_HOME" || ! -d "$USER_HOME" ]]; then
    echo "ERROR: no home directory for '${USER_NAME}'" >&2
    exit 1
fi
if [[ "$USER_HOME" != "${HOME_ROOT}/"* ]]; then
    echo "WARNING: the home of ${USER_NAME} is ${USER_HOME}, not under ${HOME_ROOT}." >&2
    echo "         To move it:  usermod -d ${HOME_ROOT}/${USER_NAME} -m ${USER_NAME}" >&2
fi

# ---------------------------------------------------------------------------
# Record the workspace root
#
# This comes directly after the account, so that a run that stops further
# down has the root on record. A later run without AGENTS_ROOT then reads
# the same root back, and does not use the default.
# ---------------------------------------------------------------------------
echo "==> Setting global WORKSPACE_ROOT env var"
# The old line goes, and a new line is added. The path is not given to sed,
# since sed gives a meaning to characters that a path can hold, such as &.
if [[ -f /etc/environment ]]; then
    sed -i '/^WORKSPACE_ROOT=/d' /etc/environment
fi
echo "WORKSPACE_ROOT=${WORKSPACE_ROOT}" >> /etc/environment

# adduser makes a private group for each user, with the name of the user.
# The workspace goes to that group, and ubuntu joins it, so the group must
# belong to this agent alone. Stop if the account was made some other way
# and shares its primary group, since every user of that group would reach
# the workspace. A new account always passes, so this cannot leave an
# account without the hardening.
USER_GROUP="$(id -gn "$USER_NAME")"
if [[ "$USER_GROUP" != "$USER_NAME" ]]; then
    echo "ERROR: the primary group of ${USER_NAME} is '${USER_GROUP}', not a private group." >&2
    echo "       Give ${USER_NAME} its own group, then run this script again:" >&2
    echo "         groupadd ${USER_NAME} && usermod -g ${USER_NAME} ${USER_NAME}" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Strip privileged groups (belt-and-suspenders; a fresh adduser has none of
# these, but this protects against re-runs on an account that gained them).
# ---------------------------------------------------------------------------
echo "==> Removing privileged groups"
for grp in sudo docker lxd libvirt kvm adm; do
    if getent group "$grp" >/dev/null; then
        gpasswd -d "$USER_NAME" "$grp" 2>/dev/null || true
    fi
done

# ---------------------------------------------------------------------------
# Check for sudoers entries (group removal above doesn't cover these)
# ---------------------------------------------------------------------------
echo "==> Checking sudoers for ${USER_NAME}"
SUDOERS_HITS="$(grep -rE "^\s*${USER_NAME}\s" /etc/sudoers /etc/sudoers.d/ 2>/dev/null || true)"
if [ -n "$SUDOERS_HITS" ]; then
    echo "WARNING: sudoers entries found for ${USER_NAME} — review and remove manually:" >&2
    echo "$SUDOERS_HITS" >&2
fi

# ---------------------------------------------------------------------------
# Lock down the default ubuntu home (if present)
# ---------------------------------------------------------------------------
echo "==> Locking down ubuntu home"
if id ubuntu &>/dev/null; then
    chmod 700 /home/ubuntu
    if [ -d /home/ubuntu/.ssh ]; then
        chmod 700 /home/ubuntu/.ssh
        find /home/ubuntu/.ssh -type f -exec chmod 600 {} \;
    fi
fi

# ---------------------------------------------------------------------------
# Lock down the agent's own home + .ssh
#   FIX: also tighten the home dir itself to 700 (adduser leaves it 755),
#   so no other unprivileged user can read it.
# ---------------------------------------------------------------------------
echo "==> Creating directories for ${USER_NAME}"
chmod 700 "$USER_HOME"
# The agent owns its home, so it can put a symbolic link in the place of
# ~/.ssh. chmod follows a link, so the agent runs mkdir and chmod: a link
# can then change only what the agent can change already. chown -R changes
# a link itself, not what it points to.
if [[ -L "${USER_HOME}/.ssh" ]]; then
    echo "ERROR: ${USER_HOME}/.ssh is a symbolic link. Remove it, then run this" >&2
    echo "       script again." >&2
    exit 1
fi
runuser -u "$USER_NAME" -- mkdir -p "${USER_HOME}/.ssh"
chown -R "$USER_NAME:$USER_NAME" "${USER_HOME}/.ssh"
runuser -u "$USER_NAME" -- chmod 700 "${USER_HOME}/.ssh"
# No authorized_keys is written, so there is no direct SSH login path in.
# Access is intended via `su - ${USER_NAME}` from your sudo user.
# If you DO want key-based SSH, drop a public key here:
#   install -m 600 -o "$USER_NAME" -g "$USER_NAME" /path/to/key.pub \
#       "${USER_HOME}/.ssh/authorized_keys"

# ---------------------------------------------------------------------------
# Default shell
# ---------------------------------------------------------------------------
echo "==> Setting default shell (bash)"
usermod -s /bin/bash "$USER_NAME"

# ---------------------------------------------------------------------------
# umask and WORKSPACE for every shell, not only an interactive one
#
# .bashrc.local sets umask 007 and WORKSPACE, but ~/.bashrc returns early
# for a non-interactive shell. So `become claude claude -p ...` or
# `sudo -u claude bash -c ...` ran with umask 022 and no WORKSPACE. A file
# made that way in the workspace is not writable by ubuntu, and a file made
# in /tmp is readable by everyone.
#
# umask: sudo sets the umask of the command after the PAM session, so a
#   sudoers default for commands run as the agent is what counts for become.
#   pam_umask reads umask= from the GECOS field for the other PAM paths,
#   such as login or machinectl. Ubuntu has pam_umask in common-session; a
#   profile adds it when it is missing.
# WORKSPACE: /etc/profile.d runs for every login shell, interactive or not.
#   The Apptainer and Nextflow image caches go under it as well, so that
#   pulled images sit on the workspace volume rather than in the home.
# ---------------------------------------------------------------------------
echo "==> Setting umask 007 and WORKSPACE for every shell of ${USER_NAME}"
SUDOERS_TMP="$(mktemp)"
printf 'Defaults>%s umask_override, umask=0007\n' "$USER_NAME" > "$SUDOERS_TMP"
chmod 440 "$SUDOERS_TMP"
if ! visudo -qcf "$SUDOERS_TMP"; then
    echo "ERROR: the sudoers file for ${USER_NAME} did not pass visudo" >&2
    rm -f "$SUDOERS_TMP"
    exit 1
fi
install -m 440 -o root -g root "$SUDOERS_TMP" "$SUDOERS_FILE"
rm -f "$SUDOERS_TMP"

GECOS="$(getent passwd "$USER_NAME" | cut -d: -f5)"
if [[ "$GECOS" != *umask=* ]]; then
    usermod -c "${GECOS:+${GECOS},}umask=007" "$USER_NAME"
fi
if ! grep -qs pam_umask /etc/pam.d/common-session; then
    cat > /usr/share/pam-configs/agent-umask <<'EOF'
Name: umask from the GECOS field
Default: yes
Priority: 0
Session-Type: Additional
Session:
	optional	pam_umask.so
EOF
    if ! pam-auth-update --package --enable agent-umask 2>/dev/null; then
        echo "WARNING: pam-auth-update failed — add 'session optional pam_umask.so'" >&2
        echo "         to /etc/pam.d/common-session by hand" >&2
    fi
fi

cat > /etc/profile.d/agent-workspace.sh <<'EOF'
# Each agent user has its own directory under WORKSPACE_ROOT, which is set in
# /etc/environment. Set WORKSPACE for every login shell, interactive or not.
if [ -d "${WORKSPACE_ROOT:-/agents/workspace}/$(id -un)" ]; then
    export WORKSPACE="${WORKSPACE_ROOT:-/agents/workspace}/$(id -un)"

    # Apptainer keeps its layer cache in APPTAINER_CACHEDIR, and reads the
    # SINGULARITY_ name as well. Nextflow stores the images it pulls in
    # NXF_APPTAINER_CACHEDIR, or NXF_SINGULARITY_CACHEDIR for a pipeline that
    # runs with the singularity profile. Both go in the workspace.
    export APPTAINER_CACHEDIR="${WORKSPACE}/.apptainer/cache"
    export SINGULARITY_CACHEDIR="$APPTAINER_CACHEDIR"
    export NXF_APPTAINER_CACHEDIR="${WORKSPACE}/.apptainer/images"
    export NXF_SINGULARITY_CACHEDIR="$NXF_APPTAINER_CACHEDIR"
    mkdir -p "$APPTAINER_CACHEDIR" "$NXF_APPTAINER_CACHEDIR" 2>/dev/null
fi
EOF

# ===========================================================================
# HARDENING
# ===========================================================================

# --- 1. Disable unprivileged user namespaces ---------------------------------
# Prevents the agent using namespace tricks as a kernel escape vector.
# Apptainer (used for Nextflow container processes) works without this via
# its SUID starter binary — install-system-tools.sh installs the
# 'apptainer-suid' package from the official PPA so the starter is present.
# The plain 'apptainer' package is the non-setuid build and fails here.
#
# unprivileged_userns_clone is a Debian patch that not every Ubuntu kernel
# has. apparmor_restrict_unprivileged_userns is the knob that Ubuntu
# supports since 24.04, and apparmor_restrict_unprivileged_unconfined
# closes the way around it through a change to the unconfined profile.
# Only the keys that this kernel has are written, since a key that the
# kernel lacks makes sysctl --system fail and stop this script.
echo "==> Disabling unprivileged user namespaces"
SYSCTL_FILE="/etc/sysctl.d/99-agent-hardening.conf"
USERNS_KEYS=0
: > "$SYSCTL_FILE"
for entry in "kernel.unprivileged_userns_clone = 0" \
             "kernel.apparmor_restrict_unprivileged_userns = 1" \
             "kernel.apparmor_restrict_unprivileged_unconfined = 1"; do
    key="${entry%% *}"
    if [[ -e "/proc/sys/${key//.//}" ]]; then
        echo "$entry" >> "$SYSCTL_FILE"
        USERNS_KEYS=1
    fi
done
if (( ! USERNS_KEYS )); then
    echo "WARNING: this kernel has no sysctl to disable unprivileged user namespaces" >&2
fi
# The agent network namespaces (hardening step 6) reach the outside through
# the VM, which forwards and masquerades their traffic.
echo "net.ipv4.ip_forward = 1" >> "$SYSCTL_FILE"
sysctl --system -q

# --- 2. Cloud metadata endpoint block ----------------------------------------
# 169.254.169.254 is the instance metadata service on AWS, GCP, Azure and
# most other cloud providers. From inside the VM it serves IAM credentials
# with no authentication required — a direct cloud-escape vector.
# The IPv6 address is the AWS IMDSv2 equivalent (fd00:ec2::254).
#
# The drop rules match a set of agent UIDs, so every agent shares them. The
# base file makes the table, the set and the rules. Each agent has its own
# file that adds its UID to the set, and those files are the record of which
# agents exist. The include in nftables.conf loads them in name order: the
# base file (80) before the agent files (90). Adding a set element is
# idempotent, and the chain flush in the base file leaves the set alone.
#
# The skuid rules catch an agent process that runs in the VM namespace. An
# agent in its own network namespace (hardening step 6) sends through a
# veth-agent* interface instead, so the base file also has rules for those:
# no traffic between agents, no traffic from an agent to the VM except DNS,
# no metadata endpoint, and masquerade for the rest.
echo "==> Blocking cloud metadata endpoint for ${USER_NAME}"
UID_NUM="$(id -u "$USER_NAME")"
mkdir -p "$NFT_DIR"

cat > "$NFT_BASE" <<EOF
add table inet agentfilter
add set inet agentfilter agent_uids { typeof meta skuid; }
add chain inet agentfilter out { type filter hook output priority 0; policy accept; }
flush chain inet agentfilter out
add rule inet agentfilter out ip  daddr 169.254.169.254 meta skuid @agent_uids drop
add rule inet agentfilter out ip6 daddr fd00:ec2::254   meta skuid @agent_uids drop

# Agent network namespaces: traffic that goes through the VM.
add chain inet agentfilter agent_forward { type filter hook forward priority 0; policy accept; }
flush chain inet agentfilter agent_forward
add rule inet agentfilter agent_forward iifname "veth-agent*" oifname "veth-agent*" drop
add rule inet agentfilter agent_forward iifname "veth-agent*" ip  daddr 169.254.169.254 drop
add rule inet agentfilter agent_forward iifname "veth-agent*" ip6 daddr fd00:ec2::254   drop

# Agent network namespaces: traffic to the VM itself. Only DNS, plus the
# replies to connections that the VM opened to an agent.
add chain inet agentfilter agent_input { type filter hook input priority 0; policy accept; }
flush chain inet agentfilter agent_input
add rule inet agentfilter agent_input iifname "veth-agent*" ct state established,related accept
add rule inet agentfilter agent_input iifname "veth-agent*" ip daddr ${AGENT_DNS_IP} udp dport 53 accept
add rule inet agentfilter agent_input iifname "veth-agent*" ip daddr ${AGENT_DNS_IP} tcp dport 53 accept
add rule inet agentfilter agent_input iifname "veth-agent*" drop

add chain inet agentfilter agent_srcnat { type nat hook postrouting priority srcnat; policy accept; }
flush chain inet agentfilter agent_srcnat
add rule inet agentfilter agent_srcnat ip saddr ${AGENT_NET_PREFIX}.0.0/16 ip daddr != ${AGENT_NET_PREFIX}.0.0/16 masquerade
EOF

cat > "$NFT_FILE" <<EOF
add element inet agentfilter agent_uids { ${UID_NUM} }
EOF

# Load only the drop-in files. nftables.conf starts with `flush ruleset`, so
# loading it would remove every other table, such as those of ufw or Docker.
nft -f "$NFT_BASE"
for f in "${NFT_USER_PREFIX}"*.nft; do
    nft -f "$f"
done

if ! grep -q 'nftables.d' /etc/nftables.conf 2>/dev/null; then
    printf '\ninclude "%s/*.nft"\n' "$NFT_DIR" >> /etc/nftables.conf
fi
systemctl enable nftables 2>/dev/null || true

# To also restrict outbound to specific subnets (e.g. block internal network),
# add to the base file:
# add rule inet agentfilter out ip daddr 10.0.0.0/8 meta skuid @agent_uids drop

# --- 3. Deny scheduled-job persistence ---------------------------------------
echo "==> Denying cron/at for ${USER_NAME}"
grep -qxF "$USER_NAME" /etc/cron.deny 2>/dev/null || echo "$USER_NAME" >> /etc/cron.deny
grep -qxF "$USER_NAME" /etc/at.deny   2>/dev/null || echo "$USER_NAME" >> /etc/at.deny
# Leave systemd user-lingering disabled (default). To be explicit:
loginctl disable-linger "$USER_NAME" 2>/dev/null || true

# --- 4. Hide the processes of other users ------------------------------------
# Without this, `ps` shows every user's command lines, which often carry
# tokens and repo URLs. hidepid=invisible hides the processes of other
# users in /proc. The gid option exempts one group, so root and the adm
# group, which ubuntu joins here, still see everything. The kernel takes
# the group as a number, so the name is looked up. The fstab line makes
# the setting survive a reboot: systemd-remount-fs applies it at boot.
echo "==> Hiding the processes of other users"
ADM_GID="$(getent group adm | cut -d: -f3)"
PROC_OPTS="defaults,hidepid=invisible,gid=${ADM_GID}"
if id ubuntu &>/dev/null; then
    usermod -aG adm ubuntu
fi
if grep -qE '^\s*proc\s+/proc\s' /etc/fstab 2>/dev/null; then
    sed -i -E "s|^\s*proc\s+/proc\s.*|proc /proc proc ${PROC_OPTS} 0 0|" /etc/fstab
else
    echo "proc /proc proc ${PROC_OPTS} 0 0" >> /etc/fstab
fi
if ! mount -o "remount,${PROC_OPTS}" /proc 2>/dev/null; then
    echo "WARNING: could not remount /proc — the fstab entry applies at the next boot" >&2
fi

# --- 5. Private /tmp and /var/tmp --------------------------------------------
# /tmp and /var/tmp are shared by every user. File names are visible to
# everyone, and a file made with a 022 umask is readable by everyone.
# pam_namespace gives each agent its own instance of both, mounted over the
# real one for the session. It runs as root inside PAM, so the disabled user
# namespaces do not stop it. Only the agents are listed, so ubuntu and root
# keep the real directories and can look into an instance at
# /tmp/.inst/<username>.
#
# The agent list is built from the nftables files, which are the record of
# which agents exist. A pam-auth-update profile puts the module into
# common-session, and survives package updates. pam_namespace needs the
# parent of the instances to exist with mode 000, so systemd-tmpfiles makes
# it at boot and never cleans it.
echo "==> Giving ${USER_NAME} a private /tmp and /var/tmp"
write_namespace_conf

cat > /etc/tmpfiles.d/agent-tmp.conf <<'EOF'
# Parents of the private /tmp instances of the agent users (pam_namespace).
# Mode 000 is required. X keeps the cleaner from removing them.
d /tmp/.inst     0000 root root -
d /var/tmp/.inst 0000 root root -
X /tmp/.inst
X /var/tmp/.inst
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/agent-tmp.conf 2>/dev/null \
    || install -d -m 000 -o root -g root /tmp/.inst /var/tmp/.inst

cat > /usr/share/pam-configs/agent-namespace <<'EOF'
Name: Private /tmp for agent users
Default: yes
Priority: 0
Session-Type: Additional
Session:
	required	pam_namespace.so
EOF
if ! pam-auth-update --package --enable agent-namespace 2>/dev/null; then
    echo "WARNING: pam-auth-update failed — add 'session required pam_namespace.so'" >&2
    echo "         to /etc/pam.d/common-session by hand" >&2
fi

# --- 6. Network namespace ----------------------------------------------------
# Without this, every agent shares the loopback and the VM address, so one
# agent can connect to the dev servers of another, or of ubuntu, and can
# list them with ss. agent-netns gives each agent its own namespace, with a
# veth pair into the VM. The nftables rules above keep the namespaces
# apart. The `become` function in dotfiles/.zfuncs enters the namespace.
#
# DNS: systemd-resolved listens on AGENT_DNS_IP for the agents. It binds
# the address with SO_FREEBIND, so the order at boot does not matter.
echo "==> Making a network namespace for ${USER_NAME}"
install -m 755 "${SCRIPT_DIR}/agent-netns.sh" /usr/local/sbin/agent-netns
echo "NET_PREFIX=${AGENT_NET_PREFIX}" > "$NETNS_DEFAULTS"

cat > /etc/systemd/system/agent-netns@.service <<'EOF'
[Unit]
Description=Network namespace for agent user %i
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/agent-netns up %i
ExecStop=/usr/local/sbin/agent-netns down %i

[Install]
WantedBy=multi-user.target
EOF

RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/agent-netns.conf"
RESOLVED_WANT="$(printf '[Resolve]\nDNSStubListenerExtra=%s\n' "$AGENT_DNS_IP")"
if [[ "$(cat "$RESOLVED_DROPIN" 2>/dev/null)" != "$RESOLVED_WANT" ]]; then
    mkdir -p "$(dirname "$RESOLVED_DROPIN")"
    printf '%s\n' "$RESOLVED_WANT" > "$RESOLVED_DROPIN"
    if systemctl is-active -q systemd-resolved 2>/dev/null; then
        systemctl restart systemd-resolved
    fi
fi

if systemctl daemon-reload 2>/dev/null \
      && systemctl enable --now "agent-netns@${USER_NAME}" 2>/dev/null; then
    agent-netns status
else
    echo "WARNING: could not start agent-netns@${USER_NAME} — is systemd running?" >&2
    echo "         Without it, ${USER_NAME} shares the network of the VM." >&2
fi

if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    echo "WARNING: ufw is active. Its default forward policy is DROP, which" >&2
    echo "         stops the agent namespaces. Set DEFAULT_FORWARD_POLICY=\"ACCEPT\"" >&2
    echo "         in /etc/default/ufw, or add route rules for ${AGENT_NET_PREFIX}.0.0/16." >&2
fi

# ---------------------------------------------------------------------------
# Workspace
#
# WORKSPACE_ROOT belongs to ubuntu and holds one directory per agent user.
# Each agent owns its own directory, with its own group. ubuntu joins that
# group, so ubuntu has full access to every workspace, and no agent can
# reach the workspace of another.
#
# This comes after the hardening. The adoption is a pass over every file of
# the workspace, which can take long and can stop. A run that stops here
# leaves an account that has the hardening, and that remove-ai-user.sh
# accepts.
# ---------------------------------------------------------------------------
echo "==> Creating ${USER_WORKSPACE}"
mkdir -p "$WORKSPACE_ROOT"

# An earlier version of this script gave the root itself to one agent. Take
# it over only when it holds nothing but agent directories, so that files
# from such a VM are left for a person to move.
STRAY=""
while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    name="$(basename "$entry")"
    # An ext4 volume mounted at the root has a lost+found of its own.
    [[ "$name" == "lost+found" ]] && continue
    # A locked workspace, kept for an agent that has no account now.
    if [[ -d "$entry" && ! -L "$entry" ]]; then
        classify_dir "$entry"
        [[ "$DIR_CLASS" == locked ]] && continue
    fi
    if [[ ! -d "$entry" || -L "$entry" ]] || ! id "$name" &>/dev/null; then
        STRAY="${STRAY}    ${entry}"$'\n'
    fi
done < <(find "$WORKSPACE_ROOT" -mindepth 1 -maxdepth 1 2>/dev/null)

if [[ -n "$STRAY" ]]; then
    echo "WARNING: ${WORKSPACE_ROOT} holds things that are not agent directories:" >&2
    printf '%s' "$STRAY" >&2
    echo "         Leaving ${WORKSPACE_ROOT} as it is. If these are the workspaces" >&2
    echo "         of agents that do not exist on this VM yet, run this script for" >&2
    echo "         each of them. Move anything else into ${USER_WORKSPACE}/." >&2
else
    if id ubuntu &>/dev/null; then
        chown ubuntu:ubuntu "$WORKSPACE_ROOT"
    fi
    # 751: an agent can enter its own directory, but cannot list the root
    #      to see which other agents exist.
    chmod 751 "$WORKSPACE_ROOT"
fi

# The check that the group is private is further up, after the account.
# getent group lists only the supplementary members. A user whose primary
# group this is appears in the passwd database instead, so look in both.
USER_GID="$(id -g "$USER_NAME")"
OTHERS="$( {
    getent group "$USER_GROUP" | cut -d: -f4 | tr ',' '\n'
    getent passwd | awk -F: -v g="$USER_GID" '$4 == g { print $1 }'
} | awk -v u="$USER_NAME" '$0 != "" && $0 != "ubuntu" && $0 != u' | sort -u | paste -sd,)"
if [[ -n "$OTHERS" ]]; then
    echo "WARNING: group '${USER_GROUP}' has other members (${OTHERS})." >&2
    echo "         They will reach ${USER_WORKSPACE} as well." >&2
fi

# Files are owned by numbers, not names. A workspace from another VM belongs
# to the numbers that the account had there, and one that remove-ai-user.sh
# kept belongs to root. The agent cannot read either. Giving every file to
# the new account is a conscious step: --adopt-workspace.
USER_UID="$(id -u "$USER_NAME")"
if [[ -d "$USER_WORKSPACE" ]]; then
    # own means that the account owns the top directory. The group must be
    # the group of the account as well.
    classify_dir "$USER_WORKSPACE"
    if [[ "$DIR_CLASS" != own || "$DIR_GID" != "$USER_GID" ]]; then
        OLD_GROUP="$(getent group "$DIR_GID" | cut -d: -f1 || true)"
        if [[ "$DIR_CLASS" == orphan ]]; then
            OLD_OWNER="no user"
        else
            OLD_OWNER="$DIR_OWNER"
        fi
        echo "    ${USER_WORKSPACE} belongs to ${DIR_UID}:${DIR_GID}" \
             "(${OLD_OWNER}:${OLD_GROUP:-no group} on this VM)." \
             "${USER_NAME} is ${USER_UID}:${USER_GID}."
        if (( ! ADOPT_WORKSPACE )); then
            echo "ERROR: ${USER_NAME} does not own its workspace." >&2
            echo "       If the files are from a previous ${USER_NAME}, on this VM or" >&2
            echo "       another, give them to this account:" >&2
            NEXT_COMMAND="$(rerun_command --adopt-workspace "$USER_NAME")"
            echo "         ${NEXT_COMMAND}" >&2
            exit 1
        fi
        echo "==> Adopting ${USER_WORKSPACE}: ${DIR_UID}:${DIR_GID} -> ${USER_UID}:${USER_GID}"
        # Close the top directory first. The old IDs can belong to an agent
        # that runs on this VM. With the directory open, that agent could
        # put a symlink in place of a directory during the pass, and send
        # the change of owner to a file outside the workspace. Root now
        # owns the top directory, so nobody else can enter it or change
        # its entries. This is the close of lock_dir, so a pass that is
        # interrupted leaves a workspace that classify_dir reads as locked.
        close_dir "$USER_WORKSPACE"
        # Every file goes to the new account, whoever had it before. find
        # lists only the entries of the top directory, which is closed.
        # chown -R goes down from each of them. It does not follow
        # symlinks, and -h changes a link itself, not what it points to.
        # The pass is over metadata only, so the time it takes depends on
        # the number of files, not their size.
        #
        # The top directory is not part of the pass. It gets its owner
        # below, after the pass. A pass that is interrupted leaves the top
        # directory with root, so the next run adopts again.
        find "$USER_WORKSPACE" -mindepth 1 -maxdepth 1 \
            -exec chown -R -h "${USER_UID}:${USER_GID}" {} +
    fi
fi

mkdir -p "$USER_WORKSPACE"
chown "${USER_NAME}:${USER_GROUP}" "$USER_WORKSPACE"
# 2770: setgid so new files take the agent's group, which ubuntu is in;
#       owner rwx, group rwx, other none.
chmod 2770 "$USER_WORKSPACE"

# ubuntu joins the agent's group, for full access to that workspace.
# A login that is already open picks the group up at the next login.
if id ubuntu &>/dev/null; then
    usermod -aG "$USER_GROUP" ubuntu
fi

# ===========================================================================
# DOTFILES AND TOOLS
#
# These come after the hardening. They use the network and can fail, and a
# run that stops here must not leave an account without the hardening.
# ===========================================================================

# Dotfiles are copies, not symlinks, because this repo is in the ubuntu home,
# which is mode 700. The sync script backs up any local changes.
bash "${SCRIPT_DIR}/sync-ai-user.sh" "$USER_NAME"

# remove-ai-user.sh --keep-dotfiles leaves the local dotfile changes of an
# earlier account of this name here, on this VM or another. The import puts
# the files filled in from templates in place, and the changed repo dotfiles
# in a backup folder, as the sync does with a local change. The export goes
# once it is imported.
if [[ -d "$DOTFILES_EXPORT" ]]; then
    bash "${SCRIPT_DIR}/sync-ai-user.sh" --import "$DOTFILES_EXPORT" "$USER_NAME"
    rm -rf "$DOTFILES_EXPORT"
    rmdir --ignore-fail-on-non-empty "$USER_STATE" "$STATE_ROOT" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# User-scoped tools (SDKMAN!, Java, uv, Nextflow, gh, nvm, Node, Rust)
# ---------------------------------------------------------------------------
echo "==> Installing user-scoped tools for ${USER_NAME}"
sudo -u "$USER_NAME" bash -c "cd '${USER_HOME}' && bash -s" < "${SCRIPT_DIR}/install-user-tools.sh"

# ---------------------------------------------------------------------------
# Claude Code (native installer — no npm required, auto-updates)
# ---------------------------------------------------------------------------
echo "==> Installing Claude Code for ${USER_NAME}"
if [[ ! -f "${USER_HOME}/.local/bin/claude" ]]; then
    sudo -u "$USER_NAME" bash -c "cd '${USER_HOME}' && curl -fsSL https://claude.ai/install.sh | bash"
else
    echo "    Already installed"
fi

# ===========================================================================
# OPTIONAL HARDENING — uncomment to enable
# ===========================================================================

# --- Resource limits (stop fork bombs / RAM / disk exhaustion) ---------------
# echo "==> Applying resource limits"
# cat > /etc/security/limits.d/90-${USER_NAME}.conf <<EOF
# ${USER_NAME}  hard  nproc   512      # max processes
# ${USER_NAME}  hard  nofile  4096     # max open files
# ${USER_NAME}  hard  fsize   2097152  # max file size (~2 GB, in KB)
# ${USER_NAME}  hard  as      4194304  # max address space (~4 GB, in KB)
# EOF
#
# Stronger alternative: run the agent under a systemd slice with cgroup caps,
# e.g. systemd-run --uid=${USER_NAME} -p MemoryMax=4G -p TasksMax=512 \
#        -p CPUQuota=200% /path/to/agent

# ===========================================================================
# Verification
# ===========================================================================
echo
echo "==> Verification"
echo
id "$USER_NAME"
echo
echo "Groups:"
groups "$USER_NAME"
echo
echo "Shell:"
getent passwd "$USER_NAME" | cut -d: -f7
echo
echo "Home perms:"
ls -ld "$USER_HOME"
echo
echo "Workspace root:"
ls -ld "$WORKSPACE_ROOT"
echo
echo "Workspace for ${USER_NAME}:"
ls -ld "$USER_WORKSPACE"
echo
echo "Members of group ${USER_GROUP} (ubuntu should be one):"
getent group "$USER_GROUP" || echo "  (not found)"
echo
echo "WORKSPACE_ROOT env (global):"
grep '^WORKSPACE_ROOT=' /etc/environment || echo "  (not set)"
echo
echo "umask of a non-interactive shell as ${USER_NAME} (0007 expected):"
sudo -u "$USER_NAME" sh -c umask 2>/dev/null || echo "  (sudo failed)"
echo
echo "WORKSPACE of a non-interactive login shell as ${USER_NAME}:"
sudo -iu "$USER_NAME" printenv WORKSPACE 2>/dev/null || echo "  (not set)"
echo
echo "APPTAINER_CACHEDIR of a non-interactive login shell as ${USER_NAME}:"
sudo -iu "$USER_NAME" printenv APPTAINER_CACHEDIR 2>/dev/null || echo "  (not set)"
echo
echo "Unprivileged user namespaces (at least one key must exist):"
for key in kernel.unprivileged_userns_clone kernel.apparmor_restrict_unprivileged_userns \
           kernel.apparmor_restrict_unprivileged_unconfined; do
    echo "  ${key} = $(sysctl -n "$key" 2>/dev/null || echo '(not in this kernel)')"
done
echo
echo "/proc options (hidepid=invisible expected):"
findmnt -no OPTIONS /proc 2>/dev/null || echo "  (not available)"
echo
echo "Private /tmp (every agent should be listed, and the module present):"
grep -h '^/tmp' "$NAMESPACE_CONF" 2>/dev/null || echo "  (not configured)"
if grep -q pam_namespace /etc/pam.d/common-session 2>/dev/null; then
    echo "  pam_namespace is in common-session"
else
    echo "  pam_namespace is NOT in common-session"
fi
echo
echo "nftables (metadata block):"
nft list chain inet agentfilter out 2>/dev/null || echo "  (not loaded)"
nft list set inet agentfilter agent_uids 2>/dev/null || echo "  (no agent_uids set)"
echo
echo "nftables (agent namespaces):"
nft list chain inet agentfilter agent_forward 2>/dev/null || echo "  (not loaded)"
nft list chain inet agentfilter agent_input  2>/dev/null || echo "  (not loaded)"
echo
echo "Network namespaces (every agent should be up):"
agent-netns status 2>/dev/null || echo "  (agent-netns not installed)"
echo
echo "Network of ${USER_NAME}:"
ip -n "agent-${USER_NAME}" -brief addr 2>/dev/null || echo "  (no namespace)"
echo
echo "Agents with a metadata block (one file each — every agent should be listed):"
[[ -n "$(list_agents)" ]] || echo "  (none)"
while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    echo "  ${agent}: $(grep -oE '[0-9]+' "${NFT_USER_PREFIX}${agent}.nft" | tail -n 1)"
done < <(list_agents)
echo
echo "Done."
