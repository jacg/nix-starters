# =============================================================================
# Sandboxed Claude Code as personal, project-agnostic policy.
#
# Everything about what the agent may see and do — mounts, domains,
# credentials, access to the Nix daemon — lives here. A project contributes
# exactly two things, both optional:
#
#   packages   put on the sandbox PATH beside the common tools
#   domains    extra HTTP methods, over the baseline network policy
#
# Even `packages` is a convenience, not a requirement: the sandbox has the
# host Nix daemon and store (allowNix), so the agent can materialise any
# project environment itself with `nix develop -c ...`.
#
# The sandbox PATH is fixed when the sandbox is built (agent-sandbox clears
# the environment with `env -i` at launch), so composition happens here, at
# Nix evaluation time — entering a project dev shell and then launching a
# generic sandbox would NOT carry the project's tools in.
#
# Authentication: log in once, with /login inside the sandbox. Each project
# gets a Claude config directory of its own (see agentClaudeRoot), sharing only
# that login; the host's ~/.claude is never mounted. Do NOT export CLAUDE_CODE_OAUTH_TOKEN: it silently overrides the stored
# credentials and is never refreshed.
#
# See README.md for the three ways to consume this flake.
# =============================================================================
{
  description = "Claude Code in a sandbox: agent policy composable with any project";

  inputs = {
    nixpkgs        .url = "github:nixos/nixpkgs/nixos-26.05";
    flake-utils    .url = "github:numtide/flake-utils";
    agent-sandbox  .url = "github:archie-judd/agent-sandbox.nix";

    # claude-code itself does not come from the nixpkgs pin above: nixpkgs
    # only bumps it at nixpkgs' own pace, which lags Anthropic's releases by
    # however long since this flake's nixpkgs input was last updated. This
    # input tracks Anthropic's npm releases directly (hourly checks, built
    # and smoke-tested, auto-merged) so the sandbox's Claude Code — and the
    # models it knows how to talk to — stays current. The trust given up is
    # small: claude-code is a closed, bundled npm package, so nixpkgs' review
    # of a bump is little more than CI passing, which this input's automation
    # also checks. What it costs is a second party in the supply chain.
    claude-code-nix.url = "github:sadjow/claude-code-nix";
  };

  outputs = { self, nixpkgs, flake-utils, agent-sandbox, claude-code-nix }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ]
      (system:
        let
          pkgs = import nixpkgs { inherit system; };

          # claude-code-nix sets allowUnfree in its own nixpkgs import, so
          # nothing needs doing here for it; this flake's own pkgs above never
          # touches an unfree package.
          claudeCode = claude-code-nix.packages.${system}.default;

          # agent-sandbox's own nixpkgs, exactly as its `lib` output uses.
          sbxPkgs = import agent-sandbox.inputs.nixpkgs { inherit system; };

          # agent-sandbox with three patches. The source is patched rather than
          # anything overridden because neither part takes an argument to
          # replace it. Drop each one if upstream takes it.
          #
          # proxy-git-fetch: git's smart-HTTP fetch is a POST, so under the
          # GET/HEAD floor (see baselineDomains) `git clone https://…` fails
          # on every host. The patch lets through a POST to …/git-upload-pack
          # wherever GET is granted; push (git-receive-pack) stays refused.
          # Proposed elsewhere too: docker/sbx-releases#239.
          #
          # nested-binds-parent-first: upstream emits every read-write dir
          # before every read-only one, so a read-write dir declared inside a
          # read-only one is silently read-only. The patch emits them parent
          # before child, so the deeper declaration wins either way round;
          # read-only still wins where the same path is declared both ways.
          # agentClaudeRoot depends on it.
          #
          # extra-workspaces: AGENT_SANDBOX_EXTRA_WORKSPACES, colon-separated,
          # names directories exposed as the launch directory is: read-write,
          # with the same read-only hooks, config and pointer files in each
          # one's git directory. Linux only; set on darwin it refuses the
          # launch. hostWrapper sets it from --add-dir.
          #
          # extra-binds: AGENT_SANDBOX_EXTRA_BINDS, colon-separated, names
          # directories bound read-write after every declared path, each
          # `host` or `host=sandbox` to show it elsewhere. Linux only, as
          # above. hostWrapper binds each launch's own sessions directory
          # with it, and each --add-dir repository's memory.
          sbx = import (pkgs.applyPatches {
            name    = "agent-sandbox-patched";
            src     = agent-sandbox;
            patches = [
              ./proxy-git-fetch.patch
              ./nested-binds-parent-first.patch
              ./extra-workspaces.patch
              ./extra-binds.patch
            ];
          }) { pkgs = sbxPkgs; };

          # agent-sandbox's commonTools carries git but not jj. Since the
          # sandbox launches with `env -i`, nothing on the host PATH carries
          # in: whatever is not named here is simply absent, and the agent
          # silently falls back to git in a repo where jj is the tool. This is
          # baseline personal policy, not a project's business, so it belongs
          # beside commonTools rather than in the per-project `packages`.
          baselineTools = sbx.commonTools ++ [ pkgs.jujutsu ];

          # Read the whole internet; write nowhere but Anthropic.
          #
          # Documentation lives on hosts no list can enumerate in advance, and
          # confidentiality is not the boundary here: this is for open-source
          # work with no secrets in the tree. So reading is granted outright,
          # and the policy's job is to stop the agent *changing* things. What
          # the floor still denies everywhere unlisted: POST/PUT/PATCH/DELETE,
          # WebSocket upgrades, and a body on a GET or HEAD — so a read stays a
          # read as far as the origin is concerned. No read-only host needs
          # naming here — not github.com, not the nixos.org caches: the floor
          # already said it.
          #
          # Exactly one entry decides each request — the exact host, else the
          # longest matching suffix, else "*", else deny — and entries never
          # merge. So `domains` can only narrow: a project entry is how you
          # gain a *method* on a host, never how you gain the host itself. The
          # proxy warns at startup that "*" is present, naming what it permits;
          # that is expected here.
          baselineDomains = {
            "anthropic.com" = "*";
            "claude.com"    = "*";
            "*"             = [ "GET" "HEAD" ];
          };

          # `nix shell nixpkgs#tool` inside the sandbox resolves `nixpkgs`
          # through the global registry, whose entry is a channel tarball the
          # policy does let through. Pin the ids anyway: resolution then needs
          # no network at all, and the agent gets the nixpkgs this policy pins
          # rather than whatever the channel said this morning.
          #
          # This replaces the global registry only. An entry for the same id in
          # the user registry (~/.config/nix/registry.json, mounted rw) is
          # consulted first and still wins.
          flakeRegistry = pkgs.writeText "agent-flake-registry.json" (builtins.toJSON {
            version = 2;
            flakes  = [
              # No network at all: this tree is already in the store, because
              # this flake was evaluated from it.
              { from = { type = "indirect"; id = "nixpkgs"; };
                to   = { type = "path"; path = nixpkgs.outPath;
                         inherit (nixpkgs) narHash lastModified; }; }

              # The escape hatch, for when the pin is too old. Deliberately a
              # branch and not a revision: a pinned "unstable" is stale by
              # construction, and embedding a second nixpkgs tree would put
              # 205 MiB into the closure of a sandbox that may never use it.
              # Costs a GET on first use, which the allowlist floor serves.
              { from = { type = "indirect"; id = "nixpkgs-unstable"; };
                to   = { type = "github"; owner = "nixos"; repo = "nixpkgs";
                         ref = "nixos-unstable"; }; }
            ];
          });

          # Where sandboxed Claude keeps its state. Never the host's ~/.claude:
          # several files there are commands the host `claude` runs (hooks and
          # the status line in settings.json, mcpServers in .claude.json,
          # plugins, skills), so a sandbox able to write them could plant code
          # that runs outside it. The sandbox logs in separately, to the same
          # account.
          #
          # Nor one directory shared by every project. The same files, plus
          # the shell snapshot the Bash tool sources before every command,
          # would let one project's session plant code or instructions that
          # run in another's. So each project gets a whole config directory of
          # its own:
          #
          #   <root>/.credentials.json     the one login, shared
          #   <root>/by-project/<slug>/    CLAUDE_CONFIG_DIR for one project
          #
          # <slug> is Claude's own name for the git root (else the launch
          # directory), so its memory/ lands in that project's directory even
          # from a subdirectory launch. The session gets its own directory
          # read-write inside the whole root read-only: it can read other
          # projects' history and memory but change nothing of theirs. That
          # nesting needs the nested-binds-parent-first patch above.
          #
          # The login is shared by a hard link from each project directory to
          # the root's file, bound on its own as an rwFile. Claude saves it by
          # renaming a temp file over it; on the bound file that rename fails
          # with EBUSY and Claude falls back to rewriting it in place (tested
          # with claude-code 2.1.280, strace), which writes through the link to
          # every project. Without the separate bind the rename would succeed,
          # break the link, and strand the refreshed token in one project.
          #
          # A shell expression, expanded on the host by hostWrapper.
          agentClaudeRoot = "\${XDG_STATE_HOME:-$HOME/.local/state}/claude-sandboxed";

          # Claude Code's name for a project directory (tested against 2.1.280):
          # every UTF-16 unit outside [A-Za-z0-9] becomes "-"; past 200
          # characters, the first 200, "-", and a Java-style hashCode of the
          # unmodified path in base 36.
          claudeSlug = pkgs.writeScript "claude-project-slug" ''
            #!${sbxPkgs.python3}/bin/python3
            import sys
            path = sys.argv[1]
            raw = path.encode("utf-16-le")
            units = [int.from_bytes(raw[i:i + 2], "little") for i in range(0, len(raw), 2)]
            slug = "".join(chr(u) if chr(u).isascii() and chr(u).isalnum() else "-" for u in units)
            if len(slug) > 200:
                h = 0
                for u in units:
                    h = (31 * h + u) & 0xFFFFFFFF
                h = abs(h - (1 << 32) if h >= 1 << 31 else h)
                digits = "0123456789abcdefghijklmnopqrstuvwxyz"
                b36 = ""
                while True:
                    h, r = divmod(h, 36)
                    b36 = digits[r] + b36
                    if h == 0:
                        break
                slug = slug[:200] + "-" + b36
            print(slug)
          '';

          # Identity is read from the host git config at launch — see `env` in
          # mkClaudeSandboxed — rather than mounted. Mounting it cannot be made
          # to work in general: a dotfile that home-manager links back out of
          # the store is dropped by the launcher without a word ("a symlink is
          # a name, not an access grant"), which is exactly what happens to a
          # jj config kept in a config repo. Reading the value on the host,
          # before the sandbox exists, is indifferent to how anyone's dotfiles
          # are arranged.
          gitBin = "${pkgs.git}/bin/git";

          jjBin = "${pkgs.jujutsu}/bin/jj";

          # What every sandboxed session is told about the sandbox it runs in,
          # whatever the project. Through the launcher rather than memory,
          # which is per project, or CLAUDE.md, which is the user's own and is
          # copied in from the host (see hostWrapper). Its purpose is economy,
          # not enforcement: the policy holds whatever the agent believes, but
          # an agent that does not know it spends tokens rediscovering it.
          sandboxPrompt = pkgs.writeText "agent-sandbox-prompt.md" ''
            # You are running inside a sandbox

            - **Reading is open.** GET and HEAD reach every host. Look up
              documentation, source and issues whenever it helps, without
              asking first.
            - **One POST is allowed: git's fetch.** `git clone`/`fetch` over
              HTTPS POSTs to `…/git-upload-pack`, and the proxy lets exactly
              that through on any host (path *and* git's content type). Every
              other POST, PUT, PATCH or DELETE is refused, git push
              (`…/git-receive-pack`) included.
            - **Never try to change anything outside the sandbox.** No pushes,
              no issues, comments or pull requests, no publishing, no form
              submissions, no API writes. The proxy refuses them anyway, so
              attempting one only burns tokens. When
              a task needs an outside change, prepare it and tell the user what
              to run.
            - **A 403 is not always the proxy.** Many sites refuse requests
              themselves (crates.io without a User-Agent, a storage bucket
              asked for a listing). The proxy's refusal is bare: `403`,
              `Content-Length: 0`, no `Server` header, no body. Anything else
              came from the site. Check with `curl -D -` before concluding the
              sandbox blocked it.
            - **Other projects' Claude history is readable, not writable.**
              Your config directory is `$CLAUDE_CONFIG_DIR`; every project's,
              with its transcripts and memory, is under
              `$AGENT_CLAUDE_ROOT/by-project/`, read-only.
            - **`$CLAUDE_CONFIG_DIR/CLAUDE.md` does not last.** It is a
              read-only copy of the host's, replaced at every launch: an edit
              to it is lost. To change it, write the proposal where the user
              can see it and tell the user.
            - **Nix is available.** You have the host Nix daemon and store, and
              any tool missing from PATH is one `nix shell nixpkgs#<pkg> -c
              <cmd>` away (`nixpkgs` is pinned locally; `nixpkgs-unstable` also
              resolves). Try that before concluding a tool is unavailable or
              working around its absence.
            - **Other repositories come only from launch.** Those given with
              `claude-sandboxed --add-dir <dir>` are writable, with their
              `.git` hooks and config read-only as in the launch repo, and so
              is their memory under `$AGENT_CLAUDE_ROOT/by-project/`.
              `/add-dir` during a session reaches nothing the sandbox has not
              already mounted; when work needs another repository, ask the
              user to relaunch with `--add-dir`.
          '';

          # A project path to a 256-colour index, so that one project's kitty
          # windows and dashboard rows share a colour. Exported as a package
          # for the dashboard. Twelve colours readable on a dark background
          # and told apart at a glance; the path's CRC picks one. Twenty-odd
          # projects share them, so a colour narrows down, the path decides.
          projectColour = pkgs.writeShellApplication {
            name = "project-colour";
            text = ''
              colours=(196 208 226 118 35 44 51 33 99 165 213 180)
              read -r crc _ < <(printf '%s' "''${1:?usage: project-colour <path>}" | cksum)
              echo "''${colours[crc % ''${#colours[@]}]}"
            '';
          };

          # The subscription windows' bars (quota-bars.jq). Exported as a
          # package for the dashboard, which shows them with figures beside.
          quotaBars = pkgs.writeShellApplication {
            name          = "quota-bars";
            runtimeInputs = [ pkgs.jq ];
            text          = ''exec jq -r -f ${./quota-bars.jq}'';
          };

          # The urgencies a conversation can be marked with, most urgent
          # first: the word stored, the label shown, the dashboard's keys,
          # and a ratatui colour name. The entry without a label clears the
          # mark. Exported as a package for the dashboard, so that its keys
          # and colours and those of /urgency and the status line are one.
          urgencyTable = pkgs.writeText "urgency.json" (builtins.readFile ./urgency.json);
          urgencies    = builtins.fromJSON (builtins.readFile ./urgency.json);

          # Two lines, the bars at the right stacked so that they line up:
          #
          #   ~/path · label · next   5h ▀▀▀  37%  1h23m →    14:00 ⚠    12:07
          #   $1.23                   7d ▀▀▀  54% 3d22h →Fri 11:00 ⚠Fri 02:28
          #
          # The launch directory in its project's colour, then the
          # conversation's name (/rename, else Claude's own title), else the
          # start of its id; the dashboard shows the same label. Then the
          # urgency, set with /urgency or in the dashboard, in its colour.
          # Below, the session's
          # cost as Claude estimates it at list price. Where Claude reports
          # the subscription limits, a bar per window with what is left, the
          # time remaining, when it resets and when usage at its pace runs
          # out, as the dashboard shows them (quotaBars). Claude passes the
          # terminal width as COLUMNS.
          #
          # Claude gives the limits only to the status line, so it also passes
          # them on to the dashboard, a file per conversation, which the
          # dashboard merges: sandboxes launched from one directory share
          # $CLAUDE_CONFIG_DIR, and an idle one would overwrite a busy one's
          # figures with its old ones. It runs every 2 s, so it writes only
          # on change, and atomically.
          statusLine = pkgs.writeShellApplication {
            name          = "agent-status-line";
            runtimeInputs = [ pkgs.jq projectColour quotaBars ];
            text = ''
              # Characters, not bytes, for width below; extglob for its
              # pattern.
              export LC_ALL=C.UTF-8
              shopt -s extglob
              input=$(cat)
              # The cost last: read merges a run of tabs, so an empty field
              # before others would shift them.
              IFS=$'\t' read -r dir shown label id cost < <(jq -r '
                .workspace.project_dir as $dir |
                ($dir | if startswith($ENV.HOME) then "~" + .[($ENV.HOME | length):] else . end) as $shown |
                [ $dir, $shown, (.session_name // .session_id[0:8]), .session_id,
                  (.cost.total_cost_usd // empty | (. * 100 | round) as $c |
                   "$\($c / 100 | floor).\("0\($c % 100)" | .[-2:])") ] | @tsv
              ' <<<"$input")
              if limits=$(jq -ce '.rate_limits // empty' <<<"$input"); then
                file=$CLAUDE_CONFIG_DIR/agent-dashboard/rate-limits/$id.json
                if [[ "$(cat "$file" 2>/dev/null)" != "$limits" ]]; then
                  mkdir -p "''${file%/*}"
                  printf '%s\n' "$limits" > "$file.tmp" && mv "$file.tmp" "$file"
                fi
              fi
              urgency=
              if mark=$(cat "$CLAUDE_CONFIG_DIR/agent-dashboard/urgency/$id" 2>/dev/null); then
                IFS=$'\t' read -r urgency sgr < <(jq -r --arg mark "$mark" '
                  .[] | select(.word == $mark and .label) |
                  [ .label, "\({red: 31, yellow: 33, cyan: 36, darkgray: 90}[.colour] // 39)\(if .bold then ";1" else "" end)" ] |
                  @tsv' ${urgencyTable}) || true
              fi

              # Each line's left and right part. Widths count what shows: the
              # characters without the escapes.
              width() { local plain=''${1//$'\033'\[+([0-9;])m/}; echo "''${#plain}"; }
              left=("$(printf '\033[1;38;5;%sm%s\033[0m · %s' "$(project-colour "$dir")" "$shown" "$label")" "$cost")
              if [[ $urgency ]]; then
                left[0]+=$(printf ' · \033[%sm%s\033[0m' "$sgr" "$urgency")
              fi
              # A window: its name, bar and figures, as wide as every other.
              right=()
              while IFS=$'\t' read -r name bar _ figures; do
                right+=("$name $bar $figures")
              done < <(jq -c '.rate_limits // {}' <<<"$input" | quota-bars)

              # 4: the spacing Claude adds around the status line. No line
              # break after the last line, and none for an empty second one.
              for i in 0 1; do
                [[ $i == 0 || ''${left[1]} || ''${right[1]-} ]] || break
                (( i == 0 )) || printf '\n'
                gap=0
                if [[ ''${right[i]-} ]]; then
                  gap=$(( ''${COLUMNS:-0} - 4 - $(width "''${left[i]}") - $(width "''${right[i]}") ))
                  (( gap > 2 )) || gap=2
                fi
                printf '%s%*s%s' "''${left[i]}" "$gap" "" "''${right[i]-}"
              done
            '';
          };

          # `/urgency next` marks the conversation for the dashboard without a
          # model turn: this UserPromptExpansion hook writes the word where
          # the dashboard keeps it (its README, "Urgency") and stops the
          # prompt, so it never reaches Claude; the stop reason is the
          # confirmation. Claude Code shows any stopped
          # prompt as a warning; `continue: false` makes it one line where a
          # block takes two. The hook fires only for a command Claude Code
          # knows, hence urgencyCommand. The session id names a file, so
          # anything but a plain id is refused.
          #
          # Each word also answers to the dashboard's keys for it, a letter
          # and a digit (urgencyTable), since Claude Code completes no
          # command arguments (anthropics/claude-code#100446).
          urgencyUsage = with pkgs.lib;
            "${concatMapStringsSep "|" (u: u.word) urgencies} (or ${concatMapStringsSep " " (u: u.letter) urgencies}, "
            + "${concatMapStringsSep " " (u: u.digit) urgencies})";
          urgencyCases = pkgs.lib.concatMapStrings
            (u: "${u.word}|${u.letter}|${u.digit}) word='${u.word}' ;;\n") urgencies;
          urgencyHook = pkgs.writeShellApplication {
            name          = "agent-urgency";
            runtimeInputs = [ pkgs.jq ];
            text = ''
              input=$(cat)
              id=$(jq -r '.session_id // ""' <<<"$input")
              read -r word extra < <(jq -r '.command_args // ""' <<<"$input") || true
              case $word in
                ${urgencyCases}
                *) word= ;;
              esac
              if [[ -z $word || -n $extra || ! $id =~ ^[A-Za-z0-9-]+$ ]]; then
                message="usage: /urgency ${urgencyUsage}"
              else
                dir=$CLAUDE_CONFIG_DIR/agent-dashboard/urgency
                mkdir -p "$dir"
                printf '%s\n' "$word" > "$dir/$id.tmp" && mv "$dir/$id.tmp" "$dir/$id"
                message="✓ urgency: $word"
              fi
              jq -n --arg reason "$message" '{continue: false, stopReason: $reason}'
            '';
          };

          # Its body reaches Claude only when the hook did not run.
          urgencyCommand = pkgs.writeText "urgency.md" ''
            ---
            description: Set this conversation's urgency in the dashboard
            argument-hint: ${urgencyUsage}
            disable-model-invocation: true
            ---
            The /urgency hook did not run. Tell the user so, and do nothing else.
          '';

          # Settings for every sandboxed session, passed with --settings so
          # that no project directory needs seeding and none can drop them.
          # Many sessions run side by side, each in its own kitty window, so
          # each says which project and conversation it is (statusLine), and
          # rings the bell when it needs input: kitty turns the bell into the
          # window manager's urgency hint, where its default for Claude would
          # be a desktop notification instead. Claude reruns the status line
          # only when the conversation changes, so refreshInterval (seconds)
          # is what shows a /rename straight away. Transcripts are kept for
          # ten years rather than Claude's default 30 days, which deletes them
          # at startup by modification time: the dashboard and /resume read
          # them, and a migrated one keeps its old time and would go at once.
          # 1 is the minimum; there is no "never".
          sandboxSettings = pkgs.writeText "agent-settings.json" (builtins.toJSON {
            cleanupPeriodDays = 3650;
            statusLine = { type = "command"; command = "${statusLine}/bin/agent-status-line";
                           refreshInterval = 2; };
            preferredNotifChannel = "terminal_bell";
            hooks.UserPromptExpansion = [{
              matcher = "urgency";
              hooks   = [{ type = "command"; command = "${urgencyHook}/bin/agent-urgency"; }];
            }];
          });

          # Everything the host must work out before the sandbox exists.
          #
          # Identity. An absent identity would otherwise be handed over as the
          # empty string, which jj takes in silence and every remote later
          # refuses. Fail at launch instead. A wrapper rather than a check
          # inside the env expressions: the launcher evaluates those as
          # `printf '%s' <expr>`, whose exit status is printf's, so a failing
          # `git config` inside a command substitution is swallowed and the
          # empty value sails through.
          #
          # The jj repository. Launched from a subdirectory of a work tree,
          # agent-sandbox binds the work tree root read-only and gives .git
          # back read-write, but knows nothing of .jj, so jj cannot record a
          # single operation. The root bind comes before every declared one,
          # so a rwDirs entry for the root's .jj layers over it; a declared
          # path expands variables but runs no commands, hence AGENT_JJ_DIR.
          #
          # Only where agent-sandbox exposes the work tree root: a colocated
          # repo whose root is git's too, and not the home directory or above
          # it, which agent-sandbox refuses to expose. Anywhere else the agent
          # would see .jj but not the files around the launch directory, and
          # its first snapshot would record them all as deleted. A declared
          # path that does not exist refuses the launch, so the fallback is
          # the launch directory, which is bound read-write already.
          hostWrapper = sandbox:
            pkgs.writeShellScriptBin "claude-sandboxed" ''
              name=$(${gitBin} config user.name  || true)
              mail=$(${gitBin} config user.email || true)
              if [ -z "$name" ] || [ -z "$mail" ]; then
                {
                  echo "claude-sandboxed: no git identity configured on this host."
                  echo
                  echo "  The sandbox gives the agent both its git and its jj identity from"
                  echo "  here, so commits made inside would carry the empty identity: they"
                  echo "  look ordinary in the log, and every remote refuses them."
                  echo
                  echo "    git config --global user.name  'Your Name'"
                  echo "    git config --global user.email 'you@example.com'"
                } >&2
                exit 1
              fi

              AGENT_JJ_DIR=$PWD
              if root=$(${jjBin} root --ignore-working-copy 2>/dev/null) \
                 && [ -e "$root/.git" ] \
                 && [ "$(${gitBin} rev-parse --show-toplevel 2>/dev/null)" = "$root" ]
              then
                case "$HOME/" in
                  "$root"/*) ;;
                  *) AGENT_JJ_DIR=$root/.jj ;;
                esac
              fi
              export AGENT_JJ_DIR

              # Other repositories, from Claude's own --add-dir: the sandbox
              # exposes each as it does the launch directory (see the
              # extra-workspaces patch), and Claude, which gets the arguments
              # unchanged, treats each as a working directory. Parsed as
              # Claude's option parser (commander) does, so the two agree on
              # the list: `--add-dir` takes the next argument whatever it is,
              # and then every following one up to the next option; the
              # `=` form takes exactly one. The variable is set here alone,
              # so an inherited value never adds a directory Claude knows
              # nothing of.
              workspaces=() take= more=
              for arg in "$@"; do
                if [ -n "$take" ]; then
                  workspaces+=("$arg") take= more=1
                  continue
                fi
                case $arg in
                  --)          break ;;
                  --add-dir)   take=1 more= ;;
                  --add-dir=*) workspaces+=("''${arg#--add-dir=}") more= ;;
                  -?*)         more= ;;
                  *)           if [ -n "$more" ]; then workspaces+=("$arg"); fi ;;
                esac
              done
              AGENT_SANDBOX_EXTRA_WORKSPACES=
              for dir in "''${workspaces[@]}"; do
                case $dir in
                  *:*) echo "claude-sandboxed: --add-dir $dir: a path containing ':' cannot be exposed" >&2
                       exit 1 ;;
                  /*)  ;;
                  *)   dir=$PWD/$dir ;;
                esac
                AGENT_SANDBOX_EXTRA_WORKSPACES+=''${AGENT_SANDBOX_EXTRA_WORKSPACES:+:}$dir
              done
              export AGENT_SANDBOX_EXTRA_WORKSPACES

              # See agentClaudeRoot. Everything is created here because a
              # declared path absent on the host refuses the launch.
              AGENT_CLAUDE_ROOT=${agentClaudeRoot}
              project=$(${gitBin} rev-parse --show-toplevel 2>/dev/null) \
                || project=$(pwd -P)
              AGENT_CLAUDE_DIR=$AGENT_CLAUDE_ROOT/by-project/$(${claudeSlug} "$project")
              mkdir -p -m 700 "$AGENT_CLAUDE_ROOT"
              mkdir -p "$AGENT_CLAUDE_DIR"
              export AGENT_CLAUDE_ROOT AGENT_CLAUDE_DIR

              # How this project is launched, for the dashboard to resume one
              # of its conversations in a new terminal: this wrapper, which
              # holds the project's packages, then the options it was given,
              # NUL-separated, in launchers/<slug>. Options only: a bare word
              # may be a prompt, which a resume would send again, so an option's
              # value is kept only in its `=` form, and an option followed by a
              # bare word, perhaps its value, is left out; --add-dir's
              # directories are kept, absolute. Not the options that choose the
              # conversation, and not for a non-interactive run. Under the root, which every
              # sandbox sees read-only: a launcher planted from inside would
              # run on the host. The wrapper is a GC root, launchers/<slug>.root,
              # so that collecting garbage does not remove it; each launch
              # replaces it.
              options=() interactive=1 args=("$@")
              for i in "''${!args[@]}"; do
                arg=''${args[i]} next=''${args[i + 1]---}
                case $arg in
                  --)                                   break ;;
                  -p|--print)                           interactive= ;;
                  -r|-c|--resume|--resume=*|--continue|--fork-session|--session-id|--session-id=*) ;;
                  --add-dir|--add-dir=*)                ;;
                  -?*)                                  case $next in -?*) options+=("$arg") ;; esac ;;
                esac
              done
              IFS=: read -ra extraDirs <<< "$AGENT_SANDBOX_EXTRA_WORKSPACES"
              for dir in "''${extraDirs[@]}"; do
                options+=("--add-dir=$dir")
              done
              if [ -n "$interactive" ]; then
                self=$(realpath -- "$0")
                launchers=$AGENT_CLAUDE_ROOT/launchers
                launcher=$launchers/$(basename -- "$AGENT_CLAUDE_DIR")
                mkdir -p "$launchers"
                tmp=$(mktemp "$launcher.XXXXXX")
                printf '%s\0' "$self" "''${options[@]}" > "$tmp"
                mv -f -- "$tmp" "$launcher"
                ${pkgs.nix}/bin/nix-store --add-root "$launcher.root" --realise "''${self%/bin/*}" >/dev/null \
                  || echo "claude-sandboxed: could not keep $self from garbage collection" >&2
              fi

              # Whether this project's agent input is behind one launched
              # elsewhere. Each project pins the input in its own lock file, so
              # a change to this flake reaches a project only when its input is
              # updated, which is easily forgotten for one not visited in a
              # while. agent-newest holds the commit time and the source of
              # this directory of the newest launched; only a different source
              # counts, as a commit elsewhere in the repository changes the
              # time alone. On a terminal it waits for Enter: Claude clears the
              # screen as it starts.
              built=${toString self.lastModified} source=${./.}
              newest=$AGENT_CLAUDE_ROOT/agent-newest
              read -r newestTime newestSource 2>/dev/null < "$newest" || newestTime=0 newestSource=
              if [ "$built" -gt "$newestTime" ]; then
                tmp=$(mktemp "$newest.XXXXXX")
                echo "$built $source" > "$tmp"
                mv -f -- "$tmp" "$newest"
              elif [ "$built" -lt "$newestTime" ] && [ "$source" != "$newestSource" ]; then
                {
                  echo "claude-sandboxed: this agent flake, of $(date -d "@$built" +%F), is behind one launched"
                  echo "  elsewhere, of $(date -d "@$newestTime" +%F). Launched from a lock, such as a project's"
                  echo "  dev shell, update the lock: nix flake update agent. Resumed from the dashboard,"
                  echo "  which runs the launcher last recorded, launch it from a shell once instead."
                } >&2
                if [ -n "$interactive" ] && [ -t 0 ] && [ -t 2 ]; then
                  read -rp "Enter to go on, C-c to stop. " _
                fi
              fi

              # The shared login. The root is read-only to every sandbox, so
              # nothing inside can have replaced this file; the project's link
              # to it is another matter, and is remade whenever it is not the
              # same file (rm first, so a planted symlink or directory cannot
              # redirect it). Empty until the first /login, which is how Claude
              # reads a missing login.
              credentials=$AGENT_CLAUDE_ROOT/.credentials.json
              if [ -L "$credentials" ]; then
                echo "claude-sandboxed: $credentials is a symlink; refusing to launch" >&2
                exit 1
              fi
              [ -e "$credentials" ] || (umask 077 && : > "$credentials")
              if ! [ "$AGENT_CLAUDE_DIR/.credentials.json" -ef "$credentials" ]; then
                rm -rf -- "$AGENT_CLAUDE_DIR/.credentials.json"
                ln -- "$credentials" "$AGENT_CLAUDE_DIR/.credentials.json"
              fi

              # The sandbox can write this directory, so anything but a regular
              # file here is removed rather than written through: a planted
              # symlink would turn the writes below into host writes.
              claudeJson=$AGENT_CLAUDE_DIR/.claude.json
              if [ -L "$claudeJson" ] || { [ -e "$claudeJson" ] && ! [ -f "$claudeJson" ]; }; then
                rm -rf -- "$claudeJson"
              fi

              # Onboarding done, once per project directory rather than once
              # per project: the wizard only chooses a theme. Tested: these two
              # keys skip it, and Claude fills in the rest itself.
              if ! [ -e "$claudeJson" ]; then
                echo '{"hasCompletedOnboarding":true,"lastOnboardingVersion":"${claudeCode.version}"}' \
                  > "$claudeJson"
              fi

              # Ring the bell (see sandboxSettings) seconds after a turn ends,
              # not after Claude's default minute. This key is read only from
              # .claude.json, not from settings, hence here and at every launch.
              # Rewritten only when it differs, through a new file renamed
              # into place; left alone if the file is not valid JSON.
              idleMs=5000
              if ! ${pkgs.jq}/bin/jq -e ".messageIdleNotifThresholdMs == $idleMs" "$claudeJson" >/dev/null 2>&1; then
                tmp=$(mktemp "$claudeJson.XXXXXX")
                if ${pkgs.jq}/bin/jq ".messageIdleNotifThresholdMs = $idleMs" "$claudeJson" > "$tmp"
                then mv -f -- "$tmp" "$claudeJson"
                else rm -f -- "$tmp"
                fi
              fi

              # The host's personal CLAUDE.md applies in the sandbox too, one
              # way: copied afresh at every launch, so edits made inside do not
              # stick. Removed first, because the sandbox can write this
              # directory: a symlink planted in its place would otherwise turn
              # the copy into a host write wherever it points. Read-only, so
              # an agent's edit fails instead of seeming saved (sandboxPrompt
              # says so too).
              hostMemory=''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md
              rm -rf -- "$AGENT_CLAUDE_DIR/CLAUDE.md"
              if [ -f "$hostMemory" ]; then
                cp -- "$hostMemory" "$AGENT_CLAUDE_DIR/CLAUDE.md"
                chmod a-w -- "$AGENT_CLAUDE_DIR/CLAUDE.md"
              fi

              # The /urgency command (see urgencyHook), linked afresh at every
              # launch beside the project's own commands. A commands entry that
              # is not a real directory is removed first, for the reason above.
              commands=$AGENT_CLAUDE_DIR/commands
              if [ -L "$commands" ] || { [ -e "$commands" ] && ! [ -d "$commands" ]; }; then
                rm -rf -- "$commands"
              fi
              mkdir -p "$commands"
              rm -rf -- "$commands/urgency.md"
              ln -s ${urgencyCommand} "$commands/urgency.md"

              # Claude Code names its session file by pid alone, and every
              # sandbox's Claude is pid 2, so sandboxes launched from one
              # directory, sharing $AGENT_CLAUDE_DIR, would overwrite one
              # another's sessions/2.json, which the dashboard reads for live
              # state. Each launch gets a directory of its own under sessions/,
              # bound over sessions/ inside (extra-binds above), and removed
              # when the session ends; one left behind by a kill does no harm.
              # Resolved, as the patch refuses a bind that lands through a
              # symlink; a sessions entry that is not a real directory is
              # removed first, as commands above.
              sessions=$(realpath -- "$AGENT_CLAUDE_DIR")/sessions
              if [ -L "$sessions" ] || { [ -e "$sessions" ] && ! [ -d "$sessions" ]; }; then
                rm -rf -- "$sessions"
              fi
              mkdir -p "$sessions"
              launchSessions=$(mktemp -d "$sessions/launch.XXXXXX")
              AGENT_SANDBOX_EXTRA_BINDS=$launchSessions=$sessions

              # Each --add-dir repository's memory, writable inside the
              # read-only root, so that work spanning repositories can keep
              # each one's notes. Named as the launch project's is; made and
              # resolved as sessions above, each level below the project's
              # directory being one its own sessions can replace.
              for dir in "''${extraDirs[@]}"; do
                [ -d "$dir" ] || continue
                other=$(${gitBin} -C "$dir" rev-parse --show-toplevel 2>/dev/null) \
                  || other=$(realpath -- "$dir")
                slug=$(${claudeSlug} "$other")
                [ "$AGENT_CLAUDE_ROOT/by-project/$slug" = "$AGENT_CLAUDE_DIR" ] && continue
                memory=$(realpath -- "$AGENT_CLAUDE_ROOT")/by-project/$slug
                mkdir -p "$memory"
                for level in projects "$slug" memory; do
                  memory=$memory/$level
                  if [ -L "$memory" ] || { [ -e "$memory" ] && ! [ -d "$memory" ]; }; then
                    rm -rf -- "$memory"
                  fi
                  mkdir -p "$memory"
                done
                AGENT_SANDBOX_EXTRA_BINDS+=:$memory=$memory
              done
              export AGENT_SANDBOX_EXTRA_BINDS
              trap 'rm -rf -- "$launchSessions"' EXIT
              trap 'exit 129' HUP
              trap 'exit 130' INT
              trap 'exit 143' TERM

              ${sandbox}/bin/claude-sandboxed \
                --append-system-prompt-file ${sandboxPrompt} \
                --settings ${sandboxSettings} "$@"
            '';

          mkClaudeSandboxed =
            { packages     ? [ ]    # on the sandbox PATH, beside sbx.commonTools
            , domains      ? { }    # merged over baselineDomains
            , unrestricted ? false  # every method everywhere; see baselineDomains
            }:
            hostWrapper (sbx.mkSandbox {
              pkg              = claudeCode;
              binName          = "claude";
              outName          = "claude-sandboxed";
              allowedPackages  = baselineTools ++ packages;
              # The agent must test in exactly the environment humans test in:
              # give it the host Nix daemon and store so it can run
              # `nix develop -c ...`.
              allowNix         = true;
              allowUnixSockets = true;   # required by allowNix (daemon socket)
              rwDirs = [
                "$AGENT_CLAUDE_DIR"       # see agentClaudeRoot above
                "$HOME/.cache/nix"       # nix client state; without these every
                "$HOME/.config/nix"       # launch re-fetches the flake registry
                "$HOME/.local/share/nix"
                "$AGENT_JJ_DIR"           # see hostWrapper above
              ];
              # No identity files here: identity arrives through `env` below.
              # Mounting it was both fragile and hostile to anyone else — a
              # declared path absent on the host refuses the launch, so the
              # previous "$HOME/.config/git/config" entry quietly required
              # every user of this flake to keep git config at exactly that
              # path, and the jj entry beside it never bound at all.
              roFiles = [
                "/etc/nix/nix.conf"             # inherit host nix config (flakes, caches)
              ];
              # Every project's Claude state readable, the session's own
              # writable inside it (rwDirs above), and the shared login bound
              # on its own so that saving it writes through the hard link. See
              # agentClaudeRoot.
              roDirs  = [ "$AGENT_CLAUDE_ROOT" ];
              rwFiles = [ "$AGENT_CLAUDE_DIR/.credentials.json" ];
              env = {
                CLAUDE_CONFIG_DIR = "$AGENT_CLAUDE_DIR";                 # see agentClaudeRoot above
                AGENT_CLAUDE_ROOT = "$AGENT_CLAUDE_ROOT";                # named in sandboxPrompt
                # A repository named with --add-dir (see hostWrapper) brings
                # its own CLAUDE.md, as the launch directory's does.
                CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD = "1";
                # Overrides this one setting; /etc/nix/nix.conf, bound in
                # roFiles, still supplies the rest.
                NIX_CONFIG        = "flake-registry = ${flakeRegistry}"; # see flakeRegistry above
                # The host's time zone, for times the status line shows: the
                # sandbox has no /etc/localtime, nor /etc/zoneinfo for a TZ
                # the host names.
                TZ                = "\${TZ:-:$(realpath /etc/localtime 2>/dev/null)}";
                TZDIR             = "${pkgs.tzdata}/share/zoneinfo";

                # Identity, read from the host git config as the sandbox
                # launches; hostWrapper has already refused the launch if
                # either is empty.
                #
                # Do not add quotes of your own. Each value is evaluated as
                # `printf '%s' <expr>`, which would word-split a bare
                # substitution and render "Ada Lovelace" as "AdaLovelace" —
                # but the generated env file already emits every value as a
                # quoted string, so the splitting cannot happen, and an extra
                # pair lands *inside* the value as literal `"` characters.
                #
                # jj does not read git's config, so it must be told separately.
                JJ_USER            = "$(${gitBin} config user.name)";
                JJ_EMAIL           = "$(${gitBin} config user.email)";

                # GIT_CONFIG_* rather than GIT_AUTHOR_*: this form is visible
                # to `git config`, so anything that reads identity that way
                # sees it too, and it covers committer as well as author.
                GIT_CONFIG_COUNT   = "2";
                GIT_CONFIG_KEY_0   = "user.name";
                GIT_CONFIG_VALUE_0 = "$(${gitBin} config user.name)";
                GIT_CONFIG_KEY_1   = "user.email";
                GIT_CONFIG_VALUE_1 = "$(${gitBin} config user.email)";
              };
              allowedDomains = if unrestricted
                               then { "*" = "*"; }
                               else baselineDomains // domains;
            });

          loginHint = ''
            if [ -s "${agentClaudeRoot}/.credentials.json" ]
            then echo "Run: claude-sandboxed --dangerously-skip-permissions"
            else echo "Not logged in. Run: claude-sandboxed --dangerously-skip-permissions, then /login inside it (once)"
            fi
          '';

          # A dev shell holding the sandboxed agent and the same packages on
          # the host side.
          # `shell` is merged into the mkShell arguments (extra env vars, name,
          # ...) and overrides them, except shellHook, which is appended to the
          # standard one. Do not pass `packages` through `shell`: it would
          # replace the sandbox itself.
          mkAgentShell =
            { packages     ? [ ]
            , domains      ? { }
            , unrestricted ? false
            , shell        ? { }
            }:
            pkgs.mkShell ({
              name     = "claude-agent";
              packages = packages ++ [
                (mkClaudeSandboxed { inherit packages domains unrestricted; })
              ];
              shellHook = loginHint + (shell.shellHook or "");
            } // builtins.removeAttrs shell [ "shellHook" ]);
        in
          {
            lib = { inherit mkClaudeSandboxed mkAgentShell; };

            # For repositories that carry no Nix at all: from the project root,
            # `nix run <this-flake>#claude-sandboxed -- --dangerously-skip-permissions`.
            # No project packages on the PATH, but allowNix lets the agent run
            # `nix develop -c ...` or `nix shell nixpkgs#tool` as needed.
            packages.claude-sandboxed = mkClaudeSandboxed { };
            packages.default          = mkClaudeSandboxed { };
            packages.project-colour   = projectColour;
            packages.quota-bars       = quotaBars;
            packages.urgency-table    = urgencyTable;

            # `nix develop <this-flake>`: the generic agent shell, ditto.
            devShells.default = mkAgentShell { };
          }
      );
}
