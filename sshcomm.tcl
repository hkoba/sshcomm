# -*- mode: tcl; tab-width: 8; coding: utf-8 -*-
#
#  Usage:
#
#   package require sshcomm
#   set comm_id [sshcomm::comm $host]
#   comm::comm send $comm_id {script...}
#
#  Or more configurable style:
#
#   set obj [sshcomm::ssh $host {*}$opts]
#   # or set obj [sshcomm::connection %AUTO% -host $host {*}$opts]
#   set c1 [$obj comm new]
#   set c2 [$obj comm new]
#   comm::comm send -async $c1 {script...}
#   comm::comm send -async $c2 {script...}
#

# To change log level to 3:
#
#   sshcomm::configure -debuglevel 3 -debugchan stderr
#

package require snit
package require comm

namespace eval ::sshcomm {
    namespace eval remote {}

    proc comm {host args} {
	[pooled_ssh $host {*}$args] comm new
    }
    proc ssh {host args} {
	::sshcomm::connection %AUTO% -host $host \
	    -plugins [list-plugins] \
	    {*}$args
    }

    # EXPERIMENTAL: the plugin mechanism (register-plugin + `-plugins`
    # transfer to the remote) has had no real usage for ~10 years.
    # Kept but untested. See docs/todo/improvement-notes.md (status: experimental).
    # NOTE: utils.tcl still registers here, but its utilities are used
    # directly by the core (askpass-helper); only the *plugin transfer* is dormant.
    variable pluginList {}
    proc register-plugin {{ns ""}} {
	if {$ns eq ""} {
	    set ns [uplevel 1 namespace current]
	}
	if {[lsearch $::sshcomm::pluginList $ns] < 0} {
	    lappend ::sshcomm::pluginList $ns
	}
    }
    proc list-plugins {} {
	set ::sshcomm::pluginList
    }

    variable sshPool; array set sshPool {}
    variable lastCommID; array set lastCommID {}
    proc pooled_ssh {host args} {
	variable sshPool
	set vn sshPool($host)
	if {[info exists $vn]} {
	    # XXX: $args are ignored for the second call. Is this ok?
	    set $vn
	} else {
	    set $vn [ssh $host {*}$args]
	}
    }

    proc list-connections {} {
	variable sshPool
	array names sshPool
    }
    proc forget {host} {
	variable sshPool
	set vn sshPool($host)
	if {![info exists $vn]} return
	set obj [set $vn]
	unset $vn
	$obj destroy
    }
    proc forget-all {} {
	variable sshPool
	set result {}
	foreach host [list-connections] {
	    dlog 3 "forget $host"
	    if {[catch [list forget $host] error]} {
		lappend result [list $host $error $::errorInfo]
	    }
	}
	if {[llength $result]} {
	    error "sshcomm::destroy-all error: $result"
	}
    }

    variable config
    array set config [list -debugchan "" -debuglevel 0 -sshcmd ""]
    proc configure args {
	variable config
	foreach {name value} $args {
	    set vn config($name)
	    if {[info exists $vn]} {
		set $vn $value
	    } else {
		error "Invalid option for sshcomm::config: $name"
	    }
	}
    }

    variable debugLog ""
    proc dlog {level args} {
	variable config
	variable debugLog
	if {$config(-debugchan) ne ""} {
	    if {$config(-debuglevel) < $level} return
	    puts $config(-debugchan) "\[[pid]\] $args"
	} else {
	    lappend debugLog [list $level $args]
	}
    }

    proc default {varName default} {
	upvar 1 $varName var
	if {[info exists var]} {
	    set var
	} else {
	    set default
	}
    }

    proc probe-port {} {
	set sock [socket -server {apply {args {}}} 0]
	set port [lindex [fconfigure $sock -sockname] end]
	close $sock
	set port
    }

    # Did ssh give up because a port forward could not be set up? $text is
    # what ssh wrote to its stderr. Pure function. Returns the list of the
    # forwards concerned: "local" (-L, the port on this side was taken) and/or
    # "remote" (-R, the port on the remote side was taken); empty otherwise.
    proc forward-failure text {
        set result {}
        if {[regexp {Could not request local forwarding|cannot listen to port|bind \[?[^\n]*: Address already in use} $text]} {
            lappend result local
        }
        if {[regexp {remote port forwarding failed} $text]} {
            lappend result remote
        }
        set result
    }

    proc finally {varName command} {
	# [apply] is to discard additional arguments from [trace add var].
        uplevel 1 [list trace add variable $varName unset \
                       [list apply [list args $command]]]

    }

    proc varbackup {scopeVar varName newValue} {
	upvar 1 $scopeVar old $varName var
	set old $var
	set var $newValue
	# Since [finally] uses apply, we need one more [uplevel].
	uplevel 1 [list finally $scopeVar \
		       [list uplevel 1 [list set $varName $old]]]
    }

    proc askpass-helper {sshcomm} {
        ::sshcomm::utils::askpass
    }

    # ::sshcomm::utils::askpass (the Tk password dialog) lives in utils.tcl,
    # which is not loaded by default. Register it with Tcl's standard
    # autoloader, so that the first call sources utils.tcl from next to this
    # file. Works the same whether sshcomm came from [package require] or a
    # plain [source], and needs neither a tclIndex nor an auto_path entry.
    if {[info commands ::sshcomm::utils::askpass] eq ""} {
        set ::auto_index(::sshcomm::utils::askpass) \
            [list source [file join [file dirname \
                                         [file normalize [info script]]] utils.tcl]]
    }

    # Default -askpass-relay-command: ask the local user for the password a
    # remote `sudo -A` wants. Uses the Tk dialog of utils.tcl (autoloaded)
    # when Tk is loaded, the controlling terminal otherwise. The host name is
    # supplied here (trusted); $prompt comes from the remote and is only
    # informative.
    proc askpass-relay-ask {conn prompt} {
        set label "\[[$conn cget -host]\] $prompt"
        if {[info exists ::tk_version]} {
            return [::sshcomm::utils::askpass $label]
        }
        askpass-tty $label
    }

    proc askpass-tty label {
        set tty [open /dev/tty r+]
        set pw ""
        puts -nonewline $tty $label
        flush $tty
        catch {exec stty -echo <@ $tty}
        catch {gets $tty pw}
        catch {exec stty echo <@ $tty}
        catch {puts $tty ""}
        close $tty
        set pw
    }

    proc close-all {fhList args} {
        #
        foreach fh $fhList {
            chan close $fh
        }
    }

    # Classify one line received on the control channel. Pure function (no I/O),
    # so it is unit-testable from strings. Used by the Phase 3 demux reader.
    #   {reply $seq $rcode $result}  -- a remote eval reply
    #   {keepalive $pid $time}       -- a liveness ping
    #   {other $line}                -- anything else (logged, ignored)
    proc classify-control-line line {
        switch -- [lindex $line 0] {
            reply {
                lassign $line _ seq rcode result
                list reply $seq $rcode $result
            }
            keepalive {
                list keepalive [lindex $line 1] [lindex $line 2]
            }
            default {
                list other $line
            }
        }
    }

    proc value value {
        set value
    }

    # Sent to a remote tclsh as the very first thing, on every launch path:
    # the control pipe is UTF-8 whatever the remote locale is. (The remote
    # tclsh usually starts in the C locale -- no login shell, no AcceptEnv --
    # so its standard channels would be iso8859-1 otherwise.) stderr follows,
    # so that all three standard channels of the remote tclsh agree.
    # One line of pure ASCII, hence readable under any system encoding.
    variable remoteInitScript [join {
        {fconfigure stdin -encoding utf-8}
        {fconfigure stdout -encoding utf-8}
        {fconfigure stderr -encoding utf-8}
    } {; }]

    # Local end of such a channel. Under Tcl 9 a byte sequence that is not
    # UTF-8 (a remote child process writing in some other encoding) would
    # make every further [gets] fail in the default strict profile; replace
    # it by U+FFFD instead. (Tcl 8.6 has no -profile, and never fails.)
    proc utf8-channel {chan args} {
        fconfigure $chan -encoding utf-8 {*}$args
        catch {fconfigure $chan -profile replace}
    }

    # {name value ...} -> {NAME=value ...}, after validation.
    proc env-assignments envDict {
        if {[catch {dict size $envDict}]} {
            error "-env must be a list of name value pairs: $envDict"
        }
        set result {}
        dict for {name value} $envDict {
            if {![regexp {^[A-Za-z_][A-Za-z0-9_]*$} $name]} {
                error "Invalid environment variable name in -env: $name"
            }
            if {[string first \0 $value] >= 0} {
                error "Invalid value for $name in -env (NUL)"
            }
            lappend result $name=$value
        }
        set result
    }

    # Quote a word for the remote shell which ssh hands the command line to.
    proc sh-quote word {
        if {[regexp {^[A-Za-z0-9_@%+=:,./-]+$} $word]} {
            return $word
        }
        return '[string map {' {'\''}} $word]'
    }

    # Generate an unguessable connection cookie. The control socket grants
    # arbitrary remote code execution to whoever presents a valid cookie, so
    # prefer a CSPRNG (/dev/urandom). Fall back to the old time+rand scheme
    # where /dev/urandom is unavailable (e.g. Windows).
    proc gen-cookie {} {
        if {![catch {
            set fh [open /dev/urandom r]
            fconfigure $fh -translation binary
            set bytes [read $fh 18]
            close $fh
            binary encode hex $bytes
        } hex] && [string length $hex] == 36} {
            return $hex
        }
        return [clock seconds].[expr {int(100000000 * rand())}]
    }
}

#########################################
# Local side, per-connection object.
#
snit::type sshcomm::connection {
    option -host ""
    option -lport ""; # Local port
    option -rport ""; # Remote port
    option -localhost 127.0.0.1; # To use ipv4 instead of ipv6.

    # The ports of the forwards are found by probing, and bound a moment
    # later; somebody else can take one in between. ssh then gives up before
    # anything is sent (see [forwarder]), and [connect] starts over with a
    # fresh port, at most this many times. On such a retry a port given
    # explicitly (-lport, -rport, -askpass-rport) is replaced by a probed one
    # as well; use 0 to insist on the given ports.
    option -connect-retries 2

    option -sshcmd ""
    option -ssh-args ""
    option -ssh-verbose no
    option -autoconnect yes
    option -tclsh tclsh

    option -sudo no
    option -sudo-askpass-path "";    # external helper
    option -sudo-askpass-command ""; # tcl callback
    # Environment variables for the remote tclsh: {name value ...}. Applied
    # on every launch path (plain ssh, -via sub-connection, [$conn sudo]).
    # A sub-connection inherits them from its parent unless given its own.
    option -env {}
    # Shorthand for -env {LANG value}.
    option -env-lang ""
    # How a sub-connection (-via) hands -env to its -launcher:
    #   "env"  : env NAME=value... {*}$launcher $tclsh
    #   "sudo" : {*}$launcher NAME=value... $tclsh   (sudo's own syntax;
    #            [$conn sudo] uses this)
    option -env-style env

    # Relay the SUDO_ASKPASS requests of the remote side back to this (local)
    # process over an `ssh -R` forward. A tiny helper script is installed in a
    # per-user runtime directory on the remote and exported as $SUDO_ASKPASS,
    # so every `sudo -A` started below the remote tclsh asks *here*.
    # Mutually exclusive with the legacy -sudo* options above.
    option -askpass-relay no
    # Command prefix called as: {*}$cmd $connection $prompt -> password.
    # An error or an empty result cancels the request. Default:
    # ::sshcomm::askpass-relay-ask (Tk dialog, or the terminal).
    option -askpass-relay-command ""
    # Remote base directory for the helper. Default: $XDG_RUNTIME_DIR or
    # /run/user/$UID (tmpfs); it is an error when neither exists.
    option -askpass-relay-dir ""
    option -askpass-rport ""; # Remote port of the -R forward (probed if empty)

    # What to do on the remote when the connection goes away:
    #   "none" : nothing (as before). A process left on the remote that still
    #            holds the ssh session's stdout or stderr -- a background
    #            child, or the remote tclsh itself when blocked in [exec] --
    #            keeps its sshd-session process alive.
    #   "hup"  : a small watcher process on the remote holds a forwarded
    #            socket; when that socket closes (destroy, local exit or kill,
    #            ssh or network death) it sends SIGHUP to every process left
    #            in the ssh session, like a terminal hangup. Linux only
    #            (needs pkill -s).
    option -on-disconnect none

    # Pipe mode: how long (ms) [destroy] waits for the remote side to finish
    # by itself before it terminates the ssh client.
    option -destroy-timeout 3000

    # Sub-connection (see [subconnection] / [sudo]): instead of running ssh,
    # ask the connection $options(-via) to launch `{*}$launcher $tclsh` on the
    # remote side and to relay its stdio and forwarded sockets.
    option -via ""
    option -launcher ""

    option -debug no
    option -remote-config {}
    option -plugins {};	# EXPERIMENTAL: plugin transfer to remote; ~10y unused, untested

    # "pipe"   : control runs over the SSH stdin/stdout pipe (original behavior).
    # "socket" : after connect, hand control off to a dedicated forwarded socket
    #            so the remote tclsh's stdout becomes free for the application.
    option -control-channel pipe

    # Command prefix invoked (at global scope) with each line the remote tclsh
    # writes to its stdout. Only meaningful with -control-channel socket, where
    # the pipe carries the application's output rather than the control protocol.
    option -on-remote-output ""

    # How to handle the remote tclsh's stderr:
    #   "local"   : ssh's stderr goes to the local process stderr (as today).
    #   "channel" : capture it into a local pipe (ssh relays the remote stderr
    #               on its own stderr; `ssh -T` keeps it distinct from stdout),
    #               delivered line by line to -on-remote-stderr. Works in both
    #               pipe and socket control modes.
    #   "merge"   : not implemented (see docs/todo/control-channel-next-steps.md).
    option -remote-stderr local

    # Command prefix invoked (at global scope) with each line of the remote
    # tclsh's stderr. Requires -remote-stderr channel.
    option -on-remote-stderr ""

    variable mySSH ""; # SSH process pipe (stdin/stdout of the remote tclsh)
    variable mySSHError ""; # read end of the captured ssh-stderr pipe (channel mode)
    variable myCtrlChan ""; # control I/O target: $mySSH (pipe), or a dedicated
			    # socket after the control-channel handoff (Phase 3).
    variable myCtrlMode pipe;	# pipe | socket | dead
    variable myCtrlPending "";	# partial control-socket message being accumulated
    variable myReply;	array set myReply {};	# seq -> {reply seq rcode result}
    variable myPending;	array set myPending {};	# seq -> 1 while a remote eval awaits it
    variable myLastKeepalive "";# clock seconds of the last keepalive (watchdog)

    variable myAskpassServer "";# local listener the remote askpass helper reaches via -R
    variable myAskpassLPort ""
    variable myAskpassCookie ""
    variable myAskpassPath "";	# remote path of the installed helper
    variable myAskpassBusy 0;	# 1 while -askpass-relay-command is running
    variable myAskpassQueue {};	# pending {sock prompt} requests
    variable myChildren {};	# sub-connections created by [subconnection]
    variable myWatchSock "";	# forwarded socket held open for -on-disconnect hup
    variable myViaReady ""
    constructor args {
	$self configurelist $args
        if {$options(-debug)} {
            set options(-ssh-verbose) yes
            lappend options(-remote-config) -verbose yes
            ::sshcomm::configure -debuglevel 3 -debugchan stderr
            if {[string is integer $options(-debug)]
                && $options(-debug) >= 3} {
                set ::comm::comm(debug) 1
            }
        }
	if {$options(-autoconnect)} {
	    $self connect
	}
    }

    destructor {
	set vn ::sshcomm::sshPool($options(-host))
	if {[info exists $vn] && [set $vn] eq $self} {
	    unset $vn
	}
	# Sub-connections live inside this connection; they must go first.
	foreach child $myChildren {
	    logged_safe_do 2 $child destroy
	}
	if {$options(-via) ne ""} {
	    logged_safe_do 3 $options(-via) child-forget $self
	}
	if {$myAskpassServer ne ""} {
	    logged_safe_do 2 close $myAskpassServer
	    set myAskpassServer ""
	    foreach item $myAskpassQueue {
		catch {close [lindex $item 0]}
	    }
	}
	if {$mySSH ne ""} {
	    foreach cid [$self comm list] {
		$self comm forget $cid
	    }

	    set sshpids [pid $mySSH]
	    ::sshcomm::dlog 2 closing $mySSH pid $sshpids

	    if {$myCtrlMode eq "socket" && $myCtrlChan ne $mySSH} {
		# After the handoff the remote's stdin is detached, so "exit"
		# must go over the control socket (a "exit" on the pipe would
		# never be read). Deliver it blocking, then drop the socket.
		logged_safe_do 2 chan configure $myCtrlChan -blocking 1
		logged_safe_do 2 puts $myCtrlChan "exit"
		logged_safe_do 2 flush $myCtrlChan
		logged_safe_do 2 close $myCtrlChan
		# The remote tclsh now exits, but the ssh client can linger on
		# its forwarded channels, so a plain blocking [close $mySSH]
		# would wait forever. Reap the ssh child explicitly. (Unix only;
		# socket mode is a unix feature. SIGTERM, then close.)
		if {$sshpids ne ""} {
		    logged_safe_do 2 exec kill {*}$sshpids
		}
	    } else {
		logged_safe_do 2 puts $myCtrlChan "exit"
		logged_safe_do 2 flush $myCtrlChan
	    }

	    if {$myWatchSock ne ""} {
		# "exit" is on its way; now let the watcher hang up whatever
		# else is left in the remote session, so that neither the
		# sshd-session nor the [close] below waits for it.
		logged_safe_do 2 close $myWatchSock
		set myWatchSock ""
	    }

	    if {$sshpids ne "" && $myCtrlMode ne "socket"} {
		# Pipe mode. A blocking [close] waits for ssh to exit, and ssh
		# stays for as long as something keeps the session or one of
		# its forwarded channels open: a remote background child
		# holding stdout/stderr, a local socket of [rchan socketpair]
		# still open, ... That used to hang [destroy] forever. Give the
		# remote a moment to finish by itself, then end ssh ourselves.
		$self ssh-wait-eof $options(-destroy-timeout)
		logged_safe_do 2 exec kill {*}$sshpids
	    }

            set rc [catch {
                close $mySSH
            } msg]
            ::sshcomm::dlog 2 closed $mySSH rc $rc msg $msg
	}
	if {$myWatchSock ne ""} {
	    logged_safe_do 2 close $myWatchSock
	    set myWatchSock ""
	}
	if {$mySSHError ne ""} {
	    logged_safe_do 2 close $mySSHError
	    set mySSHError ""
	}
    }

    # Wait, without entering the event loop, until the ssh pipe reaches EOF
    # (the remote command is done and nothing holds its output any more), or
    # until $timeout ms have passed. Returns 1 on EOF, 0 on timeout.
    method ssh-wait-eof timeout {
	set done 0
	catch {
	    fconfigure $mySSH -blocking 0
	    set limit [expr {[clock milliseconds] + $timeout}]
	    while 1 {
		read $mySSH
		if {[eof $mySSH]} {
		    set done 1
		    break
		}
		if {[clock milliseconds] >= $limit} break
		after 20
	    }
	    fconfigure $mySSH -blocking 1
	}
	::sshcomm::dlog 2 ssh-wait-eof $options(-host) done $done
	set done
    }

    proc logged_safe_do {level args} {
        if {[set rc [catch $args error]]} {
            ::sshcomm::dlog $level error $error
        }
        set rc
    }

    method connect {args} {
	if {$options(-host) eq ""} {
	    error "host is empty"
	}
	if {$options(-remote-stderr) ni {local channel}} {
	    error "-remote-stderr $options(-remote-stderr) is not yet implemented\
		   (local | channel)"
	}
	if {$options(-on-remote-output) ne ""
	    && $options(-control-channel) ne "socket"} {
	    error "-on-remote-output requires -control-channel socket"
	}
	if {$options(-on-remote-stderr) ne ""
	    && $options(-remote-stderr) ne "channel"} {
	    error "-on-remote-stderr requires -remote-stderr channel"
	}
	if {$options(-askpass-relay)} {
	    if {$options(-sudo) || $options(-sudo-askpass-path) ne ""
		|| $options(-sudo-askpass-command) ne ""} {
		error "-askpass-relay can not be combined with\
		       -sudo, -sudo-askpass-path nor -sudo-askpass-command"
	    }
	    if {$options(-via) ne ""} {
		error "-askpass-relay belongs to the parent connection,\
		       not to a sub-connection (-via)"
	    }
	}
	if {$options(-on-disconnect) ni {none hup}} {
	    error "Invalid -on-disconnect $options(-on-disconnect) (none | hup)"
	}
	if {$options(-via) ne "" && $options(-sudo)} {
	    error "-sudo can not be combined with -via (use -launcher)"
	}
	if {$options(-env-style) ni {env sudo}} {
	    error "Invalid -env-style $options(-env-style) (env | sudo)"
	}
	if {![string is integer -strict $options(-connect-retries)]
	    || $options(-connect-retries) < 0} {
	    error "Invalid -connect-retries $options(-connect-retries)"
	}
	# Validate -env before anything is started.
	::sshcomm::env-assignments [$self remote-env]
	$self connect-handshake {*}$args
	if {$options(-askpass-relay)} {
	    $self askpass-relay install
	}
	if {$options(-on-disconnect) eq "hup"} {
	    # After the askpass helper, so that the watcher knows its directory.
	    $self disconnect-watch install
	}
	set mySSH
    }

    # Start the remote tclsh and its server: [remote open], [remote prereq]
    # and [remote setup]. When that fails because one of the forwarded ports
    # was taken in the meantime, try again with a fresh port.
    method connect-handshake args {
	if {$options(-via) ne ""} {
	    # A sub-connection has no port forward of its own.
	    $self remote open $options(-host)
	    $self remote prereq
	    $self remote setup {*}$args
	    return
	}
	set portOpts {local -lport remote -askpass-rport remote-listen -rport}
	foreach name [dict values $portOpts] {
	    set given($name) $options($name)
	}
	set host $options(-host)
	for {set attempt 0} 1 {incr attempt} {
	    if {![catch {
		$self remote open $host
		$self remote prereq
		$self remote setup {*}$args
	    } error eopts]} {
		return
	    }
	    set ecode [dict get $eopts -errorcode]
	    if {[lrange $ecode 0 1] eq {SSHCOMM PORT}} {
		# The remote server could not listen on -rport; ssh is alive.
		set taken [lrange $ecode 2 end]
		set said $error
		$self connect-abort
	    } elseif {$mySSH ne "" && [$self ssh-wait-eof 0]} {
		# ssh is gone before the handshake was over. Ask it why.
		set said [$self connect-abort]
		set taken [::sshcomm::forward-failure $said]
		if {![llength $taken]} {
		    if {$said ne ""} {
			append error "\nssh to $host ended before the handshake: $said"
		    }
		    return -options $eopts $error
		}
	    } else {
		return -options $eopts $error
	    }
	    set names {}
	    foreach kind $taken {
		lappend names [dict get $portOpts $kind]
	    }
	    set what {}
	    foreach name $names {
		lappend what "$name $options($name)"
	    }
	    set what [join $what ", "]
	    if {$attempt >= $options(-connect-retries)} {
		# Leave the options as they were given, for a later [connect].
		foreach name [array names given] {
		    set options($name) $given($name)
		}
		return -code error -errorcode [list SSHCOMM PORT {*}$taken] \
		    "Can not connect to $host: port taken by somebody else\
		     ($what), [expr {$attempt + 1}] attempt(s): $said"
	    }
	    ::sshcomm::dlog 1 connect retry [expr {$attempt + 1}] $host:\
		port taken ($what): $said
	    foreach name $names {
		set options($name) ""
	    }
	}
    }

    # Give up a connection attempt which failed during the handshake, and
    # bring the object back to its unconnected state. Returns what ssh wrote
    # to its stderr, as far as it can be seen from here: not at all when it
    # goes straight to our own stderr (-ssh-verbose without -remote-stderr
    # channel).
    method connect-abort {} {
	set said ""
	if {$myCtrlChan ne "" && $myCtrlChan ne $mySSH} {
	    logged_safe_do 2 close $myCtrlChan
	}
	if {$mySSH ne ""} {
	    if {![$self ssh-wait-eof 0]} {
		logged_safe_do 2 puts $mySSH "exit"
		logged_safe_do 2 flush $mySSH
		if {![$self ssh-wait-eof $options(-destroy-timeout)]
		    && [set sshpids [pid $mySSH]] ne ""} {
		    logged_safe_do 2 exec kill {*}$sshpids
		}
	    }
	    # Without a redirection, Tcl collects the stderr of ssh and
	    # reports it here.
	    set rc [catch {close $mySSH} said]
	    ::sshcomm::dlog 2 connect-abort closed $mySSH rc $rc msg $said
	}
	if {$mySSHError ne ""} {
	    catch {
		fconfigure $mySSHError -blocking 0
		foreach line [split [string trimright [read $mySSHError] \n] \n] {
		    append said \n $line
		    $self remote stderr-line $line
		}
	    }
	    logged_safe_do 2 close $mySSHError
	    set mySSHError ""
	}
	set mySSH ""
	set myCtrlChan ""
	set myCtrlMode pipe
	set myCtrlPending ""
	string trim $said
    }

    # -on-disconnect hup: open the socket whose closing tells the remote
    # watcher that we are gone. Nothing is ever sent on it.
    method {disconnect-watch install} {} {
	set sock [$self forward new watch]
	set line [gets $sock]
	if {[lindex $line 0] ne "watch" || [lindex $line 1] ne "ready"} {
	    catch {close $sock}
	    error "-on-disconnect hup: can not start the watcher on\
		   $options(-host): [lrange $line 2 end]"
	}
	::sshcomm::dlog 2 disconnect-watch ok $options(-host) $line
	set myWatchSock $sock
    }

    # The effective environment of the remote tclsh, as a dict: -env, with
    # -env-lang (when given) as its LANG.
    method remote-env {} {
	set env $options(-env)
	if {[catch {dict size $env}]} {
	    error "-env must be a list of name value pairs: $env"
	}
	if {$options(-env-lang) ne ""} {
	    dict set env LANG $options(-env-lang)
	}
	set env
    }

    option -wait-after-probe 150
    method {remote open} {{host ""}} {
	if {$host eq ""} {
	    set host $options(-host)
	}
	if {$options(-via) ne ""} {
	    return [$self via open]
	}
	# Remote ports that must be known before ssh starts (-L / -R targets).
	# Probe all the missing ones in a single ssh run.
	set need {}
	if {$options(-rport) eq ""} {
	    lappend need -rport
	}
	if {$options(-askpass-relay) && $options(-askpass-rport) eq ""} {
	    lappend need -askpass-rport
	}
	if {[llength $need]} {
	    foreach name $need port [$self probe-remote-ports $host [llength $need]] {
		set options($name) $port
	    }
	    if {$options(-wait-after-probe) ne ""} {
		# XXX: event loop
		after $options(-wait-after-probe)
	    }
	}
	if {$options(-lport) in {"" 0}} {
	    set options(-lport) [::sshcomm::probe-port]
	}
	if {$options(-askpass-relay)} {
	    $self askpass-relay listen
	}
	
	set cmd [$self sshcmd {*}[$self forwarder] \
                     {*}$options(-ssh-args) \
                     {*}$host]
        if {$options(-ssh-verbose) && $options(-sshcmd-platform) eq ""} {
            set cmd [linsert $cmd 1 -v]
        }

	# The command line goes through the remote shell: quote the values.
	set assign {}
	foreach item [::sshcomm::env-assignments [$self remote-env]] {
	    lappend assign [::sshcomm::sh-quote $item]
	}

	if {$options(-sudo)} {
	    # -env is handed to sudo itself (`sudo NAME=value... tclsh`): that
	    # works for LANG / LC_* with any sudoers, and where it is not
	    # permitted sudo says so, instead of dropping the variable silently
	    # as it does with `env NAME=value sudo ...` (env_reset).
	    # SUDO_ASKPASS is for sudo itself, so it stays in front.
	    if {$options(-sudo-askpass-path) ne ""} {
		lappend cmd env [::sshcomm::sh-quote \
				     SUDO_ASKPASS=$options(-sudo-askpass-path)] \
		    sudo -A
	    } elseif {$options(-sudo-askpass-command) ne ""} {
		lappend cmd sudo -S
	    } else {
		error "No sudo askpass method for -sudo!\nPlease specify either -sudo-askpass-path or -sudo-askpass-command"
	    }
	    lappend cmd {*}$assign
	} elseif {[llength $assign]} {
	    lappend cmd env {*}$assign
	}

	lappend cmd $options(-tclsh)

	# Decide where ssh's stderr (which relays the remote tclsh's stderr) goes.
	set writeErr ""
        if {$options(-remote-stderr) eq "channel"} {
	    # Capture it into a local pipe, separate from stdout. No remote-side
	    # change is needed: ssh forwards the remote command's stderr on its
	    # own stderr, and `ssh -T` keeps the streams on distinct fds. This
	    # supersedes the -ssh-verbose redirect (fd 2 has one destination).
	    lassign [chan pipe] mySSHError writeErr
            lappend cmd 2>@ $writeErr
        } elseif {$options(-ssh-verbose)} {
            lappend cmd 2>@ stderr
        }

	::sshcomm::dlog 2 open $cmd
	set mySSH [open [list | {*}$cmd] w+]
	# UTF-8 on this end, whatever the local locale is. Input translation
	# stays "auto" as before; output is always a bare newline.
	::sshcomm::utf8-channel $mySSH -buffering line -translation {auto lf}
	# Until the optional control-channel handoff (Phase 3), all control I/O
	# (remote eval/lread/puts) runs over the SSH pipe.
	set myCtrlChan $mySSH

	if {$writeErr ne ""} {
	    # The ssh child now holds the write end; the parent must drop it so
	    # the read end reaches eof when ssh exits.
	    close $writeErr
	    ::sshcomm::utf8-channel $mySSHError -buffering line
	    fileevent $mySSHError readable [list $self remote read-error]
	}

	if {$options(-sudo) && $options(-sudo-askpass-path) eq ""} {
	    # XXX: This can block
            $self remote expect {^\[sudo\].*:}
            $self remote puts [{*}$options(-sudo-askpass-command)]
	}

	# ... and UTF-8 on the remote end, before anything else is sent.
	$self remote puts $::sshcomm::remoteInitScript

	set mySSH
    }
    
    method {remote expect} pattern {
        ::sshcomm::dlog 2 expect $pattern
        while {[gets $mySSH line] >= 0} {
            ::sshcomm::dlog 3 got $pattern
            if {[regexp $pattern $line]} return
            ::sshcomm::dlog 3 still waiting $pattern ...
        }
    }

    variable myEvalCnt 0
    # Poor man's rpc. Used while initial handshake and debugging.
    method {remote eval} command {
	if {$myCtrlMode eq "dead"} {
	    error "control channel is dead: $options(-host)"
	}
	set seq [incr myEvalCnt]
	::sshcomm::dlog 2 remote eval $seq [if {[string length $command] >= 200} {
            value [string range $command 0 200]...
        } else {
            set command
        }]

	# The reply is tagged "reply" and sent to the remote's control-output
	# channel ($::sshcomm::remote::ctrlOut). During the early handshake that
	# namespace does not exist yet, so fall back to stdout. After the Phase 3
	# handoff ctrlOut is the control socket; in pipe mode it stays stdout.
	puts $myCtrlChan [list apply [list {seq command} {
	    set rc [catch $command res]
	    set ch [expr {[info exists ::sshcomm::remote::ctrlOut]
			  ? $::sshcomm::remote::ctrlOut : "stdout"}]
	    puts $ch [list reply $seq $rc $res]
	    flush $ch
	}] $seq  $command]
        flush $myCtrlChan

	# In socket mode the reply is delivered asynchronously by the demux
	# reader ([control-readable]) keyed by $seq; otherwise read it back
	# synchronously from the pipe.
	set reply [if {$myCtrlMode eq "socket"} {
	    $self ctrl-await $seq
	} else {
	    $self remote lread
	}]
	if {[lindex $reply 0] ne "reply"} {
	    error "Remote Eval expected reply tag, got: $reply"
	}
	::sshcomm::dlog 2 remote eval GOT: $reply
	lassign $reply _tag rseq rcode result
	if {$rseq != $seq} {
	    error "Remote Eval seqno mismatch! $reply"
	}
	if {$rcode in {0 2}} {
	    return $result
	} else {
	    return -code $rcode $result
	}
    }

    # Wait (via the event loop) for the demux to deliver seq's reply, or for a
    # teardown sentinel set by [ctrl-lost]. Per-seq array element so concurrent
    # / out-of-order replies are safe (the pattern comm itself uses).
    method ctrl-await seq {
	set myPending($seq) 1
	if {![info exists myReply($seq)]} {
	    vwait [myvar myReply]($seq)
	}
	unset -nocomplain myPending($seq)
	set reply $myReply($seq)
	unset myReply($seq)
	set reply
    }

    # Demux reader for the control socket. Accumulates complete (possibly
    # multi-line) messages, classifies them, and routes replies to their seq.
    method control-readable sock {
	while {[gets $sock line] >= 0} {
	    append myCtrlPending $line \n
	    if {![info complete $myCtrlPending]} continue
	    set msg [string trimright $myCtrlPending \n]
	    set myCtrlPending ""
	    lassign [::sshcomm::classify-control-line $msg] kind a b c
	    switch -- $kind {
		reply { set myReply($a) [list reply $a $b $c] }
		keepalive {
		    set myLastKeepalive [clock seconds]
		    ::sshcomm::dlog 4 keepalive from $options(-host) $a $b
		}
		default { ::sshcomm::dlog 4 control other $options(-host) $a }
	    }
	}
	if {[eof $sock]} {
	    $self ctrl-lost "control socket eof"
	}
    }

    # The control channel died: stop reading and fail every pending remote eval
    # with an error so its vwait unwinds instead of hanging forever.
    method ctrl-lost reason {
	if {$myCtrlMode eq "dead"} return
	::sshcomm::dlog 1 control lost $options(-host) $reason
	set myCtrlMode dead
	catch {fileevent $myCtrlChan readable {}}
	foreach seq [array names myPending] {
	    if {![info exists myReply($seq)]} {
		set myReply($seq) [list reply $seq 1 "control channel lost: $reason"]
	    }
	}
    }

    method {remote lread} {} {
	set reply ""
	while {[gets $myCtrlChan line] >= 0} {
	    append reply $line
	    if {[info complete $reply]} break
	}
        set reply
    }

    method {remote puts} text {
	::sshcomm::dlog 3 remote puts [if {[string length $text] >= 200} {
            value [string range $text 0 200]...
        } else {
            set text
        }]
	puts $myCtrlChan $text
	flush $myCtrlChan
    }

    #
    # XXX:BUG This may not work when sshcomm::remote::keepalive is active.
    # use [comm::comm send $cid [sshcomm::definition $ns]], instead.
    #
    method {remote redefine} {args} {
	$self remote eval [$self current-definition]
    }

    method current-definition args {
	sshcomm::definition ::sshcomm {*}$options(-plugins) {*}$args
    }

    variable myRemoteHasOwnComm ""
    method {remote has-own-comm} {} {
	set myRemoteHasOwnComm
    }
    method {remote prereq} {} {
        if {[set rc [$self remote eval {list ok}]] ne "ok"} {
            error "Remote eval does not return 'ok': rc=$rc"
        }
	if {[catch {$self remote eval {package require comm}} error]} {
	    set myRemoteHasOwnComm no
	    $self remote eval [::sshcomm::definition ::comm]
	    $self remote eval [list package provide comm [package require comm]]
	    $self remote eval {package require comm}
	} else {
	    set myRemoteHasOwnComm yes
	}
	lassign [$self remote eval {list [pid] [encoding system]}] \
	    myRemotePid myRemoteEncoding
    }

    # What the remote tclsh reported right after the handshake.
    # [encoding system] there follows the remote locale (see -env): check it
    # here instead of assuming. The control pipe itself is always UTF-8.
    variable myRemotePid ""
    variable myRemoteEncoding ""
    method {remote pid} {} {
	set myRemotePid
    }
    method {remote encoding} {} {
	set myRemoteEncoding
    }

    method {remote setup} args {
        $self remote puts {
	    fconfigure stdout -buffering line
	    fconfigure stderr -buffering line
	}
	$self remote redefine
	set rport $options(-rport)
	if {$options(-via) ne "" && $rport eq ""} {
	    # A sub-connection is reached only through its parent's remote
	    # tclsh: let the server pick a free port itself (no probe, no race).
	    set rport 0
	}
        $self remote puts [list ::sshcomm::remote::setup $rport \
                               {*}[$self remote-config {*}$args]]
        set line [$self remote lread]
        ::sshcomm::dlog 3 remote::setup result $line
	if {[lindex $line 0] eq "ERROR" && [lindex $line 1] eq "listen"} {
	    # Most likely the port was taken after it had been probed.
	    return -code error -errorcode {SSHCOMM PORT remote-listen} \
		"remote tclsh on $options(-host) can not listen on port\
		 $rport: [lindex $line 2]"
	}
	if {![regexp {^OK port (\d+)$} $line -> port]
	    || ($rport != 0 && $port != $rport)} {
	    error "Unknown result: $line"
	}
	set options(-rport) $port
	if {$options(-control-channel) eq "socket"} {
	    # Hand control off to a dedicated socket while the pipe is still
	    # quiet (no async handler yet, first keepalive is 30s away), then let
	    # the pipe carry the remote tclsh's stdout for the application.
	    $self control-handoff
	    fileevent $mySSH readable [list $self remote app-output]
	} else {
	    fileevent $mySSH readable [list $self remote readable]
	}
	update idletask
        ::sshcomm::dlog 3 remote::setup success
	set mySSH
    }

    # The configuration handed to ::sshcomm::remote::setup.
    # The remote server is only ever reached at $options(-localhost) (the
    # destination of the ssh -L forward, or of the parent's splice for a
    # sub-connection), so by default it listens on that address only, not on
    # every interface. An explicit -listen-addr in -remote-config wins;
    # "-listen-addr *" restores the old listen-on-all-interfaces behavior.
    method remote-config args {
	set rconfig [list {*}$options(-remote-config) {*}$args]
	if {![dict exists $rconfig -listen-addr]} {
	    lappend rconfig -listen-addr $options(-localhost)
	}
	set rconfig
    }

    # host:port for ssh -L / -R; an IPv6 literal needs brackets there.
    proc host-port {host port} {
	if {[string match *:* $host]} {
	    set host "\[$host\]"
	}
	return $host:$port
    }

    # Move the control channel from the SSH pipe onto a dedicated, cookie-
    # authenticated forwarded socket. Runs while still in pipe mode, so the
    # cookie-add round-trip inside [forward new] uses the (quiet) pipe.
    method control-handoff {} {
	set sock [$self forward new control]
	# Read the confirmation line synchronously: nothing else is on this
	# socket yet (cf. [rchan socketpair] reading accept__raw's line).
	set line [gets $sock]
	if {[lindex $line 0] ne "control" || [lindex $line 1] ne "ready"} {
	    catch {close $sock}
	    error "control-channel handoff failed, got: $line"
	}
	::sshcomm::dlog 2 control handoff ok $options(-host) remote-pid [lindex $line 2]
	fconfigure $sock -blocking 0 -buffering line -translation lf -encoding utf-8
	set myCtrlChan $sock
	set myCtrlMode socket
	fileevent $sock readable [list $self control-readable $sock]
	set sock
    }

    # In socket mode the SSH pipe carries the remote tclsh's stdout. Drain it
    # (so it never blocks) and detect ssh death. The per-line app callback is
    # added in Phase 4; for now lines are just logged.
    method {remote app-output} {} {
	if {[gets $mySSH line] >= 0} {
	    if {$options(-on-remote-output) ne ""} {
		if {[catch {
		    uplevel #0 [list {*}$options(-on-remote-output) $line]
		} err]} {
		    ::sshcomm::dlog 1 on-remote-output error $options(-host) $err
		}
	    } else {
		::sshcomm::dlog 4 app-output $options(-host) $line
	    }
	}
	if {[eof $mySSH]} {
	    ::sshcomm::dlog 2 app-output eof $options(-host)
	    $self ctrl-lost "ssh pipe eof"
	}
    }

    # Captured ssh stderr (the remote tclsh's stderr, plus ssh's own
    # diagnostics) in -remote-stderr channel mode. Works in both control modes.
    method {remote read-error} {} {
	if {[gets $mySSHError line] >= 0} {
	    $self remote stderr-line $line
	}
	if {[eof $mySSHError]} {
	    ::sshcomm::dlog 3 remote-stderr eof $options(-host)
	    catch {fileevent $mySSHError readable {}}
	}
    }

    method {remote stderr-line} line {
	if {$options(-on-remote-stderr) ne ""} {
	    if {[catch {
		uplevel #0 [list {*}$options(-on-remote-stderr) $line]
	    } err]} {
		::sshcomm::dlog 1 on-remote-stderr error $options(-host) $err
	    }
	} else {
	    ::sshcomm::dlog 4 remote-stderr $options(-host) $line
	}
    }

    method {forward new} spec {
	set cookie [::sshcomm::gen-cookie]

	# [1] Register cookie via established ssh channel
        $self remote eval [list ::sshcomm::remote::cookie-add $cookie $spec]

	# [2] Open forwarding socket
	set sock [$self forward open]
	::sshcomm::dlog 3 new forward localSock $sock opened for $options(-host)

	# [3] Send the cookie. Without it, remote will reject connection.
        ::sshcomm::dlog 3 emit cookie $cookie
	puts $sock $cookie
	flush $sock

        set sock
    }

    # A fresh byte stream to the remote server socket: through the ssh -L
    # forward, or (sub-connection) through a raw channel of the parent which
    # the parent's remote tclsh splices to our server on the remote loopback.
    method {forward open} {} {
	if {$options(-via) eq ""} {
	    return [socket $options(-localhost) $options(-lport)]
	}
	lassign [$options(-via) rchan socketpair] localSock remoteSock
	$options(-via) remote eval \
	    [list ::sshcomm::remote::splice-connect $remoteSock \
		 $options(-localhost) $options(-rport)]
	set localSock
    }

    #========================================
    # Sub-connections: a second tclsh on the same remote host, launched by
    # the remote tclsh of this connection (typically through `sudo -A`).

    # $conn subconnection ?-launcher cmdPrefix? ?connection options...?
    method subconnection args {
	set child [::sshcomm::connection %AUTO% -host $options(-host) \
		       -tclsh $options(-tclsh) \
		       -remote-config $options(-remote-config) \
		       -on-disconnect $options(-on-disconnect) \
		       -env [$self remote-env] \
		       {*}$args -via $self]
	lappend myChildren $child
	set child
    }

    # $conn sudo ?-user name? ?connection options...?
    # A root (or -user) tclsh on the remote host. The password, if sudo
    # wants one, is asked through -askpass-relay.
    method sudo args {
	set launcher [list sudo -A]
	if {[dict exists $args -user]} {
	    lappend launcher -u [dict get $args -user]
	    set args [dict remove $args -user]
	}
	# -env goes to sudo itself: `sudo -A NAME=value... tclsh`.
	$self subconnection -launcher $launcher -env-style sudo {*}$args
    }

    method children {} {
	set myChildren
    }

    method child-forget child {
	set i [lsearch -exact $myChildren $child]
	if {$i >= 0} {
	    set myChildren [lreplace $myChildren $i $i]
	}
    }

    # [remote open] of a sub-connection.
    method {via open} {} {
	set via $options(-via)
	lassign [$via rchan socketpair] localSock remoteSock
	# No shell is involved here ($cmd is exec'ed as is): no quoting.
	set assign [::sshcomm::env-assignments [$self remote-env]]
	if {![llength $assign]} {
	    set cmd [list {*}$options(-launcher) $options(-tclsh)]
	} elseif {$options(-env-style) eq "sudo"} {
	    set cmd [list {*}$options(-launcher) {*}$assign $options(-tclsh)]
	} else {
	    set cmd [list env {*}$assign {*}$options(-launcher) $options(-tclsh)]
	}
	if {$options(-on-disconnect) eq "hup"} {
	    # Our watcher hangs up a whole session: give this tclsh one of
	    # its own, or destroying the sub-connection alone would take the
	    # parent's remote tclsh along. (When the parent goes away, the
	    # sockets relayed by it close, and our watcher fires as well.)
	    set cmd [linsert $cmd 0 setsid]
	}
	::sshcomm::dlog 2 via open $cmd
	$via remote eval [list ::sshcomm::remote::spawn-relay $remoteSock $cmd]

	set mySSH $localSock
	set myCtrlChan $mySSH
	::sshcomm::utf8-channel $mySSH -buffering line -translation lf
	puts $mySSH $::sshcomm::remoteInitScript
	puts $mySSH {
	    fconfigure stdout -buffering line
	    puts [list sshcomm-ready [pid]]
	}
	flush $mySSH

	# The launcher may be asking for a password right now, and that
	# question arrives through *our* event loop (askpass relay). So wait
	# for the first line with vwait, never with a blocking [gets].
	set vn [myvar myViaReady]
	fconfigure $mySSH -blocking 0
	set ready 0
	while {!$ready} {
	    if {[gets $mySSH line] >= 0} {
		if {[string match "sshcomm-ready *" $line]} {
		    set ready 1
		} else {
		    ::sshcomm::dlog 2 via open: ignored $line
		}
	    } elseif {[eof $mySSH]} {
		break
	    } else {
		set $vn ""
		fileevent $mySSH readable [list set $vn 1]
		vwait $vn
		fileevent $mySSH readable {}
	    }
	}
	if {!$ready} {
	    catch {close $mySSH}
	    set mySSH ""
	    set myCtrlChan ""
	    error "sub-connection launcher failed on $options(-host): $cmd"
	}
	fconfigure $mySSH -blocking 1
	::sshcomm::dlog 2 via open ok $options(-host) $line
	set mySSH
    }

    #========================================
    # askpass relay (local side). See -askpass-relay.

    # Open the local listener. Returns {port cookie}.
    method {askpass-relay listen} {} {
	if {$myAskpassServer eq ""} {
	    set myAskpassCookie [::sshcomm::gen-cookie]
	    set myAskpassServer [socket -server [mymethod askpass-relay accept] \
				     -myaddr $options(-localhost) 0]
	    set myAskpassLPort [lindex [fconfigure $myAskpassServer -sockname] end]
	}
	list $myAskpassLPort $myAskpassCookie
    }

    # Install the helper script on the remote and export SUDO_ASKPASS there.
    method {askpass-relay install} {} {
	set myAskpassPath [$self remote eval \
			       [list ::sshcomm::remote::askpass-install \
				    $options(-askpass-rport) $myAskpassCookie \
				    $options(-askpass-relay-dir)]]
    }

    method {askpass-relay path} {} {
	set myAskpassPath
    }

    # Protocol (line based): cookie, then "askpass <hex of utf-8 prompt>".
    # Reply: "ok <hex of utf-8 password>" or "cancel". Both request lines are
    # read without blocking, length-capped and with a timeout.
    method {askpass-relay accept} {sock addr port} {
	::sshcomm::dlog 3 askpass-relay connection from $addr:$port
	::sshcomm::remote::read-cookie $sock \
	    [mymethod askpass-relay got-cookie $sock]
    }

    method {askpass-relay got-cookie} {sock status cookie} {
	if {$status ne "ok" || $cookie ne $myAskpassCookie} {
	    ::sshcomm::dlog 1 askpass-relay rejected $options(-host) $status
	    catch {close $sock}
	    return
	}
	::sshcomm::remote::read-cookie $sock \
	    [mymethod askpass-relay got-request $sock] 65536
    }

    method {askpass-relay got-request} {sock status line} {
	if {$status ne "ok" || ![regexp {^askpass ([0-9a-f]*)$} $line -> hex]} {
	    ::sshcomm::dlog 1 askpass-relay bad request $options(-host) $status
	    catch {close $sock}
	    return
	}
	set prompt [encoding convertfrom utf-8 [binary format H* $hex]]
	lappend myAskpassQueue [list $sock $prompt]
	$self askpass-relay pump
    }

    # Serve the queued requests one at a time: the callback usually runs a
    # nested event loop (a dialog), during which more requests may arrive.
    method {askpass-relay pump} {} {
	if {$myAskpassBusy} return
	set myAskpassBusy 1
	while {[llength $myAskpassQueue]} {
	    set myAskpassQueue [lassign $myAskpassQueue item]
	    lassign $item sock prompt
	    ::sshcomm::dlog 2 askpass-relay asking $options(-host) $prompt
	    set cmd $options(-askpass-relay-command)
	    if {$cmd eq ""} {
		set cmd ::sshcomm::askpass-relay-ask
	    }
	    set reply cancel
	    if {[catch {uplevel #0 [list {*}$cmd $self $prompt]} pw]} {
		::sshcomm::dlog 1 askpass-relay command error $options(-host) $pw
	    } elseif {$pw ne ""} {
		binary scan [encoding convertto utf-8 $pw] H* hex
		set reply "ok $hex"
		unset hex
	    }
	    unset pw
	    catch {
		fconfigure $sock -blocking 1 -translation lf
		puts $sock $reply
		close $sock
	    }
	    unset reply
	}
	set myAskpassBusy 0
    }

    variable myCommDict; array set myCommDict {}
    method {comm new} {} {

        set sock [$self forward new comm]

	set cid [$self comm init $sock]
	# Too much?
	proc ::$cid args "comm::comm send [list $cid] \$args"

	set cid
    }

    method {comm init} sock {
	# To emulate ::comm::commConnect
	if {[llength [info commands ::$sock]]} {
	    ::sshcomm::dlog 1 warning "socket command confliction for $sock"\
		host $options(-host)
	    rename ::$sock ""
	}

	set chan ::comm::comm; # XXX: ok??
	::comm::comm new $sock
	# The counter is shared by all the connections to a host (including
	# sub-connections): comm ids must be unique process-wide.
	set cid [list [incr ::sshcomm::lastCommID($options(-host))] \
		     $options(-host)]
	set myCommDict($cid) $sock

	::comm::commNewConn $chan $cid $sock
	puts $sock [list $::comm::comm(offerVers) $::comm::comm($chan,port)]
	set ::comm::comm($chan,vers,$cid) $::comm::comm(defVers)
	flush $sock
	set cid
    }
    method {comm forget} cid {
	::sshcomm::dlog 2 comm shutdown $cid
	::comm::comm shutdown $cid

	# Workaround for proc collision.
	set sock $myCommDict($cid)
	array unset myCommDict($cid)
	if {[llength [info commands ::$sock]]} {
	    rename ::$sock ""
	}
    }
    method {comm list} {} {
	array names myCommDict
    }

    # keepalive
    # control response
    method {remote readable} {} {
	if {[gets $mySSH line] >= 0} {
	    ::sshcomm::dlog 4 from $options(-host) "GOT($line)"
	}
	if {[eof $mySSH]} {
	    ::sshcomm::dlog 4 closing ssh $options(-host)
	    close $mySSH
	}
    }

    #========================================

    # The port forwards, as ssh options.
    #
    # Each one names its bind address ($options(-localhost)). Without it ssh
    # (-L) and sshd (-R) try both 127.0.0.1 and ::1 and are content when
    # either can be bound: when somebody else holds 127.0.0.1:PORT, the
    # forward lives on [::1]:PORT only, and whoever connects to 127.0.0.1 --
    # we with the comm cookie, the askpass helper with its cookie -- talks to
    # that somebody. With the address given the forward fails instead, and
    # ExitOnForwardFailure makes ssh exit before the remote command is
    # started, so nothing is sent to anyone. [connect] then retries.
    method forwarder {} {
	set localhost $options(-localhost)
	set fw [list -L [host-port $localhost \
			     $options(-lport)]:[host-port $localhost \
						    $options(-rport)]]
	if {$options(-askpass-relay)} {
	    lappend fw -R [host-port $localhost \
			       $options(-askpass-rport)]:[host-port $localhost \
							      $myAskpassLPort]
	}
	set platform $options(-sshcmd-platform)
	if {$platform eq ""} {
	    set platform $::tcl_platform(platform)
	}
	if {$platform ne "windows"} {
	    # (plink has no such option.)
	    lappend fw -o ExitOnForwardFailure=yes
	}
	set fw
    }

    method probe-remote-port host {
	lindex [$self probe-remote-ports $host 1] 0
    }

    # Find $count distinct free ports on the remote, in one ssh run. They
    # are probed on the address the remote server will listen on.
    method probe-remote-ports {host {count 1}} {
	sshcomm::varbackup old options(-forwardx11) no
	set sockOpts {}
	set addr [dict get [$self remote-config] -listen-addr]
	if {$addr ni {"" *}} {
	    lappend sockOpts -myaddr $addr
	}
	set cmd [$self sshcmd {*}$host]
        lappend cmd $options(-tclsh) << [format {
	    set sockOpts %s
	    set socks {}
	    set ports {}
	    for {set i 0} {$i < %d} {incr i} {
		set s [socket -server {apply {args {}}} {*}$sockOpts 0]
		lappend socks $s
		lappend ports [lindex [fconfigure $s -sockname] end]
	    }
	    foreach s $socks {close $s}
	    puts $ports
	} [list $sockOpts] $count]
	::sshcomm::dlog 2 probe-remote-ports $cmd
	update
	set ports [lindex [split [exec -ignorestderr {*}$cmd] \n] end]
	update idletask
	if {[llength $ports] != $count} {
	    error "Can't probe remote ports on $host: $ports"
	}
	set ports
    }

    method sshcmd args {
        set sshcmd [if {$options(-sshcmd) ne ""} {
            list {*}$options(-sshcmd) {*}$args
	} else {
            set platform [if {$options(-sshcmd-platform) ne ""} {
                set options(-sshcmd-platform)
            } else {
                set ::tcl_platform(platform)
            }]
	    $self $platform sshcmd {*}$args
	}]
        ::sshcomm::dlog 3 sshcmd $sshcmd
        set sshcmd
    }
    option -sshcmd-platform ""
    option -sshcmd-platform-options "";	# EXPERIMENTAL: mainly for [gcloud sshcmd]; rarely used, untested
    option -strict-host-key-checking yes
    option -forwardx11 yes
    option -prefer-git-ssh yes
    option -ssh-options ""
    method {unix sshcmd} {args} {
        set host [lindex $args end]
        set prefix [lreplace $args end end]

        set vn ::env(GIT_SSH)
        set cmd [if {$options(-prefer-git-ssh) && [info exists $vn]} {
            list [set $vn]
        } else {
            list ssh
        }]
        lappend cmd {*}$options(-ssh-options)
        lappend cmd -o \
            StrictHostKeyChecking=$options(-strict-host-key-checking)\
            -T
	if {$options(-forwardx11)
	    && [info exists ::env(DISPLAY)]
	    && $::env(DISPLAY) ne ""} {
	    lappend cmd -Y
	} else {
	    lappend cmd -x
	}
        lassign [parse-host-port $host] host port
        if {$port ne ""} {
            lappend cmd -p $port
        }
	list {*}$cmd {*}$prefix $host
    }
    method {windows sshcmd} {args} {
        set host [lindex $args end]
        set prefix [lreplace $args end end]
        set cmd [list plink]
        lassign [parse-host-port $host] host port
        if {$port ne ""} {
            lappend cmd -P $port
        }
	list {*}$cmd {*}$prefix $host
    }

    # EXPERIMENTAL: [gcloud sshcmd] is rarely used and intentionally has no
    # test coverage. See docs/todo/improvement-notes.md (status: experimental).
    method {gcloud sshcmd} args {
        # puts [list args: $args]
        set host [lindex $args end]
        set forwarder [lreplace $args end end]
        # puts [list -> host: $host prefix: $prefix]

        set vn ::env(GIT_SSH)
        set cmd [if {$options(-prefer-git-ssh) && [info exists $vn]} {
            list [set $vn]
        } else {
            list gcloud compute ssh {*}$options(-sshcmd-platform-options)
        }]

        if {$forwarder ne ""} {
            lappend cmd --ssh-flag=[join $forwarder]
        }

        lappend opts {*}$options(-ssh-options)
        lappend opts -o \
            StrictHostKeyChecking=$options(-strict-host-key-checking)\
            -T
        if {$options(-forwardx11)
            && [info exists ::env(DISPLAY)]
            && $::env(DISPLAY) ne ""} {
            lappend opts -X
        } else {
            lappend opts -x
        }
        lassign [parse-host-port $host] host port
        if {$port ne ""} {
            lappend opts -p $port
        }
        list {*}$cmd $host -- {*}$opts
    }

    proc parse-host-port hostSpec {
        if {[regexp {^([^:]+):(\d+)$} $hostSpec -> host port]} {
            list $host $port
        } else {
            list $hostSpec
        }
    }
}

snit::method sshcomm::connection {rchan open} {cid fileName {access "r"}} {
    if {$access ne "r"} {
        error "Currently only access=r is supported"
    }
    
    $self rchan reader $cid [list apply {fileName {
        open $fileName
    }} $fileName]
}

snit::method sshcomm::connection {rchan reader} {cid script} {
    
    set remoteChan [::comm::comm send $cid $script]
    
    ::sshcomm::dlog 3 rchan reader remoteChan $remoteChan

    lassign [$self rchan socketpair] localSock remoteSock

    set chs [list $remoteChan $remoteSock]

    ::comm::comm send $cid [list apply {chs {
        lassign $chs fh sock
        chan close $sock read
        
        chan copy $fh $sock -command [list ::sshcomm::close-all $chs]

    }} $chs]

    return $localSock
}

snit::method sshcomm::connection {rchan socketpair} {} {

    set localSock [$self forward new raw]

    lassign [gets $localSock] _ remoteSock
    
    ::sshcomm::dlog 3 rchan socketpair received remoteSock $remoteSock

    list $localSock $remoteSock
}

#========================================

proc ::sshcomm::definition-of-proc {proc} {
    set args {}
    foreach var [info args $proc] {
	if {[info default $proc $var default]} {
	    lappend args [list $var $default]
	} else {
	    lappend args $var
	}
    }
    list proc $proc $args [info body $proc]
}

proc ::sshcomm::definition {{ns {}} args} {
    if {$ns eq ""} {
	set ns [namespace current]
    }
    array set seen {}
    set result {}
    foreach ns [list $ns {*}$args] {
	if {[info exists seen($ns)]} continue
	set seen($ns) 1
	foreach n [namespace-ancestry $ns] {
	    append result [list namespace eval $n {}]\n
	}
	foreach proc [info procs [set ns]::*] {
	    append result [definition-of-proc $proc]\n
	}
	foreach vn [info vars [set ns]::*] {
	    if {![info exists $vn]} {
		# really??
		continue
	    } elseif {[array exists $vn]} {
		append result [list array set $vn [array get $vn]]\n
	    } else {
		append result [list set $vn [set $vn]]\n
	    }
	}
	if {[llength [set pats [namespace eval $ns [list namespace export]]]]} {
	    append result [list namespace eval $ns \
			       [list namespace export {*}$pats]]\n
	}
	if {[namespace ensemble exists $ns]} {
	    set ensemble [namespace ensemble configure $ns]
	    dict unset ensemble -namespace
	    # -parameters is not available in 8.5
	    foreach drop [list -parameters] {
		if {![dict exists $ensemble $drop]
		    || [dict get $ensemble $drop] ne ""} continue
		dict unset ensemble $drop
	    }
	    append result [list namespace eval $ns \
			       [list namespace ensemble create {*}$ensemble]]\n
	}
	foreach ns [namespace children $ns] {
	    # puts "ns=$ns"
	    append result [definition $ns]\n
	}
    }
    set result
}

proc ::sshcomm::namespace-ancestry ns {
    set result {}
    while {$ns ne "" && $ns ne "::"} {
	set result [linsert $result 0 $ns]
	set ns [namespace parent $ns]
    }
    set result
}

#########################################
# Remote
#

# XXX: This should be snit too, but remote migration of snit::type is not yet...
namespace eval ::sshcomm::remote {
    variable config; array set config {}

    variable authCookie; array set authCookie {}
    variable myServerSock ""

    # Rejected peers, for diagnostics: "addr" or "addr,port" -> count.
    # Bounded by [note-attacker].
    variable attackers; array set attackers {}

    # Non-loopback addresses the server socket is bound to (see [setup]);
    # peers from these are accepted in addition to loopback.
    variable allowedPeers {}

    ::variable myCommandLine {}

    variable cookieReader; array set cookieReader {}

    # Where control-channel output (remote eval replies, keepalive) is written.
    # Defaults to stdout (the SSH pipe); rebound to the control socket by
    # [accept__control] after the Phase 3 handoff.
    variable ctrlOut stdout

    # Directory of the installed askpass helper (removed at exit), if any.
    variable askpassDir ""

    # Sockets handed to the disconnect watchers ([accept__watch]).
    variable watchSocks {}

    # Half-closed state of the [splice]d channel pairs.
    variable spliceState; array set spliceState {}
}

proc ::sshcomm::remote::x args {
    dputs "remote-server: $args"
    uplevel 1 $args
}
proc ::sshcomm::remote::setup {port args} {
    variable config; array set config $args

    x package require comm
    x comm::comm destroy

#    interp bgerror {} [list apply {{msg dict} {
#	puts "ERROR($msg) $dict"
#	exit
#    }}]

    # -listen-addr: the address to listen on. "*" (or nothing at all, as old
    # callers do) means every interface. The local side passes its -localhost
    # by default, see [sshcomm::connection remote-config].
    set sockOpts {}
    if {[set addr [cget -listen-addr ""]] ni {"" *}} {
	lappend sockOpts -myaddr $addr
    }
    variable myServerSock
    if {[catch {
	x socket -server [namespace current]::accept {*}$sockOpts $port
    } myServerSock]} {
	# Typically: the port was taken after the local side had probed it.
	# Say so instead of leaving the local side waiting for the "OK".
	set msg $myServerSock
	set myServerSock ""
	x puts [list ERROR listen $msg]
	return
    }
    variable allowedPeers {}
    foreach {a h p} [fconfigure $myServerSock -sockname] {
	if {$a ni {0.0.0.0 ::}} {
	    lappend allowedPeers $a
	}
    }
    if {$port == 0} {
	# The caller let us pick: report the port we really got.
	set port [lindex [fconfigure $myServerSock -sockname] end]
    }

    x after 30000 [list [namespace current]::keepalive 30000]
    x fileevent stdin readable [list [namespace current]::control stdin]
    x puts [list OK port $port]

    # ↓Required to avoid reading from stdin
    x vwait [namespace current]::forever
}

proc ::sshcomm::remote::accept {sock addr port} {
    dputs "connected from $addr:$port"
    # Defense in depth: even when listening on every interface, only peers
    # on this host are served.
    if {![peer-allowed $addr]} {
	note-attacker $addr
	close $sock
	dputs " -> closed"
	return
    }
    # Read the cookie without blocking the event loop, with a length cap and a
    # timeout: a hostile (but local) peer must not stall the server nor send an
    # unbounded line. Dispatch continues in [accept-cookie].
    read-cookie $sock [list [namespace current]::accept-cookie $sock $addr $port]
}

# Is a connection from $addr acceptable? Loopback always is; so is an
# address the server was explicitly bound to (a connection from this host to
# its own address carries that address as its source).
proc ::sshcomm::remote::peer-allowed addr {
    variable allowedPeers
    expr {[string match 127.* $addr] || $addr eq "::1"
	  || [string match ::ffff:127.* $addr] || $addr in $allowedPeers}
}

# Count a rejected peer. The table is dropped when it grows past $max keys,
# so that a port scanner can not make the remote tclsh grow without bound.
proc ::sshcomm::remote::note-attacker {key {max 1000}} {
    variable attackers
    if {![info exists attackers($key)] && [array size attackers] >= $max} {
	array unset attackers
    }
    incr attackers($key)
}

proc ::sshcomm::remote::accept-cookie {sock addr port status cookie} {
    set rc [catch {
	if {$status ne "ok"} {
	    note-attacker $addr,$port
	    close $sock
	    dputs " -> cookie read $status, closed"
	    return
	}
	dputs " -> got cookie: $cookie"

	if {![cookie-del $cookie kind]} {
	    note-attacker $addr,$port
	    close $sock
	    dputs " -> no such cookie, closed"
	    return
	}

	# Hand a plain blocking socket to the kind handler, as before
	# (read-cookie left it non-blocking).
	fconfigure $sock -blocking 1

        set cmdName ::sshcomm::remote::accept__$kind
	dputs accept handler $cmdName
        if {[info commands $cmdName] eq ""} {
            error "Can't find accept handler for kind $kind: $sock $addr $port"
        }
        $cmdName $sock $addr $port

	dputs connected
    } error]

    if {$rc && $rc != 2} {
        dputs $error
	after idle [list apply [list {sock error ei} {
	    puts "ERROR(remote::accept): $error\n$ei"
	    close $sock
	}] $sock $error $::errorInfo]
    }
}

# Read one newline-terminated cookie line from $sock without blocking the event
# loop, capped at $maxlen bytes and giving up after $timeout ms. Eventually
# calls: {*}$doneCmd <status> <cookie>   status: ok | overflow | timeout | eof
# (a complete line at eof without trailing newline still reports "ok", matching
#  the original blocking [gets]; a truly empty close reports "eof").
proc ::sshcomm::remote::read-cookie {sock doneCmd {maxlen 4096} {timeout 10000}} {
    variable cookieReader
    fconfigure $sock -blocking 0 -buffering line -translation auto
    set cookieReader($sock,done) $doneCmd
    set cookieReader($sock,timer) [after $timeout \
        [list [namespace current]::read-cookie-finish $sock timeout]]
    fileevent $sock readable [list [namespace current]::read-cookie-step $sock $maxlen]
}

proc ::sshcomm::remote::read-cookie-step {sock maxlen} {
    set n [gets $sock line]
    if {$n >= 0} {
	read-cookie-finish $sock ok [string trimright $line \r]
    } elseif {[eof $sock]} {
	read-cookie-finish $sock eof
    } elseif {[chan pending input $sock] > $maxlen} {
	read-cookie-finish $sock overflow
    }
}

proc ::sshcomm::remote::read-cookie-finish {sock status {cookie ""}} {
    variable cookieReader
    if {![info exists cookieReader($sock,done)]} return
    after cancel $cookieReader($sock,timer)
    catch {fileevent $sock readable {}}
    set doneCmd $cookieReader($sock,done)
    array unset cookieReader $sock,*
    uplevel #0 [list {*}$doneCmd $status $cookie]
}

proc ::sshcomm::remote::accept__raw {sock addr port} {
    puts $sock [list raw $sock $addr $port]
    flush $sock
}

proc ::sshcomm::remote::accept__comm {sock addr port} {
    # new だけじゃ、 commCollect が set されない！
    # commNewConn を呼ぶ必要がある
    # それは commConnect か, commIncoming か、どちらかから呼ばれる
    ::comm::comm new $sock
    dputs "Now channels = $::comm::comm(chans)"
    ::comm::commIncoming ::$sock $sock $addr $port
}

# Promote this socket to *the* control channel (the Phase 3 handoff): control
# commands now arrive here instead of stdin, and control output (remote eval
# replies + keepalive) is redirected here from stdout. stdin is released so the
# remote tclsh's stdin/stdout become free for the application.
proc ::sshcomm::remote::accept__control {sock addr port} {
    variable ctrlOut
    fconfigure $sock -blocking 0 -buffering line -translation lf -encoding utf-8
    set ctrlOut $sock
    fileevent stdin readable {}
    fileevent $sock readable [list [namespace current]::control $sock]
    # Confirmation line the local side reads (blocking) to know the handoff took.
    puts $sock [list control ready [pid]]
    flush $sock
    dputs "control channel handoff: stdin released, ctrlOut=$sock"
}

#========================================
# askpass relay (remote side). See the -askpass-relay option.

# The per-user runtime directory (a tmpfs under systemd-logind).
proc ::sshcomm::remote::askpass-basedir {} {
    set candidates {}
    if {[info exists ::env(XDG_RUNTIME_DIR)] && $::env(XDG_RUNTIME_DIR) ne ""} {
	lappend candidates $::env(XDG_RUNTIME_DIR)
    }
    if {![catch {exec id -u} uid]} {
	lappend candidates /run/user/$uid
    }
    foreach dir $candidates {
	if {[file isdirectory $dir] && [file owned $dir] && [file writable $dir]} {
	    return $dir
	}
    }
    error "askpass-relay: no per-user runtime directory (\$XDG_RUNTIME_DIR\
	   or /run/user/UID) on [info hostname]. Specify -askpass-relay-dir"
}

# Write the helper into $basedir/sshcomm-<pid>/askpass (0700 dir, 0700 file)
# and export it as SUDO_ASKPASS. The file holds the relay port and a cookie,
# never a password. Returns the helper path.
proc ::sshcomm::remote::askpass-install {port cookie {basedir ""}} {
    variable askpassDir
    if {$basedir eq ""} {
	set basedir [askpass-basedir]
    }
    set dir [file join $basedir sshcomm-[pid]]
    file mkdir $dir
    # $basedir may be a shared place like /tmp when given explicitly: make
    # sure nobody else prepared this directory (or a symlink) for us.
    file lstat $dir st
    if {$st(type) ne "directory" || ![file owned $dir]} {
	error "askpass-relay: $dir is not a directory of our own"
    }
    file attributes $dir -permissions rwx------
    set path [file join $dir askpass]
    file delete -- $path
    # 448 == 0700 (spelled in decimal: Tcl 9 no longer reads 0700 as octal).
    set fh [open $path {WRONLY CREAT EXCL} 448]
    puts $fh [askpass-script $port $cookie]
    close $fh
    set askpassDir $dir
    set ::env(SUDO_ASKPASS) $path
    trace add execution ::exit enter [namespace current]::askpass-cleanup
    dputs "askpass helper installed: $path"
    set path
}

proc ::sshcomm::remote::askpass-cleanup args {
    variable askpassDir
    if {$askpassDir ne ""} {
	catch {file delete -force -- $askpassDir}
	set askpassDir ""
    }
}

# The helper sudo runs as "$SUDO_ASKPASS prompt". It does not involve the
# remote tclsh at all (which may be blocked in [exec sudo ...]): it connects
# to the `ssh -R` forward and so talks to the local side directly.
proc ::sshcomm::remote::askpass-script {port cookie} {
    string map [list @TCLSH@ [info nameofexecutable] \
		    @PORT@ $port @COOKIE@ $cookie] {#!@TCLSH@
# Generated by sshcomm (-askpass-relay). Removed when the connection ends.
if {[catch {
    binary scan [encoding convertto utf-8 [lindex $argv 0]] H* hex
    set s [socket 127.0.0.1 @PORT@]
    fconfigure $s -translation lf -buffering line
    puts $s @COOKIE@
    puts $s "askpass $hex"
    set reply [string trim [gets $s]]
    close $s
} err]} {
    puts stderr "sshcomm askpass-relay: $err"
    exit 1
}
if {![regexp {^ok ([0-9a-f]+)$} $reply -> hex]} {
    exit 1
}
fconfigure stdout -translation binary
puts -nonewline stdout [binary format H* $hex]\n
exit 0}
}

#========================================
# Sub-connection support: this tclsh plays the role of ssh for another tclsh
# on the same host (see [sshcomm::connection subconnection]).

# Launch $cmd and connect its stdin/stdout to $sock (a raw forwarded socket).
proc ::sshcomm::remote::spawn-relay {sock cmd} {
    set pipe [open [list | {*}$cmd 2>@ stderr] r+]
    dputs "spawn-relay: $cmd -> $pipe pid [pid $pipe]"
    splice $sock $pipe
    pid $pipe
}

# Connect $sock (a raw forwarded socket) to a server on this host.
proc ::sshcomm::remote::splice-connect {sock host port} {
    set peer [socket $host $port]
    splice $sock $peer
    set peer
}

# Copy both ways between two channels, in the background. EOF of one
# direction half-closes the other end; both are closed when both are done.
proc ::sshcomm::remote::splice {a b} {
    variable spliceState
    foreach ch [list $a $b] {
	fconfigure $ch -translation binary -blocking 0 -buffering none
    }
    set spliceState($a,$b) 2
    fcopy $a $b -command [list [namespace current]::splice-done $a $b $a $b]
    fcopy $b $a -command [list [namespace current]::splice-done $a $b $b $a]
}

proc ::sshcomm::remote::splice-done {a b from to args} {
    variable spliceState
    set vn spliceState($a,$b)
    if {![info exists $vn]} return
    dputs "splice-done: $from -> $to $args"
    if {[incr $vn -1] > 0 && ![catch {chan close $to write}]} return
    unset $vn
    foreach ch [list $a $b] {
	catch {close $ch}
    }
}

#========================================
# -on-disconnect hup (remote side).

# The socket of a "watch" forward is handed to a watcher process as its
# stdin. Nothing is ever sent on it: its EOF means that the local side, the
# ssh client or the network is gone. The watcher does not depend on this
# tclsh, which may be blocked in [exec] at that moment.
proc ::sshcomm::remote::accept__watch {sock addr port} {
    variable watchSocks
    if {[catch {watch-spawn $sock} result]} {
	puts $sock [list watch error $result]
	flush $sock
	close $sock
	return
    }
    puts $sock [list watch ready $result]
    flush $sock
    # Keep our end open, untouched. Tcl's [close] of a socket does a
    # shutdown(SHUT_RD), which acts on the socket the watcher shares with us:
    # closing here would give the watcher its EOF at once. (So it also fires
    # when this tclsh exits, which is just as well.)
    lappend watchSocks $sock
}

# Start the watcher: wait for EOF on $sock, give this tclsh a moment to exit
# by itself (it also sees the disconnect, and cleans up), remove the askpass
# helper directory in case it could not, then send SIGHUP to every process
# of our session -- what a terminal hangup would do, had ssh allocated a pty.
# Its own stdout and stderr go to /dev/null, so that it never holds the ssh
# session open itself. It ignores SIGHUP (and so does the pkill it becomes):
# should two watchers ever fire in one session, they must not kill each
# other before either is done. Returns {watcher-pid session-id}.
proc ::sshcomm::remote::watch-spawn sock {
    variable askpassDir
    if {[auto_execok pkill] eq ""} {
	error "pkill not found on [info hostname]"
    }
    set sid [string trim [exec ps -o sid= -p [pid]]]
    if {![string is integer -strict $sid] || $sid <= 1} {
	error "can not determine the session id: $sid"
    }
    set pid [exec sh -c {
	trap '' HUP
	cat >/dev/null
	sleep 1
	[ -n "$2" ] && rm -rf -- "$2"
	exec pkill -HUP -s "$1"
    } sshcomm-watch $sid $askpassDir <@ $sock >/dev/null 2>/dev/null &]
    dputs "disconnect watcher: pid $pid, session $sid"
    list $pid $sid
}

proc ::sshcomm::remote::cookie-add {cookie {spec "comm"}} {
    variable authCookie
    x set authCookie($cookie) [list $spec [clock seconds]]
    set spec
}

proc ::sshcomm::remote::cookie-del {cookie {specVar ""}} {
    if {$specVar ne ""} {
        upvar 1 $specVar spec
    }
    variable authCookie
    set vn authCookie($cookie)
    if {[info exists $vn]} {
        lassign [set $vn] spec
	unset $vn
	return 1
    } else {
	return 0
    }
}

proc ::sshcomm::remote::cget {name default} {
    variable config
    set vn config($name)
    if {[info exists $vn]} {
	set $vn
    } else {
	set default
    }
}

proc ::sshcomm::remote::dputs {args} {
    if {![cget -verbose no]} return
    puts stderr [join $args]
}

proc ::sshcomm::remote::keepalive msec {
    variable ctrlOut
    puts $ctrlOut [list keepalive [pid] [clock seconds]]
    flush $ctrlOut
    after $msec [list [namespace current]::keepalive $msec]
}

proc ::sshcomm::remote::control {fh args} {
    variable myCommandLine

    set count [gets $fh line]
    if {$count < 0} {
	# On a non-blocking socket (the control channel), gets returns -1 both
	# for a partial line (still buffering) and for real eof. Only exit on
	# real eof; a partial line just waits for the next readable event.
	if {[eof $fh]} {
	    close $fh
	    exit
	}
	return
    }
    if {$count == 0} return
    dputs "control got line: $line"

    append myCommandLine $line\n

    if {$myCommandLine ne "" && [info complete $myCommandLine]} {
        set cmd $myCommandLine
        set myCommandLine {}
        dputs "control eval command: $cmd"
	set rc [catch [list uplevel \#0 $cmd] error]
	if {$rc} {
	    puts stderr "ERROR($error) $::errorInfo"
	    exit
	}
    }
}

proc ::sshcomm::remote::fread {fn args} {
    set fh [open $fn]
    if {[llength $args]} {
	fconfigure $fh {*}$args
    }
    set data [read $fh]
    close $fh
    set data
}

#========================================
# Deprecated API.
namespace eval ::sshcomm::client {
    proc create host {
	::sshcomm::comm $host
    }
}
namespace eval ::sshcomm {
    proc sshcmd {} {
	if {$::tcl_platform(platform) eq "windows"} {
	    return plink
	} else {
	    list ssh -o StrictHostKeyChecking=true -T
	}
    }
}
#========================================

package provide sshcomm 0.4

