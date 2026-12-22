# Architecture

## 1. Design goals and central ideas

The problem `sshcomm` sets out to solve has three parts:

- We want to use the convenient "Tcl-to-Tcl remote scripting" provided by `comm` (tcllib).
- But `comm`'s raw TCP connection is **plaintext and unauthenticated**, so it cannot be used across the Internet.
- We do **not want to pre-install any agent** on the remote host (we want to assume only `tclsh`).

These three concerns are addressed by the following three mechanisms.

1. **Tunneling via SSH port forwarding**
   `ssh -L lport:localhost:rport` forwards the local `lport` to the remote `rport`, and
   `comm`'s TCP traffic is routed through this tunnel. Encryption and authentication are delegated to SSH.

2. **Bootstrapping via code shipping**
   The local side serializes its own namespace (procs / variables / ensembles) into Tcl source
   (`::sshcomm::definition`), then feeds it into the remote `tclsh` over SSH's stdin to reconstruct it there.
   If `comm` is not present on the remote, `comm` itself is shipped over the same way.

3. **Connection authentication via cookie**
   Other processes on the remote could also connect to the forwarded `rport`.
   To prevent that, a one-time cookie is pre-registered over the already-established SSH control channel,
   and a connection is only accepted once that cookie is sent immediately after the forward socket is opened.

## 2. Namespace layout

```
::sshcomm                     Core API, connection pool, configuration, logging, utilities
  ::sshcomm::connection       (snit::type) Local-side connection object
  ::sshcomm::remote           Server code that runs on the remote (shipped via definition)
  ::sshcomm::client           deprecated API (create)
  ::sshcomm::utils            General-purpose utilities (utils.tcl / plugin) [active]
  ::sshcomm::git-ssh-proxy    GIT_SSH proxy generation (git-ssh-proxy.tcl / plugin) [near-deprecated]
::host-setup                  Declarative configuration-management DSL (hostsetup.tcl / plugin) [deprecated]
```

> For the positioning of `git-ssh-proxy` (near-deprecated) and `host-setup` (deprecated), see
> [plugins-and-hostsetup.md](plugins-and-hostsetup.md).

`::sshcomm::remote` **also exists as a definition inside the local process**, but the copy that actually
runs as the "server" is the one shipped to and reconstructed inside the remote `tclsh`. This is the key
point to understanding this library.

## 3. The two-channel model

Each connection has two kinds of channels with different characteristics.

### (a) Control channel — `mySSH`
- Concretely, this is the **stdin/stdout pipe of the SSH process** opened with `open [list | ssh ... tclsh] w+`
  (`sshcomm.tcl:298`).
- Used for:
  - The "poor man's RPC" of the initial handshake (`remote eval`, `sshcomm.tcl:321`)
  - Code shipping (`remote redefine` / `remote setup`)
  - Cookie registration (`remote eval [cookie-add ...]` from `forward new`)
  - Receiving keepalive lines and remote output (`remote readable`, `sshcomm.tcl:484`)
- On the remote side, `::sshcomm::remote::control` (`sshcomm.tcl:869`) watches stdin via `fileevent` and
  evaluates each complete Tcl command it receives with `uplevel #0`.

### (b) comm channel — the forwarded TCP socket
- The actual `comm` connection, created over the tunnel set up by `ssh -L`.
- A new socket is opened on every `comm new` (multiple `comm` connections can be multiplexed over a single SSH).
- This is where `comm::comm send` traffic flows.

> Division of labor: the control channel handles "meta instructions and authentication", while the comm
> channel carries "the actual RPC payload".

> **Socketizing the control channel (implemented, opt-in)**: In the default `pipe` mode the control channel
> occupies SSH's stdin/stdout pipe, so the application cannot freely use the remote's stdout/stderr.
> When `-control-channel socket` is specified, the control channel is **handed off** to a dedicated forward
> socket with cookie authentication (`accept__control`) right after `connect` completes; stdin is then
> detached, freeing the pipe for the application's stdout. From then on, control RPCs are sent and received
> using per-seq `vwait` plus demux (`control-readable`).
> For design details and open issues, see [improvement-notes.md](todo/improvement-notes.md) §0.

## 4. Connection establishment sequence

`connection connect` (`sshcomm.tcl:238`) consists of the following three stages.

### 4.1 `remote open` (`sshcomm.tcl:248`)

1. **Find a free remote port**: If `rport` is unspecified, `probe-remote-port` (`sshcomm.tcl:500`)
   launches `ssh ... tclsh` once and runs free-port detection on the remote using `socket -server ... 0`
   (`probe-port`, `sshcomm.tcl:130`) to obtain `rport`.
   It then waits via `after` for `-wait-after-probe` (default 150ms) (`XXX: event loop`).
2. **Find a free local port**: If `lport` is unspecified / 0, obtain one with `::sshcomm::probe-port`.
3. **Assemble the ssh command**:
   ```
   set cmd [$self sshcmd {*}[$self forwarder] {*}$options(-ssh-args) {*}$host]
   ```
   - `forwarder` = `-L localhost:lport:localhost:rport -o ExitOnForwardFailure=yes` (see 4.4)
   - `-ssh-args` is inserted between the forwarder and the host (added in this branch, `15-ssh-args`)
   - With `-ssh-verbose`, `-v` is inserted right after `ssh`
4. **Add environment / sudo**: `-env` (and `-env-lang`) add `env NAME=value...`; with `-sudo`, either
   `-sudo-askpass-path` (external helper → `sudo -A`) or `-sudo-askpass-command` (Tcl callback → `sudo -S`),
   and the variables go to sudo itself (`sudo -A NAME=value... tclsh`, §14).
5. **Open the pipe**: `set mySSH [open [list | {*}$cmd] w+]`, configured to line buffering and UTF-8.
   The first line sent makes the remote `stdin` / `stdout` / `stderr` UTF-8 too (§14).
6. When using sudo via `-S` (askpass-command), wait for the `[sudo]` prompt with `remote expect` and
   send the password (`XXX: This can block`).

### 4.2 `remote prereq` (`sshcomm.tcl:383`)

1. Sanity check that `remote eval {list ok}` returns `"ok"`.
2. Try `package require comm` on the remote.
   - Success → `myRemoteHasOwnComm = yes`
   - Failure → ship `comm` itself via `::sshcomm::definition ::comm`, then `package provide` it and
     re-run `package require comm` (`myRemoteHasOwnComm = no`).

### 4.3 `remote setup` (`sshcomm.tcl:397`)

1. Configure the remote's stdout/stderr to line buffering.
2. `remote redefine` → `current-definition` (`sshcomm.tcl:375`) generates the definitions for the
   `::sshcomm` namespace plus plugin namespaces, and ships them via `remote eval`.
3. Start `::sshcomm::remote::setup $rport ...` on the remote (described below).
4. Confirm that the return value is `"OK port $rport"`.
5. On the local side, set `fileevent $mySSH readable [list $self remote readable]`, putting the control
   channel into asynchronous receive mode.

### 4.4 When a port is taken in the meantime

The ports of the forwards are found by probing (`probe-port`, `probe-remote-ports`) and bound a moment
later, after the ssh authentication. In between, the port number belongs to nobody.

- **The forwards name their bind address** (`-L localhost:lport:...`, `-R localhost:askpass-rport:...`).
  Without one, ssh (`-L`) and sshd (`-R`) try both `127.0.0.1` and `::1` and are content when *either*
  can be bound. With somebody else on `127.0.0.1:PORT`, the forward would then live on `[::1]:PORT`
  only, and whoever connects to `127.0.0.1` (the local side with the comm cookie, the askpass helper
  with its cookie) would talk to that somebody.
- **`-o ExitOnForwardFailure=yes` is always given** (unix). A forward that cannot be bound makes ssh
  exit before the remote command is started, so no cookie is sent anywhere.
- **`connect` retries** (`connect-handshake`, at most `-connect-retries` times, default 2). It
  recognises the failure from what ssh wrote to its stderr (`::sshcomm::forward-failure`) after ssh
  ended before the handshake, and probes a fresh port for the forward concerned. The remote server
  failing to listen on `-rport` takes the same path: `remote::setup` answers `ERROR listen ...`
  instead of leaving the local side waiting.
- When the retries run out the error says which port was taken, with errorCode `SSHCOMM PORT kind...`.
  Any other early end of ssh is not retried; its error message now carries what ssh said.
- Limitation: with `-ssh-verbose` (or `-debug`) and without `-remote-stderr channel`, ssh writes
  straight to the local stderr, so sshcomm cannot read the reason and does not retry. The connection
  still fails safely.
- plink (Windows) has no `ExitOnForwardFailure`; there only the bind address applies.

## 5. Structure of the remote-side server (`::sshcomm::remote`)

The server part that runs inside the shipped-to remote `tclsh`.

- **`setup port args`** (`sshcomm.tcl:752`):
  Destroys and recreates `comm::comm`, starts the server with `socket -server accept $port`, registers a
  30-second `keepalive` and a `control` fileevent on stdin, prints `"OK port $port"`, and finally enters
  the event loop with `vwait forever` so that it **does not read directly from stdin**.
- **`accept sock addr port`** (`sshcomm.tcl:773`):
  Inspects the source address with `peer-allowed`; anything other than loopback (`127.*`, `::1`) or an
  address the server was explicitly bound to is counted in `attackers` and closed immediately
  (`note-attacker`; the table is dropped past 1000 keys, so it cannot grow without bound).
  The listen address comes from `-listen-addr`. The local side passes its `-localhost` (`127.0.0.1`) by
  default, so the server listens on loopback only, not on every interface. `-listen-addr *` restores the
  old listen-everywhere behavior; the source-address check still applies then. Receives the first line as the cookie and validates/consumes it with `cookie-del`
  (`sshcomm.tcl:834`). Dispatches to the `accept__$kind` handler according to the cookie's `kind`.
  - `accept__comm` (`sshcomm.tcl:819`): connects the existing socket to `comm`'s machinery via
    `::comm::comm new $sock` plus `::comm::commIncoming`.
  - `accept__raw` (`sshcomm.tcl:814`): just returns the socket identifier (a raw socket for `rchan`).
- **`cookie-add` / `cookie-del`** (`sshcomm.tcl:828` / `827`): register, validate, and delete one-time cookies.
- **`keepalive msec`** (`sshcomm.tcl:864`): periodically prints `pid/timestamp` to stdout (connection keepalive / liveness).
- **`control fh`** (`sshcomm.tcl:869`): evaluates the **complete Tcl command** received from stdin with
  `uplevel #0`. This is the entry point for control-channel RPC.

## 6. The cookie-authentication flow (`forward new`)

How `forward new spec` (`sshcomm.tcl:417`) establishes a single forwarded connection:

1. **Generate a cookie**: `[clock seconds].[rand]`.
2. **Register it**: via the already-established control channel, `remote eval [cookie-add $cookie $spec]`.
   `spec` is the connection kind (`comm` or `raw`).
3. **Open the forward socket**: `socket $localhost $lport` (→ forwarded to remote `rport`).
4. **Send the cookie**: send the cookie as the socket's first line. Without it, the remote rejects the connection.

The remote `accept` side validates this cookie and passes it to the handler for the appropriate kind (see Section 5).

## 7. Creating the comm channel (`comm new`)

`comm new` (`sshcomm.tcl:437`):

1. `forward new comm` obtains a cookie-authenticated forward socket.
2. `comm init sock` (`sshcomm.tcl:448`) **manually reproduces `comm`'s connection establishment**:
   - `::comm::comm new $sock`
   - Assigns a comm id as `[list $myLastCommID $host]`
   - Calls `::comm::commNewConn` and writes `offerVers`/`port`/`defVers` to the socket
     (performing, on the already-open tunnel socket, the handshake that `comm` normally does via its own
     connect/listen).
3. For convenience, defines `proc ::$cid args "comm::comm send [list $cid] \$args"`
   (the `$cid command args...` sugar syntax; the code carries a `# Too much?` comment).

`comm forget` (`sshcomm.tcl:467`) does `comm shutdown` plus cleanup to avoid socket-name collisions.

## 8. Code shipping (`::sshcomm::definition`)

The core mechanism that serializes the local namespace tree into **re-evaluatable Tcl source**.

- `definition-of-proc proc` (`sshcomm.tcl:662`): reconstructs the `proc` definition as a string from
  `info args` / `info default` / `info body`.
- `definition {ns args}` (`sshcomm.tcl:674`): for the given namespace (and any additional namespaces),
  concatenates the following into one large script and returns it:
  - `namespace eval ... {}` for ancestor namespaces (`namespace-ancestry`, `sshcomm.tcl:723`)
  - all `proc` definitions underneath
  - all variables (arrays as `array set`, scalars as `set`)
  - `namespace export` patterns
  - `namespace ensemble` (if present, reconstructs `namespace ensemble create`; `-parameters` is conditionally stripped because it is unsupported on 8.5)
  - child namespaces, expanded **recursively**

This makes it possible to reproduce all of `::sshcomm` (plus namespaces passed via `-plugins`, and `::comm`
if needed) on the remote. `current-definition` (`sshcomm.tcl:375`) weaves in `-plugins` and calls this.

> The `definition` mechanism itself (shipping `::sshcomm` / `::comm`) is core and **active**, but
> **using `-plugins` to ship arbitrary additional plugins is experimental** (no real-world use in ~10 years,
> exempt from tests). For details, see [plugins-and-hostsetup.md](plugins-and-hostsetup.md) §1.

## 9. rchan (remote channel) — experimental feature

An experimental feature that streams the contents of a remote file/channel to the local side
(from `sshcomm.tcl:618` onward, defined separately via `snit::method`).

- **`rchan socketpair`** (`sshcomm.tcl:649`): creates a raw socket pair via `forward new raw` and returns
  `(localSock, remoteSock)`.
- **`rchan reader cid script`** (`sshcomm.tcl:628`): runs `script` on the remote to obtain a channel, then
  feeds it into the socket pair with `chan copy`. On completion, cleans up with `::sshcomm::close-all`.
- **`rchan open cid fileName`** (`sshcomm.tcl:618`): opens a remote file and returns it for reading
  (currently only `access=r` is supported).

## 10. sshcmd platform abstraction

The actual ssh command line to launch is assembled by `sshcmd` (`sshcomm.tcl:514`). If `-sshcmd` is not
specified explicitly, it dispatches to a platform-specific method according to `-sshcmd-platform`
(default is `tcl_platform(platform)`).

| Method | Status | Use | Skeleton of generated example |
|---|---|---|---|
| `unix sshcmd` (`:534`) | active | Ordinary `ssh` | `ssh [-ssh-options] -o StrictHostKeyChecking=... -T (-Y|-x) [-p port] {prefix} host` |
| `windows sshcmd` (`:561`) | **active (important)** | PuTTY `plink` | `plink [-P port] {prefix} host` |
| `gcloud sshcmd` (`:574`) | **experimental** | `gcloud compute ssh` | `gcloud compute ssh {platform-opts} host -- {opts}` |

> `windows sshcmd` lacks test coverage but has been used for years and is important. `gcloud sshcmd` is
> almost entirely unused and **experimental (exempt from tests)**. The code also marks it `# EXPERIMENTAL`.
> See the legend in [README.md](../README.md).

Related options:

- `-prefer-git-ssh` (default yes): if `$::env(GIT_SSH)` exists, use it instead of `ssh`/`gcloud`.
- `-strict-host-key-checking` (default yes) → `-o StrictHostKeyChecking=...`
- `-forwardx11` (default yes) + `$DISPLAY` set → `-Y` (gcloud uses `-X`); when disabled, `-x`
- `-ssh-options`: additional options inserted right after `ssh` / `gcloud` (e.g. `ssh -v`)
- `-sshcmd-platform-options` [experimental]: arguments to the platform command itself
  (e.g. `gcloud compute ssh --tunnel-through-iap`). Added for `gcloud sshcmd`; almost entirely unused, exempt from tests.
- `parse-host-port` (`sshcomm.tcl:609`): splits the `host:port` form and adds `-p` / `-P`.

> The three of `-ssh-args`, `-ssh-options`, and `-sshcmd-platform-options` differ in where they are inserted.
> For details and a proposed cleanup, see [improvement-notes.md](todo/improvement-notes.md).

## 11. Connection pool

Reuse of connections keyed by host name (`sshcomm.tcl:57` onward):

- `pooled_ssh host args`: reuse from the pool if present (**on the second and later calls, `args` is ignored**;
  there is a questioning comment in the code).
- `sshcomm::comm host` uses this pool; `sshcomm::ssh` creates a new one every time.
- `list-connections` / `forget host` / `forget-all`. The `connection` destructor also cleans up the pool entry.

## 12. askpass relay and sub-connections

### 12.1 askpass relay (`-askpass-relay yes`)

Every `sudo -A` started below the remote tclsh asks the **local** process for the password.

```
local                               remote (login user)
askpass listener  <--- ssh -R ----  helper ($SUDO_ASKPASS)  <--- sudo -A
```

1. `remote open` opens a listener on the local loopback (port 0) and creates a per-connection cookie.
   `probe-remote-ports` finds the remote port for the `-R` forward in the same ssh run as `-rport`.
2. `forwarder` adds `-R localhost:askpass-rport:localhost:listener-port`. The bind address and
   `-o ExitOnForwardFailure=yes` make a remote port taken in the meantime a connection failure
   (retried with a fresh port, see 4.4), not a helper talking to a stranger.
3. After `remote setup`, `remote::askpass-install` writes the helper to
   `$XDG_RUNTIME_DIR/sshcomm-<pid>/askpass` (directory and file mode 0700) and sets `::env(SUDO_ASKPASS)`.
   The file holds the port and the cookie, never a password. The directory is removed when the remote tclsh exits.
4. The helper sends the cookie and `askpass <hex prompt>`; the listener calls `-askpass-relay-command`
   and answers `ok <hex password>` or `cancel`. Requests are served one at a time.

Why `-R` and not the remote tclsh as the relay: a remote `exec sudo -A ...` blocks the remote event
loop, and the helper must still get through. For the same reason the **local** side must be in its
event loop while the remote command runs: call such commands through `comm send`, or through
`remote eval` with `-control-channel socket`. A pipe-mode `remote eval` reads its reply with a blocking
`gets` and would never answer the helper.

The prompt text comes from the remote and is shown as information only; the host name in the default
dialog is added locally. Remote `sshd` must allow remote TCP forwarding (`AllowTcpForwarding yes|remote`).

### 12.2 Sub-connections (`$conn sudo`, `$conn subconnection`)

```tcl
set conn [sshcomm::connection %AUTO% -host h -askpass-relay yes]
set root [$conn sudo]                 ;# asks the password once, through the relay
set cid  [$root comm new]
comm::comm send $cid {exec systemctl restart foo}
```

The remote tclsh of the parent plays the role of ssh for the second tclsh:

- **Control path**: the parent hands out a raw forwarded socket (`rchan socketpair`);
  `remote::spawn-relay` starts `{*}$launcher tclsh` and splices its stdin/stdout to that socket.
  For the sub-connection this socket is what the ssh pipe is for a normal connection.
- **Forwards**: the second tclsh runs the ordinary `remote::setup`, listening on a loopback port it
  picks itself (port 0, so there is nothing to probe or to race for). `forward open` takes another raw
  socket from the parent and has `remote::splice-connect` join it to that port; the cookie handshake
  then runs unchanged.
- The first line from the new tclsh is awaited with `vwait`, not a blocking `gets`: at that moment
  `sudo` may be asking for the password through the relay.

All traffic of a sub-connection passes through the event loop of the parent's remote tclsh. A long
blocking `exec` there stalls the sub-connection for its duration, so do the heavy work in the
sub-connection itself. `sudo` needs a sudoers setup without `requiretty`.

A sub-connection inherits `-env` from its parent and applies it to its own launcher (§14).

## 13. Hanging up the remote session (`-on-disconnect hup`)

sshcomm runs ssh without a pty (`ssh -T`), so the remote tclsh's stdout and stderr are pipes to
`sshd-session`, and nothing sends SIGHUP when the connection ends. Two things then keep an
`sshd-session` process alive after the disconnect:

- a process started on the remote that still holds the session's stdout or stderr
  (e.g. `exec cmd &` from a comm script; stdin alone does not matter);
- the remote tclsh itself, when it is blocked in `exec` and so never sees the EOF.

With `-on-disconnect hup` a watcher process takes care of both:

1. After `remote setup`, `disconnect-watch install` opens one more forwarded socket (`forward new watch`)
   and keeps it open. Nothing is ever sent on it.
2. On the remote, `accept__watch` starts the watcher (`remote::watch-spawn`): a small `sh` process with
   that socket as its stdin and `/dev/null` as stdout/stderr. It does not depend on the remote tclsh.
3. When the socket reaches EOF (destroy, local exit or kill, ssh or network death), the watcher waits one
   second so that a live remote tclsh can exit and clean up by itself, removes the askpass helper
   directory if any, and runs `pkill -HUP -s <session id>`: every process left in the ssh session gets
   SIGHUP, as with a terminal hangup.

Notes:

- A background job that must survive the connection has to leave the session (`setsid cmd ... &`) and
  should detach its stdio (`</dev/null >/dev/null 2>&1`).
- A sub-connection with `hup` is launched through `setsid` and has a watcher of its own, so destroying
  it alone does not touch its parent. When the parent goes away, the sockets it relays close and the
  sub-connection's watcher fires too.
- The remote tclsh keeps its end of the watch socket open: Tcl's `close` of a socket does a
  `shutdown(SHUT_RD)`, which would give the watcher its EOF at once.
- The watcher ignores SIGHUP itself, so that two watchers firing in one session cannot kill each other
  before either is done.
- Linux only (`pkill -s`, `setsid`, `ps -o sid=`).

### 13.1 What it does not cover: connections through a Google Cloud IAP tunnel

`-on-disconnect hup` deals with processes left in the remote session. An `sshd-session` can also stay
because, from sshd's point of view, the client never disconnected. This happens with any ssh (not only
sshcomm) to a host reached with

```
ProxyCommand gcloud compute start-iap-tunnel <instance> %p --listen-on-stdin ...
```

On exit, ssh sends SIGHUP to its ProxyCommand. `gcloud compute start-iap-tunnel` then stops without
sending the WebSocket CLOSE frame (seen in Google Cloud SDK 596.0.1), and the connection from IAP to the
VM stays established. Such an `sshd-session` holds no pipes; only its TCP connection is left.

Let the tunnel ignore SIGHUP. It then ends on the EOF of its stdin, when ssh closes the pipe, and sends
CLOSE first:

```
ProxyCommand env --ignore-signal=HUP gcloud compute start-iap-tunnel <instance> %p --listen-on-stdin ...
```

- Do not use `nohup` for this: when ssh's stderr is a terminal, `nohup` redirects the ProxyCommand's
  stderr to its stdout, which is the ssh transport itself.
- For an `env` without `--ignore-signal`: `ProxyCommand sh -c 'trap "" HUP; exec gcloud ...'`.
- To patch `~/.ssh/config` (keeps the original as `config.bak`, safe to run twice):

  ```sh
  perl -i.bak -pe 's{^(\s*ProxyCommand(?:\s*=\s*|\s+))(?!.*--ignore-signal)(?=.*\bgcloud\S*\s+compute\s+start-iap-tunnel\b)}{$1env --ignore-signal=HUP }i' ~/.ssh/config
  ```

- On the server side, `ClientAliveInterval 60` with `ClientAliveCountMax 3` in `sshd_config` drops a
  client that no longer answers within a few minutes, whatever the client's configuration.
- The experimental `gcloud sshcmd` (`gcloud compute ssh`) builds its ProxyCommand internally, so nothing
  can be put in front of it there.

## 14. Encoding and the remote environment (`-env`)

### 14.1 The control pipe is always UTF-8

The remote tclsh usually starts in the C locale: `ssh host command` does not go through a login
shell, and `SendEnv LANG LC_*` only works where the server has a matching `AcceptEnv`. Its standard
channels would then be `iso8859-1`. So the first line every remote tclsh receives
(`::sshcomm::remoteInitScript`, one line of ASCII) sets `stdin`, `stdout` and `stderr` to UTF-8, and
the local end of the pipe is UTF-8 as well (`::sshcomm::utf8-channel`). This holds on every launch
path and does not depend on either locale.

- `stderr` follows, so that the three standard channels of the remote tclsh agree. With
  `-remote-stderr channel` the local side reads it as UTF-8.
- On the local side, under Tcl 9, bytes that are not UTF-8 (a remote child process writing in some
  other encoding) are replaced by U+FFFD (`-profile replace`) instead of making every further `gets`
  fail.

This fixes the *channels* only. `encoding system` of the remote tclsh still follows its locale, and
with it file names, `exec` arguments and the default encoding of `open`. `$conn remote encoding`
reports it.

### 14.2 Giving the remote a UTF-8 locale

Under Tcl 9.0 the locale has to be right from the start and stay so: `encoding system utf-8` does
not stick (the next `interp create` or `thread::create` derives it from the environment again), and
channels that are already open keep their encoding. Hence `-env`, which sets environment variables
for the remote tclsh itself:

```tcl
set conn [sshcomm::connection %AUTO% -host h -env {LC_ALL C.UTF-8}]
$conn remote encoding      ;# => utf-8
```

Only the locale *name* matters to Tcl; child processes do care whether the locale is installed
(bash and perl print warnings otherwise). `C.UTF-8` exists on current Linux distributions.
Without `-env` / `-env-lang` the remote environment is left alone.

| Launch path | Command |
|---|---|
| plain ssh | `ssh ... env NAME=value... tclsh` (values quoted for the remote shell) |
| plain ssh, `-sudo` | `ssh ... [env SUDO_ASKPASS=...] sudo -A NAME=value... tclsh` |
| `subconnection` (`-env-style env`) | `env NAME=value... {*}$launcher tclsh` |
| `$conn sudo` (`-env-style sudo`) | `sudo -A [-u user] NAME=value... tclsh` |

### 14.3 sudo

Three placements were tested (sudo 1.9.15 on Ubuntu 24.04 and 1.9.17 on Fedora 44, stock sudoers
with `env_reset`), as a user allowed to run everything (`ALL`) and as a user allowed to run one
command only:

| Form | `ALL` rule | one command only |
|---|---|---|
| `sudo NAME=value cmd` | every variable is set | `LANG` / `LC_*` are set; any other variable is refused with an error |
| `sudo env NAME=value cmd` | every variable is set | refused (`env` is not the permitted command) |
| `env NAME=value sudo cmd` | `LANG` / `LC_*` survive; others are dropped silently | the same |

sshcomm uses the first form. It needs no sudoers change for `LANG` / `LC_*`, sets other variables
wherever the rule is `ALL` (or carries `SETENV`), and otherwise fails with a message from sudo
instead of losing the variable silently. The limits:

- A variable other than `LANG` / `LC_*` under a restricted rule needs `SETENV:` (or `setenv`) in
  sudoers.
- A locale value containing `/` or `%` is refused by sudo's `env_check` under a restricted rule.
- `SUDO_ASKPASS` is for sudo itself and stays in the environment of the caller.
