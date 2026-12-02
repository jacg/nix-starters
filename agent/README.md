# Sandboxed Claude Code, as a reusable flake

Personal agent policy — what Claude Code may see and do — separated from any
project, and shipped as a flake input so the decisions are made once rather
than per project. The sandbox itself, bubblewrap and a filtering proxy, is
[agent-sandbox.nix](https://github.com/archie-judd/agent-sandbox.nix); this
flake fixes a policy over it, and patches it where the policy needs more than
it offers (the patches and their reasons are in `flake.nix`). Linux only.

**Threat model.** It protects the host and the outside world *from the agent*:
which directories it can write, which remote state it can change. It does not
try to keep your data in; it is meant for open-source work with no secrets in
the tree. The agent can read everything you hand it, its own credentials
included.

## What the agent can touch

- **Write:** the launch directory; its repository's `.git` and `.jj`, except
  hooks, config and the pointer files agent-sandbox protects; any repository
  named with `--add-dir`, protected the same way; its own project's Claude
  config directory; Nix's per-user state (`~/.cache/nix`, `~/.config/nix`,
  `~/.local/share/nix`).
- **Read, besides:** every project's Claude directory, the Nix store and
  daemon, `/etc/nix/nix.conf`, and, launched from a subdirectory of a git
  repository, the whole work tree. Outside git, nothing above the launch
  directory.
- **Network:** GET and HEAD to every host, and git's fetch (a POST to
  `…/git-upload-pack`); everything to Anthropic. All other writes are refused
  unless a project grants them through `domains`.
- **Not at all:** your host `~/.claude`. The sandbox logs in separately, so a
  session cannot plant hooks or settings that run in your host `claude`.

A subdirectory launch confines writes, not reads, and jj there can commit but
not rewrite files above the launch directory; launch from the root for that.

## Three ways to run it

**1. Your own Nix project.** One input and one dev shell:

```nix
inputs.agent.url = "github:jacg/nix-starters?dir=agent";

devShells.agent = agent.lib.${system}.mkAgentShell {
  packages = projectPackages;          # on the sandbox PATH
  domains  = { "crates.io" = "*"; };   # writes; reading needs no entry
  shell    = { shellHook = ''export PS1="agent> "''; };
};
```

**2. A project you share with people who use neither Nix nor agents.** The
same flake, kept outside that repository, e.g.
`~/.config/agent-shells/<project>/flake.nix`, entered from the checkout with
`nix develop ~/.config/agent-shells/<project>`. Nothing enters the shared
repository.

**3. Ad hoc, anywhere.** From the project root:

```sh
nix run 'github:jacg/nix-starters?dir=agent#claude-sandboxed' -- --dangerously-skip-permissions
```

Without `packages`, the agent still has the host Nix daemon, so it runs
`nix develop -c …` or `nix shell nixpkgs#tool` for what it needs. The sandbox
clears the environment at launch, so tools from a dev shell you launch it in
do not carry over: they must be given as `packages`.

Inside, `nixpkgs` resolves to this flake's own pin, with no network;
`nixpkgs-unstable` to the current branch. `claude-code` comes from
[claude-code-nix](https://github.com/sadjow/claude-code-nix), which follows
Anthropic's releases within hours; update it with
`nix flake update claude-code-nix --flake ./agent`.

## Requirements and first launch

- A git `user.name` and `user.email` on the host. The agent commits with
  that identity, and the launcher refuses to start without one.
- Log in once: launch, then `/login`. The login is shared by every project.
- Claude asks once per project whether you trust the folder.

## More than one repository

```sh
claude-sandboxed --add-dir ../other-repo
```

Each named repository is exposed as the launch directory is, and its memory
is writable too. Directories are fixed at launch: `/add-dir` inside a session
reaches nothing the sandbox has not mounted. Name a repository's root for jj
to work in it. The home directory, anything above it, and paths containing
`:` are refused.

## Where its state lives

```
${XDG_STATE_HOME:-~/.local/state}/claude-sandboxed/
  .credentials.json       the one login
  by-project/<slug>/      one project's CLAUDE_CONFIG_DIR
  launchers/<slug>        how the project was last launched, for resuming
  agent-newest            the newest agent flake launched
```

A session can read every project's directory and write only its own. Your
host `CLAUDE.md` is copied in, read-only, at every launch. A launch from a
flake older than one launched elsewhere says so before starting.

Never export `CLAUDE_CODE_OAUTH_TOKEN`: it overrides the stored login, is
never refreshed, and the sandbox inherits it from the launching shell.

## Status line, bell and urgency

- **Status line:** the project, the conversation's name and urgency, the
  session's estimated cost, and bars for the five-hour and seven-day usage
  windows against the time passed in each.
- **Bell:** a session that needs input, or finished a turn 5 s ago, rings
  the terminal bell; kitty turns it into the window's urgency hint.
- **`/urgency next`** (or `right-now`, `now`, `someday`, `done`, `clear`)
  marks the conversation without a model turn. The words are listed in
  `urgency.json`.

For other tools, such as a dashboard, the status line writes the usage
limits to `$CLAUDE_CONFIG_DIR/agent-dashboard/rate-limits/<session>.json`,
and `/urgency` its mark to `…/agent-dashboard/urgency/<session>`.

## Arguments

Both `mkAgentShell` and `mkClaudeSandboxed` take:

| | |
| --- | --- |
| `packages` | On the sandbox PATH beside agent-sandbox's `commonTools` and jj (and, for `mkAgentShell`, in the dev shell). |
| `domains` | Merged over the baseline policy. One entry decides each request: the exact host, else the longest matching suffix, else `"*"`. So an entry grants *methods* on a host, and `github.com` covers every `*.github.com`. |
| `unrestricted` | Every method on every host. For finding out what a workflow needs, from `proxy.log`, not for routine use. |

`mkAgentShell` also takes `shell`, merged into the `mkShell` arguments, its
`shellHook` appended. Do not pass `packages` through `shell`: it would replace
the sandbox.

Nix substitutions and fetches run in the host daemon, outside the policy.

## What the flake exposes

- `lib.mkAgentShell`, `lib.mkClaudeSandboxed`: above.
- `packages.claude-sandboxed` (also `default`): the generic sandbox of way 3.
- `devShells.default`: `mkAgentShell { }`.
- `packages.project-colour`, `packages.quota-bars`, `packages.urgency-table`:
  the status line's project colour, usage bars and urgencies, for other tools
  to show the same.
