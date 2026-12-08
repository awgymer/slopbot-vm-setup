# VM Setup for Autonomous AI Agents

Scripts to initialise an Ubuntu 26.04 VM for running autonomous AI agents (Claude Code).

## Overview

The setup is split into three scripts. Run them in this order. The fourth script removes an agent user:

| Script | Run as | Purpose |
|--------|--------|---------|
| `scripts/install-system-tools.sh` | root | System-level tools that require a SUID binary (Apptainer), and the system timezone |
| `scripts/setup-ubuntu-user.sh` | ubuntu | Sets up the interactive shell environment for the ubuntu user |
| `scripts/setup-ai-user.sh` | root | Creates and hardens an agent user |
| `scripts/remove-ai-user.sh` | root | Removes an agent user, and keeps its workspace unless told otherwise |

The system tools must come first: the user tools need `unzip` and a C toolchain. The two user scripts do not depend on each other. The ubuntu one goes second because it installs the `setup-ai-user` and `become` shell functions, which make the agent step easier.

`scripts/sync-ai-user.sh` installs an agent user's dotfiles. `setup-ai-user.sh` calls it. Run it on its own to pick up repo changes later — see [Updating an agent user's dotfiles](#updating-an-agent-users-dotfiles). The three agent scripts source `scripts/lib/agent-paths.sh`, which holds the paths they share.

## Usage

### 1. System tools (root)

```bash
sudo ./scripts/install-system-tools.sh
```

Installs Apptainer via the official PPA, as the `apptainer-suid` package. The setuid build is required because unprivileged user namespaces are disabled as part of the hardening in step 3, and the plain `apptainer` package depends on them. Features that need user namespaces, such as `--fakeroot`, are not available to agent users.

The script also sets the system timezone. A new VM uses UTC. The default is `Australia/Adelaide`. To use a different zone, give `VM_TIMEZONE` to `sudo`:

```bash
sudo VM_TIMEZONE=Europe/London ./scripts/install-system-tools.sh
```

Run `timedatectl list-timezones` to see the valid names. Docker containers do not use the timezone of the host. Give the `TZ` environment variable to each container, as `.devcontainer/` does.

### 2. Ubuntu user setup (ubuntu user)

```bash
./scripts/setup-ubuntu-user.sh
```

Run from the repo root as the `ubuntu` user (not root). Sets up:

- zsh + Powerlevel10k prompt
- Dotfiles symlinked from `dotfiles/` into `~`, including the `become`, `setup-ai-user`, `sync-ai-user` and `remove-ai-user` shell functions
- Shared tools (see below)

After running, log out and back in, then run `p10k configure` to set up your prompt. A [Nerd Font](https://www.nerdfonts.com/) is required in your local terminal emulator for glyphs to render correctly.

### 3. Agent user setup (root)

```bash
sudo ./scripts/setup-ai-user.sh claude
```

Or, after step 2 and a new login, from anywhere:

```bash
setup-ai-user claude
```

- Creates a non-privileged agent user with no sudo access. The name is required — `claude` unless you choose another. The home is `/agents/home/<username>`, so that the homes and the workspaces of the agents share one volume while the `ubuntu` home stays on the boot disk — see [Workspaces](#workspaces)
- Refuses an account that cannot be an agent: root, a system account, `ubuntu`, the user who ran `sudo`, and an account in the `sudo`, `admin` or `wheel` group that the script did not make. The hardening removes the admin groups of the account, so a wrong name could remove your access to root
- Installs the agent user dotfiles, backing up any local changes
- Creates `/agents/workspace/<username>`, owned by the agent user and its own group, mode 2770. `/agents/workspace` itself belongs to `ubuntu`, mode 751, so an agent can enter its own directory but cannot list the others. The script stops if the agent's primary group is not private to it
- Adds `ubuntu` to the agent group, so `ubuntu` has full access to every agent workspace while no agent can reach another one
- Installs shared tools for the agent user (see below)
- Installs Claude Code via native installer
- Applies security hardening:
  - Disables unprivileged user namespaces, with `kernel.unprivileged_userns_clone` and the AppArmor keys `kernel.apparmor_restrict_unprivileged_userns` and `kernel.apparmor_restrict_unprivileged_unconfined`. Only the keys that the kernel has are written
  - Blocks the cloud metadata endpoint (169.254.169.254) via nftables, for every agent user. Each agent has a file `/etc/nftables.d/90-agent-user-<username>.nft` that adds its UID to the blocked set. `remove-ai-user.sh` deletes the file and the set element — see [Removing an agent user](#removing-an-agent-user)
  - Denies cron and at access
  - Hides the processes of other users. `/proc` is mounted with `hidepid=invisible`, so an agent sees only its own processes in `ps`. Root and the `adm` group see everything, and `ubuntu` is added to `adm`. The setting is written to `/etc/fstab`, and a login that is already open picks up the group at the next login
  - Gives each agent a private `/tmp` and `/var/tmp`. `pam_namespace` mounts an instance of each over the real one for every session of a listed agent. Only agents are listed, in `/etc/security/namespace.d/agent-users.conf`, which the script rebuilds from the metadata files on every run. `ubuntu` and root keep the real directories and can look into an instance at `/tmp/.inst/<username>`. The module is added to `common-session` through a `pam-auth-update` profile
  - Gives the agent its own network namespace, so it cannot reach the local services of other agents or of the VM — see [Network namespaces](#network-namespaces)

The script adds `ubuntu` to the agent's group. Log out and back in afterwards, so that your shell has the group and can reach the workspace.

### Removing an agent user

```bash
sudo ./scripts/remove-ai-user.sh claude                      # keep the workspace
sudo ./scripts/remove-ai-user.sh --keep-dotfiles claude      # keep the workspace and the dotfile changes
sudo ./scripts/remove-ai-user.sh --purge-workspace bob       # delete the workspace too
```

Or, from anywhere, `remove-ai-user claude`. The script stops the agent's processes and removes the account, its home, its network namespace, and its entries in nftables, sudoers, `cron.deny`, `at.deny` and the `pam_namespace` user list. The dotfile sync state goes with the home. It refuses an account that `setup-ai-user.sh` did not make, and the accounts that `setup-ai-user.sh` refuses.

`deluser --remove-home` does not remove a socket or a named pipe, or the directories above it. The script deletes what `deluser` leaves in the home. If it cannot delete all of it, for example because of a mount in the home, it gives the home to root with mode 700 and prints a warning.

The workspace is kept unless `--purge-workspace` is given. Its content is not changed, but the script gives every file in it to root, and sets the top directory to mode 700. A new account gets the lowest free UID, so files that kept the IDs of the removed account would belong to the next agent made. Only root can read the workspace until an agent adopts it. If the script stops before this step, run it again: a run for an account that is gone completes the lock, or the purge — see [Moving agents to a new VM](#moving-agents-to-a-new-vm). The script locks or deletes the workspace only when its owner is no one on the VM, or when it is already locked. Any other owner means that the workspace belongs to somebody else, for example after an error in the name: a user on the VM, or root for a directory that a person made. The script does not lock or delete such a workspace, and prints a warning with the command that does. A workspace that is a mount point is locked, not deleted, also with `--purge-workspace`. The script tells you how to delete it.

The home always goes. `--keep-dotfiles` saves two things from it first: the local changes to the dotfiles that this repo distributes, and the files filled in from templates, such as `~/.bash_secrets`. Nothing else in the home is read. The export is kept in `/agents/state/<username>/dotfiles`, which is root's, and `setup-ai-user.sh` imports it when it makes the account again — see [Carrying dotfile changes to a new account](#carrying-dotfile-changes-to-a-new-account).

An export stays until `setup-ai-user.sh` imports it. If a setup stops on an error before the import, the script says that the export is still there, and the next run imports it. A removal does not delete such an export, also with `--purge-workspace`. So `--purge-workspace --keep-dotfiles` deletes the workspace and keeps the dotfile changes. `--keep-dotfiles` replaces an export only when the home has changes to export. To drop an export, delete the directory.

## Shared tools (`install-user-tools.sh`)

Run automatically for both the `ubuntu` user and the agent user. Installs:

- **SDKMAN! + Java LTS** — user-scoped JVM version management
- **uv** — Python package/project manager
- **Nextflow** — workflow orchestration
- **gh** — GitHub CLI
- **nvm + Node LTS** — Node version management
- **Rust** — via rustup

All tools are installed to `~/.local/bin`, `~/.sdkman`, `~/.nvm`, or `~/.cargo` — no root required and no system paths modified.

## Dotfiles

`dotfiles/` contains the ubuntu user's shell config, symlinked into `~` by `setup-ubuntu-user.sh`:

| File | Purpose |
|------|---------|
| `.zshrc` | Main zsh config — tools, completions, p10k |
| `.zaliases` | Shell and git aliases |
| `.zfuncs` | Shell functions — `become`, plus the `setup-ai-user`, `sync-ai-user` and `remove-ai-user` wrappers |
| `.screenrc` | GNU screen config — scrollback, status bar, keybindings |
| `.zlocal.example` | Template for machine-local secrets — copied to `~/.zlocal` automatically, never commit `~/.zlocal` |

`dotfiles-ai/` contains the agent user's config, installed into `~` by `sync-ai-user.sh`. `.example` files are skipped and serve as templates only:

| File | Purpose |
|------|---------|
| `.bash_tools` | PATH, tool init, sources `~/.bash_secrets`. Loaded once by every shell through the two files below |
| `.bash_profile` | Login shells, interactive or not — sources `.bash_tools`, then `~/.profile` |
| `.bashrc.local` | Interactive shells — sources `.bash_tools`, then aliases, `umask`, and auto-cd to `$WORKSPACE`. See [Non-interactive shells](#non-interactive-shells) |
| `.config/git/config` | Git defaults (no user identity — set via `~/.bash_secrets`). `~/.gitconfig` is left to the VM — see below |
| `.claude/CLAUDE.md` | Global agent guidelines — loaded by Claude Code for every session |
| `.bash_secrets.example` | Template for credentials — copy to `~/.bash_secrets` and fill in |

### Updating an agent user's dotfiles

The agent user gets copies, not symlinks, because this repo lives in the `ubuntu` home, which is mode `700`. To pick up repo changes on a VM that is already set up:

```bash
git pull
sudo ./scripts/sync-ai-user.sh --dry-run claude   # show what would change
sudo ./scripts/sync-ai-user.sh claude             # apply
```

The `.zfuncs` wrappers do the same from anywhere, and find the repo themselves:

```bash
sync-ai-user --dry-run claude
sync-ai-user bob
setup-ai-user bob                # create and harden a new one
```

Every run installs the repo version of each file. A file you changed on the VM is moved to a backup folder first, so nothing is lost and nothing asks questions. `--dry-run` changes nothing.

#### Carrying dotfile changes to a new account

The sync keeps the repo version of each dotfile in place and your changes in a backup folder. `~/.bash_secrets` is the other way round: it is copied from its template once and never touched again. `--export` takes both out of the home, for a new account on this VM or another, and `--import` brings them in:

```bash
sudo ./scripts/sync-ai-user.sh --export /agents/state/claude/dotfiles claude
sudo ./scripts/sync-ai-user.sh --import /agents/state/claude/dotfiles claude
```

The export holds only files from `dotfiles-ai/`, and only those that differ from what was installed: a changed repo dotfile with its `.base`, and a template file that was filled in. Nothing else in the home is read, so tools, caches and anything the agent made stay behind. The directory is root's. Every directory on the way to it must be root's and not writable by group or others, so the agent cannot put a symlink on the path. `--import` reads the export as root, so it makes the same check, and also stops when a file or a directory in the export is not root's, or is writable by group or others.

The import runs after a sync. A filled-in template file goes into the home as it is. If the file in the home was filled in again after the export, the import does not replace it: the file stays, and the imported one goes to the backup folder. A changed repo dotfile goes to `~/.dotfile-backups/<date>-imported/` next to its `.base`, as a sync puts a local change, and the `diff` commands are listed. The repo version stays in place, as it does after every sync. A change that should last belongs in the repo.

`remove-ai-user.sh --keep-dotfiles` runs the export before it deletes the home, and `setup-ai-user.sh` runs the import, and then deletes the export, when it makes the account again. `--dry-run` works with both.

The script reads and writes the home directory as the agent user, not as root. A symlink that the agent puts in its home cannot make the script write outside the home.

To tell a local change from a file that is only out of date, the script keeps a copy of each version it installs, in `/var/lib/slopbot/dotfiles/<user>/`.

| Result | What happens |
|--------|--------------|
| No local changes | The repo version is installed |
| Local changes | The file moves to `~/.dotfile-backups/<date>/`, next to `<file>.base`, the version you changed. The repo version is installed |
| No copy kept yet — the first run on a VM set up before this script | As for local changes, since the two cannot be told apart. This happens once per file |
| File deleted on the VM | The repo version is installed again |

Each run lists what it backed up, with a `diff` command for each file. Only the 2 newest backup folders are kept (`BACKUP_KEEP` in the script). A folder that an import made, `<date>-imported`, is not counted and is not removed: delete it when you have what you need from it.

To take your changes into the new version:

```bash
B=/agents/home/claude/.dotfile-backups/<date>
sudo -u claude diff $B/.bashrc.local /agents/home/claude/.bashrc.local
sudo -u claude nano /agents/home/claude/.bashrc.local   # copy across what you want
```

Or merge the three versions — yours, the one you changed, and the new one — with `git merge-file`. Conflicts are marked in the file, as in a git merge:

```bash
sudo -u claude git merge-file -p $B/.bashrc.local $B/.bashrc.local.base /agents/home/claude/.bashrc.local > merged
```

#### `~/.gitconfig`

`~/.gitconfig` belongs to the VM, not the repo. `.bashrc.local` runs `gh auth setup-git` at each login, which writes credential settings into it. The repo's git settings go to `~/.config/git/config` instead. Git reads both, and settings in `~/.gitconfig` win.

The first run on a VM set up before this change backs up `~/.gitconfig` and leaves it empty, because it still holds the old repo settings, which would override the new file. `gh auth setup-git` puts its settings back at the next login.

#### Removing a dotfile

A dotfile taken out of the repo is not removed from the VM. Remove it by hand, with the copy the script keeps:

```bash
sudo rm /agents/home/claude/.thefile /var/lib/slopbot/dotfiles/claude/.thefile
```

### Workspaces

Everything that belongs to the agents is under `/agents`: the homes in `/agents/home`, and one workspace per agent in `/agents/workspace`. `WORKSPACE_ROOT` is set in `/etc/environment`, and each agent shell sets `WORKSPACE` from it:

```
/agents                     root:root        755
/agents/home                root:root        751
/agents/home/claude         claude:claude    700
/agents/state               root:root        700
/agents/workspace           ubuntu:ubuntu    751
/agents/workspace/claude    claude:claude    2770
/agents/workspace/bob       bob:bob          2770
```

`ubuntu` is a member of the `claude` and `bob` groups, so it can read and write both. `claude` is not in `bob`'s group, so the agents are kept apart, and `/agents/workspace` and `/agents/home` have no read bit for others, so `claude` cannot list either to learn that `bob` exists. Each home is mode 700. The setgid bit makes new files take the directory group, and the agent's `umask 007` leaves them writable by that group.

The agent's primary group must be private to it, as `adduser` makes it. The script stops with an error if the account was made with a shared primary group such as `users`, since every member of that group would reach the workspace. It also warns about any other user in the group, whether as a supplementary member or through their primary group.

A new group takes effect at the next login, so log out and back in after adding an agent.

The container image caches are in the workspace as well, so that pulled images sit on the workspace volume rather than in the home directory. Each agent shell sets `APPTAINER_CACHEDIR` and `SINGULARITY_CACHEDIR` to `$WORKSPACE/.apptainer/cache`, and `NXF_APPTAINER_CACHEDIR` and `NXF_SINGULARITY_CACHEDIR` to `$WORKSPACE/.apptainer/images`. The first pair is the layer cache of Apptainer. The second pair is where Nextflow keeps the images that it pulls, under either of the names that a pipeline can use.

The script does not take the workspace root over while anything other than agent directories is in it. A locked workspace of an agent that has no account is an agent directory. Move other files into `/agents/workspace/<username>/` first, then run the script again.

The agents root, `/agents/home`, `/agents/workspace` and each workspace must be directories. `setup-ai-user.sh` and `remove-ai-user.sh` stop when one of them is a symbolic link, since the lock, the adoption and the purge would not reach the files. The error shows the commands that put the directory in the place of the link. When the directory is on another filesystem, these commands use a bind mount, because `mv` would copy every file. When the link points to a directory that does not exist, for example on a disk that is not mounted, the error tells you to mount the disk first. Do not remove such a link: the scripts would then make a new, empty directory.

`/agents` does not have to be a mount. Without one, the script makes plain directories on the root disk. To keep the agents' homes and work on their own volume, mount it at `/agents` before the first agent setup, with `nosuid,nodev`: nothing the agents run needs a setuid binary from a home. A volume mounted after the fact hides the files already there. Mount the volume at a temporary path first, and copy the files onto it with their owners and modes:

```bash
sudo mount /dev/<volume> /mnt
sudo rsync -aHAX /agents/ /mnt/
sudo umount /mnt
```

Then mount the volume at `/agents`. Do not copy with `cp -r`: it gives every file to root, and `setup-ai-user.sh` does not give the files in a home back to the agent.

If `/etc/fstab` has a line for `/agents`, for a directory above it, or for a directory below it such as `/agents/workspace`, `setup-ai-user.sh` and `remove-ai-user.sh` stop when nothing is mounted there. A volume that did not attach at boot, for example with the `nofail` option, leaves an empty `/agents` on the boot disk. Without the check, setup would make the homes and the workspaces on the boot disk, and the volume would hide them when it is mounted. The error shows the `mount` command. The check does not examine a mount that a systemd unit makes without a line in `/etc/fstab`.

To use a different root, give `AGENTS_ROOT` to the script: `sudo AGENTS_ROOT=/data ./scripts/setup-ai-user.sh claude`. The homes go in `<root>/home` and the workspaces in `<root>/workspace`. The first run writes `WORKSPACE_ROOT` to `/etc/environment`, and later runs of every agent script read the root back from it, so the override is needed once on each VM. The record is on the boot disk, so it does not move with the volume — see [Moving agents to a new VM](#moving-agents-to-a-new-vm). A run that stops before it makes the account does not record the root. Its messages show the command for the next run with `AGENTS_ROOT` in it. An agent that exists keeps the home it has. The script warns when that home is not under `<root>/home`, and shows the `usermod` command that moves it.

The root must be a new path, or a directory that is root's, not writable by group or others, and open for others to enter, such as mode 755. The script stops for any other directory, such as `/tmp`, a home or `/root`, and changes nothing. It does not change the owner or the mode of a root that exists.

#### A VM set up by an earlier version

An earlier version kept the workspaces in `/workspace`, and recorded `WORKSPACE_ROOT=/workspace` in `/etc/environment`. `setup-ai-user.sh` and `remove-ai-user.sh` stop when the recorded root is not the one in use, so that no agent gets a new, empty workspace while its files stay in the old one. The same check stops an `AGENTS_ROOT` that does not agree with an earlier run.

To move the workspaces, stop the agents first. Then move each workspace, replace the old record with the new root, and run the setup again for each agent:

```bash
sudo mkdir -p /agents/workspace
sudo mv /workspace/claude /agents/workspace/claude
sudo sed -i -e '$a WORKSPACE_ROOT=/agents/workspace' -e '/^WORKSPACE_ROOT=/d' /etc/environment
sudo ./scripts/setup-ai-user.sh claude
```

The `sed` command deletes the old record and adds the new one in one step. Replace the record, do not only delete it. Without a record, a run without `AGENTS_ROOT` uses `/agents`. For a different root, that run would give each agent an empty workspace in `/agents`, and leave its files in the other root. The error of the script shows the same commands, with the root of that run.

A move on the same filesystem keeps the owner of each file. If `/agents` is a different volume, `mv` copies the files as root and keeps the owners as well.

#### Moving agents to a new VM

The volume at `/agents` can move to another VM, and the agents' work with it. The agent accounts start over: a new account, a new home and new tools. The workspace is kept, and with `--keep-dotfiles` the dotfile changes and `~/.bash_secrets` as well.

Files are owned by numeric IDs, not names. A new VM gives `claude` whichever UID is free, so the files in the workspace belong to a number that is nobody, or somebody else. `setup-ai-user.sh` sees this and stops, before it makes the account. `--adopt-workspace` tells it to give every file in the workspace to the new account:

```bash
sudo ./scripts/setup-ai-user.sh --adopt-workspace claude
```

Every file changes owner, also the files that `ubuntu` made in the workspace. `ubuntu` keeps its access through the group of the agent. The pass is over metadata, so it takes time in proportion to the number of files, not their size. The same flag brings back the workspace of an agent that `remove-ai-user.sh` removed, which belongs to root.

A workspace or a home on the volume whose agent has no account is a risk: the next account made could get the numeric IDs of its files, and a home holds credentials. Each run of `setup-ai-user.sh` locks such a directory before it makes an account. It gives the files to root and sets the top directory to mode 700, as `remove-ai-user.sh` does. The rules:

| Owner of the directory | Workspace | Home |
|------------------------|-----------|------|
| No one on the VM | Locked | Locked |
| A user of another name, agent or not | Not locked. If the user is an agent, a warning shows the commands that lock it by hand, because that agent can read it | Locked, unless it is the home of that user in the passwd database. The UID of the owner is the UID of the old account only by chance, and the owner can read the credentials |
| The account of its name, or root | Not changed | Not changed |

A workspace that a user of another name owns is not locked, since no new account can get its owner, and the directory can be one that you made for that user. For each directory that is not locked, the group counts as well. When the group is no one on the VM, the script gives the files to the group root and keeps their owners, since the owners cannot be put back after a lock. A locked workspace waits for `--adopt-workspace`. A locked home is not adopted: delete it when you have what you need from it.

The record of the agents root is in `/etc/environment`, on the boot disk of the old VM. If the old VM used `AGENTS_ROOT`, mount the volume at the same path on the new VM, and give `AGENTS_ROOT` to the first run of `setup-ai-user.sh` there. Without it, the run would make a new, empty root at `/agents`. To prevent that, the script stops when it would make a new root, no root is on record, and a mounted filesystem has `home` and `workspace` directories at its top. The error shows the command for each choice.

The steps, with one agent `claude`:

1. On the old VM, run `remove-ai-user --keep-dotfiles claude`, or `remove-ai-user claude` to carry the workspace alone. This removes the account and its home, and leaves the workspace and the export on the volume. If the old VM is gone, skip this step
2. Attach the volume to the new VM, add it to `/etc/fstab` at `/agents`, and mount it. For a different root, use the path of the old VM
3. Run `install-system-tools.sh` and `setup-ubuntu-user.sh` as usual
4. If step 1 was skipped, the old home is still on the volume, with the credentials of the old account. `setup-ai-user.sh` locks it and refuses to reuse it. The dotfile changes in it cannot be exported without the old VM, since the export compares against the sync state on its boot disk. To keep `~/.bash_secrets`, copy it into an export first. Step 5 then installs it in the new home:

   ```bash
   sudo install -d -m 700 /agents/state /agents/state/claude /agents/state/claude/dotfiles /agents/state/claude/dotfiles/install
   sudo cp -P /agents/home/claude/.bash_secrets /agents/state/claude/dotfiles/install/
   ```

   Use `cp -P`. The old agent could make `~/.bash_secrets` a symbolic link to a file that only root can read. `cp -P` copies the link as a link, and the import ignores links. For a different root, use its path in place of `/agents` in these commands. Then delete the old home:

   ```bash
   sudo rm -rf /agents/home/claude
   ```
5. Run `sudo ./scripts/setup-ai-user.sh --adopt-workspace claude`. For a different root, add `AGENTS_ROOT=<path>` after `sudo`. With an export on the volume, `~/.bash_secrets` is in place afterwards, and the changed dotfiles are in `~/.dotfile-backups/` for a diff or merge

Claude Code keys its project history by path, so sessions from the old VM do not show up under the new account. The workspace itself is complete.

#### Non-interactive shells

`~/.bashrc` returns early for a non-interactive shell, so `.bashrc.local` is only read by an interactive one. The PATH, the tools and `~/.bash_secrets` are in `.bash_tools`, which `.bash_profile` loads for every login shell. So `become claude claude -p "..."` and `become claude gh pr list` have the same tools and credentials as an interactive session. A shell that is neither a login shell nor interactive, such as `sudo -u claude bash -c ...`, has none of them.

The umask, `WORKSPACE` and the container cache variables are set another way as well, so that they hold even then:

- A sudoers file, `/etc/sudoers.d/90-agent-user-<username>`, gives every command that `sudo` runs as the agent umask 007. `become` goes through `sudo`, so this covers it
- The account's GECOS field holds `umask=007`, which `pam_umask` applies on the other login paths, such as `login` or `machinectl`
- `/etc/profile.d/agent-workspace.sh` sets `WORKSPACE` and the Apptainer and Nextflow cache variables for every login shell, such as `sudo -iu claude`. A shell that is not a login shell, such as `sudo -u claude bash -c ...`, gets the umask but none of these

### Setting up credentials for the claude user

`setup-ai-user.sh` copies `.bash_secrets.example` to `~/.bash_secrets` automatically (if not already present). Edit it to fill in your values:

```bash
sudo -u claude nano /agents/home/claude/.bash_secrets
```

The file is sourced on every login. When `GH_TOKEN` is set, `gh auth setup-git` is run automatically to configure git credential helpers.

### Network namespaces

Without a namespace, every user on the VM shares the loopback address and the VM address. One agent can connect to a dev server, a Jupyter kernel or an MCP server that another agent started, and can list them with `ss`. So each agent runs in its own network namespace, with its own loopback.

`setup-ai-user.sh` installs `scripts/agent-netns.sh` as `/usr/local/sbin/agent-netns`, and a systemd unit `agent-netns@<username>` that makes the namespace at boot. Each agent gets a /24 under `10.200.0.0/16`:

```
agent-claude    eth0 10.200.1.2  <->  veth-agent1 10.200.1.1 on the VM
agent-bob       eth0 10.200.2.2  <->  veth-agent2 10.200.2.1 on the VM
```

The VM forwards and masquerades the traffic of the agents. The nftables rules in `/etc/nftables.d/80-agentfilter.nft` drop traffic between agents, drop traffic from an agent to the VM except DNS, and block the cloud metadata endpoint on that path too. `systemd-resolved` answers DNS for the agents on `10.200.0.1`.

`become` enters the namespace when one exists for the user, so `become claude` has the network of the agent. A shell started another way, such as `sudo -iu claude`, has the network of the VM and only the metadata block applies to it.

The agent side is reachable from the VM. To open a dev server that `claude` runs on port 8000:

```bash
curl http://10.200.1.2:8000
```

To manage the namespaces:

```bash
sudo agent-netns status                        # every agent, up or down, with its address
sudo systemctl restart agent-netns@claude      # remake the namespace
sudo systemctl disable --now agent-netns@bob   # remove it, now and at boot
```

`agent-netns down <username>` removes a namespace by hand, but the unit makes it again at the next boot. `remove-ai-user.sh` disables the unit and frees the subnet of the agent in `/etc/slopbot/netns`.

The subnet is `10.200.0.0/16` by default. If that clashes with your network, give `AGENT_NET_PREFIX` to the first run: `sudo AGENT_NET_PREFIX=10.201 ./scripts/setup-ai-user.sh claude`. The value is kept in `/etc/default/agent-netns` and wins after that.

Known limits:

- The agents have IPv4 only.
- If `ufw` is active, its default forward policy is `DROP`, which stops the agents. Set `DEFAULT_FORWARD_POLICY="ACCEPT"` in `/etc/default/ufw`, or add route rules for the agent subnet. The script warns when it sees `ufw` active.
- To let an agent reach a service on the VM, such as a model server, add an accept rule for that port before the final drop in the `agent_input` chain of the base file.

## Security model

The hardening in `setup-ai-user.sh` reduces blast radius *inside* the VM. It does not make the account unescapable — the VM itself is the security boundary. Treat it as disposable and assume the agent could become root inside it.

For additional containment (resource limits, cgroup caps), see the commented-out section at the bottom of `setup-ai-user.sh`.
