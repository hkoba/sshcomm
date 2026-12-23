# API Reference

This is an implementation-based list of APIs, extracted from the code at the time of investigation (version 0.4).
The official manual (`sshcomm.man` and friends) is currently little more than a skeleton, so this document is more comprehensive.

## 1. Top-Level API (`::sshcomm`)

| Command | Definition | Description |
|---|---|---|
| `sshcomm::comm host ?args?` | `sshcomm.tcl:30` | Establishes a connection through the pool, creates a single `comm`, and returns the comm id. The shortest path. |
| `sshcomm::ssh host ?args?` | `sshcomm.tcl:33` | Creates a new `connection` object (including `-plugins [list-plugins]`). For the configurable style where you create multiple comms. |
| `sshcomm::connection %AUTO% -host host ?...?` | `sshcomm.tcl:172` | Creates a connection object directly (snit::type). |
| `sshcomm::configure ?-debuglevel n? ?-debugchan ch? ?-sshcmd cmd?` | `sshcomm.tcl:97` | Global configuration. Unknown options raise an error. |
| `sshcomm::register-plugin ?ns?` | `sshcomm.tcl:45` | **[experimental]** Registers a namespace as a plugin (defaults to the caller's current namespace). Unused for ~10 years; exempt from testing. |
| `sshcomm::list-plugins` | `sshcomm.tcl:53` | **[experimental]** Lists the registered plugin namespaces. |
| `sshcomm::list-connections` | `sshcomm.tcl:69` | Lists the host names in the pool. |
| `sshcomm::forget host` | `sshcomm.tcl:73` | Discards the given connection from the pool. |
| `sshcomm::forget-all` | `sshcomm.tcl:81` | Discards all connections in the pool. |

### Two Usage Styles

```tcl
# (1) Shortest: through the pool
set cid [sshcomm::comm $host]
comm::comm send $cid {script...}
$cid command args...    ;# syntactic sugar, but note that args is evaluated locally

# (2) Configurable, multiple comms
set ssh [sshcomm::ssh $host]                       ;# = connection %AUTO% -host $host -plugins ...
set c1 [$ssh comm new]
set c2 [$ssh comm new]
comm::comm send -async $c1 {script...}
comm::comm send -async $c2 {script...}
```

## 2. Options of `sshcomm::connection`

From `sshcomm.tcl:172` onward. Extracted from the `option` declarations (with default values).

| Option | Default | Purpose |
|---|---|---|
| `-host` | `""` | The connection target. `host` or `host:port`. **A list is allowed** (the last element is the host, and the preceding elements are treated as additional ssh arguments). |
| `-lport` | `""` | Local forwarding port (auto-discovered if empty/0). |
| `-rport` | `""` | Remote forwarding port (auto-discovered if empty). |
| `-localhost` | `127.0.0.1` | The loopback address used for forwarding (defaults to IPv4 to avoid IPv6): what the local side connects to, the bind address and the destination of the `-L` / `-R` forwards, and the default listen address of the remote server. |
| `-connect-retries` | `2` | How many times `connect` starts over with a fresh port when a port of a forward (`-lport`, `-rport`, `-askpass-rport`) was taken by somebody else between probing and binding ([architecture.md](architecture.md) §4.4). On a retry an explicitly given port is replaced by a probed one too; `0` insists on the given ports. When the retries run out, the error has the errorCode `SSHCOMM PORT kind...` (`local`, `remote`, `remote-listen`). |
| `-sshcmd` | `""` | Explicitly specify the ssh command (skips the platform branching when set). |
| `-ssh-args` | `""` | Additional arguments inserted between the forwarder and the host (added on branch `15-ssh-args`). |
| `-ssh-verbose` | `no` | `ssh -v` (and `2>@ stderr`). |
| `-autoconnect` | `yes` | Whether to `connect` automatically in the constructor. |
| `-tclsh` | `tclsh` | The command name of the tclsh to launch on the remote. |
| `-sudo` | `no` | Launch tclsh on the remote via `sudo`. |
| `-sudo-askpass-path` | `""` | Path to an external askpass helper (→ `SUDO_ASKPASS` + `sudo -A`). |
| `-sudo-askpass-command` | `""` | A Tcl callback that returns the password (→ `sudo -S`). |
| `-askpass-relay` | `no` | Relay the remote side's `SUDO_ASKPASS` requests to the local process over `ssh -R` ([architecture.md](architecture.md) §12). Cannot be combined with the three legacy `-sudo*` options above. |
| `-askpass-relay-command` | `""` | Command prefix called as `{*}$cmd $connection $prompt`; returns the password. An error or an empty result cancels the request. Default: `::sshcomm::askpass-relay-ask` (when Tk is loaded: the `::sshcomm::utils::askpass` dialog, autoloaded from `utils.tcl`; otherwise the terminal). |
| `-askpass-relay-dir` | `""` | Remote base directory for the helper script. Default: `$XDG_RUNTIME_DIR`, then `/run/user/$UID`; an error when neither exists. |
| `-askpass-rport` | `""` | Remote port of the `-R` forward (probed together with `-rport` when empty). |
| `-on-disconnect` | `none` | What happens on the remote when the connection goes away. `none`: nothing. `hup`: a watcher process sends SIGHUP to every process left in the ssh session, so that no `sshd-session` stays behind ([architecture.md](architecture.md) §13). Linux only. Inherited by sub-connections. |
| `-destroy-timeout` | `3000` | Pipe mode: how long (ms) `destroy` waits for the remote side to finish by itself before it terminates the ssh client. `destroy` no longer hangs when ssh cannot exit by itself (a remote background child holding the session, a socket of `rchan socketpair` still open). An idle connection is not delayed. |
| `-via` | `""` | Parent connection of a sub-connection. Set by `subconnection` / `sudo`; not meant to be given by hand. |
| `-launcher` | `""` | Command prefix put before the tclsh of a sub-connection (e.g. `sudo -A`). |
| `-env` | `{}` | Environment variables for the remote tclsh, as `{name value ...}`. Applied on every launch path: plain ssh, sub-connections and `$conn sudo`. A sub-connection inherits them from its parent unless given its own `-env`. Use it to give the remote a UTF-8 locale, e.g. `-env {LC_ALL C.UTF-8}` ([architecture.md](architecture.md) §14). |
| `-env-lang` | `""` | Shorthand for `-env {LANG value}`. |
| `-env-style` | `env` | How a sub-connection hands `-env` to its `-launcher`. `env`: `env NAME=value... launcher tclsh`. `sudo`: `launcher NAME=value... tclsh` (sudo's own syntax; `$conn sudo` sets this). |
| `-debug` | `no` | Enables all debugging features (see below). |
| `-remote-config` | `{}` | Configuration passed to the remote `remote::setup` (e.g. `-verbose yes`). `-listen-addr addr` sets the address the remote server listens on; when omitted it is the same as `-localhost` (loopback only). `-listen-addr *` listens on every interface (the old behavior). |
| `-plugins` | `{}` | **[experimental]** Additional plugin namespaces to transfer to the remote (unused for ~10 years; exempt from testing). |
| `-wait-after-probe` | `150` | Wait after port discovery (ms). |
| `-sshcmd-platform` | `""` | Explicitly specify `unix`/`windows`/`gcloud` (defaults to `tcl_platform`). |
| `-sshcmd-platform-options` | `""` | **[experimental]** Arguments to the platform command itself (e.g. gcloud's `--tunnel-through-iap`). For `gcloud sshcmd`; exempt from testing. |
| `-strict-host-key-checking` | `yes` | `-o StrictHostKeyChecking=...`. |
| `-forwardx11` | `yes` | `-Y` when `$DISPLAY` is set (`-X` for gcloud), `-x` when disabled. |
| `-prefer-git-ssh` | `yes` | Prefer `$::env(GIT_SSH)` if it is set. |
| `-ssh-options` | `""` | Additional options inserted right after ssh/gcloud. |
| `-control-channel` | `pipe` | With `socket`, hands off the control channel to a dedicated socket and opens up the remote stdout to the application ([architecture.md](architecture.md) §3). |
| `-on-remote-output` | `""` | A callback (command prefix) that receives each line of the remote stdout. Requires `-control-channel socket`. |
| `-remote-stderr` | `local` | How the remote stderr is handled. `local` (default; goes to the local stderr) / `channel` (captured via a local `chan pipe` and passed to `-on-remote-stderr`; works in both pipe/socket mode). `merge` is not implemented. |
| `-on-remote-stderr` | `""` | A callback that receives each line of the remote stderr. Requires `-remote-stderr channel`. |

### Side Effects of `-debug` (`sshcomm.tcl:196`)

Setting `-debug` to true:
- `-ssh-verbose yes`
- adds `-verbose yes` to `-remote-config`
- `sshcomm::configure -debuglevel 3 -debugchan stderr`
- sets `::comm::comm(debug)` to 1 when `-debug` is an integer `>= 3`

## 3. Main Methods of `connection` (snit ensemble)

| Method | Definition | Description |
|---|---|---|
| `connect ?args?` | `:238` | Runs `remote open`→`remote prereq`→`remote setup` in one shot. |
| `comm new` | `:437` | Creates a single comm channel and returns the comm id. |
| `comm init sock` | `:448` | Manually connects an existing socket to a comm. |
| `comm forget cid` | `:467` | Shuts down a comm and cleans up. |
| `comm list` | `:478` | Lists the comm ids that have been created. |
| `forward new spec` | `:417` | Establishes a forwarded connection with cookie authentication (`spec`=`comm`/`raw`). |
| `forwarder` | — | Returns the port forwards as ssh options: `-L localhost:lport:localhost:rport`, with `-askpass-relay` also `-R localhost:askpass-rport:localhost:listener-port`, and (unix) `-o ExitOnForwardFailure=yes`. |
| `sshcmd ?args?` | `:514` | Assembles the ssh command line (with platform branching). |
| `unix sshcmd` | `:534` | Active. Generates the command for `ssh`. |
| `windows sshcmd` | `:561` | **active (important)**. For `plink`. Test coverage is missing → adding it is recommended. |
| `gcloud sshcmd` | `:574` | **[experimental]** For `gcloud compute ssh`. Almost unused; exempt from testing. |
| `probe-remote-port host` | `:500` | Discovers a free port on the remote. |
| `remote open/prereq/setup/...` | `:248` onward | The individual stages of establishing a connection (internal). |
| `remote eval command` | `:321` | Synchronous RPC over the control channel (poor man's RPC). The channel is UTF-8 on both ends, whatever the locales are. |
| `remote encoding` | — | `encoding system` of the remote tclsh, as reported right after the handshake. It follows the remote locale (see `-env`); check it here instead of assuming. |
| `remote pid` | — | Process id of the remote tclsh. |
| `rchan open cid fileName` | `:618` | **[experimental]** Streams a remote file to the local side (`r` only). |
| `rchan socketpair` | `:649` | **[experimental]** Creates a raw socket pair. |
| `sudo ?-user name? ?options?` | — | Starts a second tclsh on the remote through `sudo -A` and returns it as a sub-connection: a full `sshcomm::connection` (`comm new`, `rchan`, `remote eval`, `-control-channel`, ...). |
| `subconnection ?-launcher prefix? ?options?` | — | The generic form of `sudo`: runs `{*}$prefix tclsh` below the remote tclsh. |
| `children` | — | The live sub-connections. They are destroyed together with their parent. |
| `askpass-relay path` | — | Remote path of the installed helper (the value of the remote `$SUDO_ASKPASS`). |
| `probe-remote-ports host ?count?` | — | Finds `count` distinct free remote ports in one ssh run (probed on the address the server will listen on). |
| `remote-config ?args?` | — | Returns the effective configuration for `remote::setup` (fills in the default `-listen-addr`). |

## 4. Code Transfer API

| Command | Definition | Description |
|---|---|---|
| `sshcomm::definition ?ns? ?args?` | `sshcomm.tcl:674` | Serializes a namespace tree into re-evaluable Tcl source. |
| `sshcomm::definition-of-proc proc` | `sshcomm.tcl:662` | Reconstructs the definition of a single proc. |
| `sshcomm::namespace-ancestry ns` | `sshcomm.tcl:723` | Enumerates the ancestor namespaces. |

Example from the README:
```tcl
namespace eval foo {proc x {} {list X}}
snit::type Dog { option -name "no name"; method bark {} {return "$options(-name) barks."} }
comm::comm send $cid [sshcomm::definition ::foo ::Dog]
$cid foo::x          ;# => X
$cid Dog d -name Hachi
$cid d bark          ;# => Hachi barks.
```

## 5. Remote-Side API (`::sshcomm::remote`)

The server that runs (gets transferred) inside the remote `tclsh`. Mostly for internal use.

| Command | Definition | Description |
|---|---|---|
| `remote::setup port args` | `sshcomm.tcl:752` | Starts the server socket, keepalive, control registration, and `vwait`. |
| `remote::accept sock addr port` | `:773` | Accepts a connection, checks the address, verifies the cookie, and dispatches to a handler. |
| `remote::accept__comm` / `__raw` | `:819` / `:814` | Per-type handlers. |
| `remote::cookie-add cookie ?spec?` | `:828` | Registers a cookie. |
| `remote::cookie-del cookie ?specVar?` | `:834` | Verifies and consumes a cookie (1 on success / 0 on failure). |
| `remote::cget name default` | `:849` | Retrieves a remote setting. |
| `remote::keepalive msec` | `:864` | Emits periodic keepalive output. |
| `remote::control fh args` | `:869` | Receives a complete command from stdin and evaluates it. |
| `remote::fread fn args` | `:894` | Reads a remote file. |
| `remote::dputs args` | `:859` | Logs to stderr only when `-verbose` is set. |

## 6. Utility API (`::sshcomm::utils`, `utils.tcl`)

> Note: `pkgIndex.tcl` only loads `sshcomm.tcl`. To use `utils.tcl` you need a
> separate `source`. The exception is `::sshcomm::utils::askpass`: `sshcomm.tcl` registers it with Tcl's
> standard autoloader (`::auto_index`), so the first call sources `utils.tcl` automatically.

Representative ones (`utils.tcl`):

- dict-related: `dict-default` / `dict-cut` / `dict-left-difference` / `dict-compare`
- list-related: `lines-of` / `lgrep` / `lsearch-and-get`
- file-related: `read_file` / `read_file_lines` / `write_file` / `write_file_raw` /
  `write_file_lines` / `append_file` / `file-has` / `filelist-having` / `for-chan-line`
- others: `scope_guard` (cleanup via an unset trace) / `shell-quote-string` /
  `catch-exec` / `catch-exec-noerror` / `default` / `is-empty` / `text-of-list-of-list`
- GUI: `askpass` (a Tk password-input dialog with a `Show` checkbutton to reveal or hide the input; returns an empty string when cancelled)
- sudo integration: `create-echopass` (generates a disposable script for `SUDO_ASKPASS`)

## 7. Deprecated API (`sshcomm.tcl:906` onward)

| Command | Description |
|---|---|
| `sshcomm::client::create host` | The old name for `sshcomm::comm host`. |
| `sshcomm::sshcmd` | The old argument-less sshcmd (replaced by the method version on `connection`). |

## 8. Running the Tests

```sh
# By default runs integration tests against 127.0.0.1 (must be registered in known_hosts beforehand)
tclsh sshcomm.test
tclsh sshcomm.test -remote user@host -debuglevel 3 -para 4 -wait 3
```

- `-remote` can be specified multiple times, comma-separated.
- The suite mixes unit tests that need no connection (`cget`/`cookie`/`unix sshcmd` string generation)
  with integration tests that require a real SSH ([improvement-notes.md](todo/improvement-notes.md)).
- **Testing policy**: [experimental] features (`gcloud sshcmd`, `-sshcmd-platform-options`, the plugin mechanism)
  are **exempt from writing tests**. On the other hand, `windows sshcmd` is active and important, so adding tests is desirable
  (see the status legend in [README.md](README.md) and improvement-notes §5).
