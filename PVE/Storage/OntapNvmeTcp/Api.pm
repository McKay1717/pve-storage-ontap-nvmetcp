package PVE::Storage::OntapNvmeTcp::Api;

# Copyright (C) 2026 Nicolas I. (McKay1717) <https://github.com/McKay1717>
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as published
# by the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

use strict;
use warnings;

use HTTP::Request;
use HTTP::Status ();
use JSON;
use LWP::UserAgent;
use MIME::Base64;
use Time::HiRes ();
use URI::Escape;

# ONTAP REST API client for NVMe/TCP storage plugin.
# Manages volumes, namespaces, subsystems, consistency groups,
# and snapshots via the ONTAP REST API (9.10.1+) over HTTPS.

# Sent as X-Dot-Client-App with every request, the way NetApp's own REST
# clients name themselves: ONTAP counts requests per application ('security
# session request-statistics show-by-application') and its audit log shows
# the header, so the plugin's requests can be told from other clients of the
# same account. t/api_client_app.t keeps it equal to the package version.
my $CLIENT_APP = 'pve-storage-ontap-nvmetcp/1.3-3';

# HTTP inactivity timeout (seconds without a byte from ONTAP)
my $DEFAULT_TIMEOUT = 30;

# How long ONTAP may hold the reply to a POST/PATCH/DELETE to finish the job
# it started (return_timeout) before it answers 202 with the job instead. The
# HTTP timeout of a write is raised to at least this plus $RETURN_MARGIN, so
# the client never gives up while ONTAP is still allowed to work: with a
# return_timeout above the HTTP timeout, a job slower than the HTTP timeout
# was reported as "cannot reach ONTAP API" while ONTAP completed it. The
# margin leaves room for a busy management gateway to queue the request.
my $RETURN_TIMEOUT = 30;
my $RETURN_MARGIN = 15;

# wall-clock limit for following a job that outlived return_timeout
my $JOB_WAIT_MAX = 120;

# The shortest return_timeout an SVM-scoped account sends a write whose job
# must be confirmed with (see _wait_for_job): its role may not let it follow
# the job, so a write that would leave ONTAP less time than this (the lookups
# before it took most of a time budget) is refused before anything changes,
# rather than failed while ONTAP is at work.
my $CONFIRM_RETURN_MIN = 15;

# Seconds a volume delete under a time budget leaves its offline PATCH to
# answer before the DELETE must be sent (see delete_volume), and the words
# its error then carries for a volume left offline (see is_left_offline_error)
my $OFFLINE_ANSWER = 2;
# what a DELETE sent late (see delete_volume) leaves of the budget for the
# PATCH that brings the volume back online should the DELETE fail: a write
# sent with a margin of 1 s needs 2 s left
my $LATE_DELETE_RESERVE = 3;
my $LEFT_OFFLINE = 'volume left offline';

# ONTAP's REST reference introduces the 'force' argument of a volume delete,
# which bypasses the volume recovery queue, with 9.12. An earlier release is
# expected to refuse it as it refuses any argument it does not know (see
# _unknown_argument); not checked on such a cluster. The delete then goes to
# the queue: said once per process and management address (see
# delete_volume).
my %NO_FORCE_WARNED;

# a collection that needs more pages than this is not one ONTAP meant to
# return: fail instead of looping (see _get_all_records)
my $MAX_PAGES = 1000;

# pause before the one retry of a GET whose connection failed
my $RETRY_DELAY = 1;

# pauses before sending again a request ONTAP declined because it was busy
# (see _throttle_pause), one per retry, and the longest wait a Retry-After
# header may ask for instead
my @THROTTLE_PAUSES = (1, 2);
my $THROTTLE_WAIT_MAX = 5;

# A kept-alive connection idle for longer than this many seconds is closed
# instead of reused, the shorter limit applying to writes (see _send).
my $REUSE_IDLE_GET = 5;
my $REUSE_IDLE_WRITE = 2;

sub new {
    my ($class, %opts) = @_;

    for my $key (qw(mgmt_ip username password vserver)) {
        die "$key required\n"
            if !defined($opts{$key}) || $opts{$key} eq '';
    }

    my $self = {
        mgmt_ip    => $opts{mgmt_ip},
        username   => $opts{username},
        password   => $opts{password},
        vserver    => $opts{vserver},
        verify_ssl => ($opts{verify_ssl} // 1) ? 1 : 0,
        svm_scoped => $opts{svm_scoped} ? 1 : 0,
    };
    $self->{debug} = _debug_level($opts{debug});

    # max_redirect => 0: the ONTAP REST API never legitimately redirects, and
    # following a 3xx would let LWP resend the HTTP Basic credential to another
    # host (CVE-2026-8368, libwww-perl < 6.83). Treat any redirect as an error.
    # verify_hostname and SSL_verify_mode are driven by the same flag so they
    # cannot drift (CVE-2014-3230 class); verification is ON unless explicitly
    # disabled. For a private-CA ONTAP certificate, add the CA to the node's
    # trust store (update-ca-certificates) rather than setting verify_ssl 0.
    # keep_alive => 1: one cached connection, so the calls of one operation or
    # one pvestatd poll share a single TCP+TLS session instead of paying a
    # handshake each; DNS for a host name mgmt_ip is resolved once per
    # connection too. The connection belongs to the process that opened it,
    # see _ua.
    $self->{ua} = LWP::UserAgent->new(
        timeout      => $DEFAULT_TIMEOUT,
        max_redirect => 0,
        keep_alive   => 1,
        ssl_opts => {
            verify_hostname => $self->{verify_ssl},
            SSL_verify_mode => $self->{verify_ssl} ? 1 : 0,
        },
    );
    $self->{pid} = $$;

    # bracket an IPv6 literal so the URL is well-formed (https://[::1]/api);
    # IPv4 and hostnames are left as-is
    my $host = $self->{mgmt_ip};
    $host = "[$host]" if $host =~ /:/ && $host !~ /\A\[/;
    $self->{base_url} = "https://$host/api";
    $self->{auth_header} = "Basic "
        . encode_base64(
            "$self->{username}:$self->{password}", "",
        );

    return bless $self, $class;
}

sub is_svm_scoped { return $_[0]->{svm_scoped}; }

# The storage's 'debug' level; 3 and above log every REST call (see _trace).
# Set by the plugin on every use of a cached client, as debug is no reason to
# rebuild one.
sub set_debug { $_[0]->{debug} = _debug_level($_[1]); return; }

sub _debug_level {
    my ($level) = @_;

    return defined($level) && $level =~ /\A[0-9]+\z/ ? $level + 0 : 0;
}

# The user agent, after making sure its kept-alive connection was opened by
# this very process. The client is cached per process (see the plugin's
# _api), and PVE daemons fork task workers from processes that may hold one:
# a parent and a child writing into the same TLS session corrupt it for both,
# and may each read the other's reply. A forked child therefore gets an empty
# cache of its own before its first request.
#
# The inherited cache is kept, not dropped: nothing in the child may run any
# clean-up code on the parent's sockets. IO::Socket::SSL's close() first
# shuts TLS down, which writes a close_notify into the shared session and
# ends it for the parent; LWP calls close() on a cached socket it finds
# unusable. Dropping the cache would only run DESTROY, which current
# IO::Socket::SSL does with SSL_no_shutdown and which closes no more than this
# process's copy of the descriptor, so it would be harmless today (and is what
# happens when the child rebuilds the client or exits); keeping the reference
# does not depend on it. Cost: the child keeps the inherited descriptors,
# which it holds from fork anyway, a little longer.
sub _ua {
    my ($self) = @_;

    my $ua = $self->{ua};
    if ($self->{pid} != $$) {
        push @{$self->{inherited_conn_caches}},
            $ua->conn_cache({ total_capacity => 1 });
        $self->{pid} = $$;
    }

    return $ua;
}

# -- REST helpers ------------------------------------------------------

# Every request goes through here. A write whose outcome stays unknown is
# counted, see unsettled_writes.
sub _request {
    my ($self, $method, @args) = @_;

    return $self->_do_request($method, @args) if $method eq 'GET';

    my $res = eval { $self->_do_request($method, @args) };
    if (my $err = $@) {
        $self->{unsettled_writes}++ if write_may_have_acted($err);
        die $err;
    }

    return $res;
}

# How many writes of this client have an outcome that is not known: a
# request that failed with neither ONTAP's refusal nor a time budget that
# kept it from being sent (see write_may_have_acted), or one ONTAP accepted
# as a job that this SVM-scoped account may not read, left running (see
# _wait_for_job). ONTAP may still be carrying such a request out. A caller
# that would otherwise ask for the same thing again reads the count before
# and after what it does (see the plugin's ontap_handoff_volume).
sub unsettled_writes { return $_[0]->{unsettled_writes} // 0 }

# The caller has seen on ONTAP what the writes since the count was $count
# were to do: their outcome is known after all.
sub settle_writes {
    my ($self, $count) = @_;

    $self->{unsettled_writes} = $count if $self->unsettled_writes() > $count;
    return;
}

sub _do_request {
    my ($self, $method, $path, $body, $opts) = @_;

    # what the last refusal was (see _http_error); reset first so it can never
    # describe an earlier request
    $self->{last_error} = undef;

    my $pathonly = $path;
    $pathonly =~ s/\?.*//s;

    # HTTP timeout of this request. A GET keeps the client's (with_timeout
    # lowers it on the pvestatd paths). A write must outlive the
    # return_timeout it sends, whatever the caller lowered: cutting it shorter
    # turns a slow but successful job into a reported failure.
    my $timeout = $self->{ua}->timeout;
    $timeout = $RETURN_TIMEOUT + $RETURN_MARGIN
        if $method ne 'GET' && $timeout < $RETURN_TIMEOUT + $RETURN_MARGIN;
    if (defined(my $left = $self->_time_left())) {
        # inside a time budget: a write is only started while there is time
        # left to wait for its answer
        die "ONTAP time budget exhausted, $method /api$pathonly not sent\n"
            if $left < ($method eq 'GET' ? 1 : write_floor());
        $timeout = $left if $left < $timeout;
    }

    # Ask ONTAP to finish async operations inline instead of returning a job
    # to poll, but answer before the HTTP timeout (see $RETURN_TIMEOUT): a job
    # still running then comes back as a 202 and is followed below. Most
    # writes finish well within it, which saves the job round-trips. A caller
    # that will not follow the job (volume move) gets it at once.
    if ($method ne 'GET') {
        my $rt = $opts->{no_job_follow} ? 0 : $timeout - _write_margin();
        $rt = $RETURN_TIMEOUT if $rt > $RETURN_TIMEOUT;
        die "ONTAP time budget exhausted, $method /api$pathonly not sent: ONTAP"
            . " would have ${rt}s to finish it, and this SVM-scoped account may not"
            . " be able to follow its job after that\n"
            if $opts->{confirm_job} && $self->{svm_scoped} && $rt < $CONFIRM_RETURN_MIN;
        my $sep = $path =~ /\?/ ? '&' : '?';
        $path .= "${sep}return_timeout=$rt";
    }

    # defence in depth: a path segment built from an ONTAP-supplied UUID or a
    # followed _links.next must never inject path traversal or control chars.
    # The host is already pinned to mgmt_ip; this guards the path itself.
    die "refusing unsafe ONTAP API path\n"
        if $pathonly =~ m{\.\.} || $path =~ /[\x00-\x1f]/;

    my $url = "$self->{base_url}$path";
    my $req = HTTP::Request->new($method, $url);
    $req->header('Authorization'    => $self->{auth_header});
    $req->header('Accept'           => 'application/json');
    $req->header('Content-Type'     => 'application/json');
    $req->header('X-Dot-Client-App' => $CLIENT_APP);
    $req->content(encode_json($body)) if $body;

    my $resp = $self->_send($req, $timeout);
    my $code = $resp->code;
    # a body LWP cannot decode (charset, content encoding) must not pass for
    # an empty one
    my $content = $resp->decoded_content // $resp->content // '';

    # LWP reports connect/TLS failures as a synthesized 5xx carrying the
    # Client-Warning header. Name the real problem - API unreachable or
    # certificate verification failing - instead of a generic ONTAP error, so
    # an expired certificate does not masquerade as a storage outage.
    if (_is_internal($resp)) {
        my $reason = _lwp_reason($content || $resp->status_line);
        my $hint = $reason =~ /certificate|\bssl\b|handshake/i
            ? ' (TLS verification failed: check the ONTAP certificate'
                . ' expiry/CA or the node trust store)'
            : '';
        # past the connect, a write may have reached ONTAP (typically a read
        # timeout): a blind retry by the operator could repeat it
        $hint = ' (the request may still have reached ONTAP: check whether it'
            . ' took effect before retrying)'
            if $hint eq '' && $method ne 'GET' && $reason !~ /\ACan't connect to /;
        die "cannot reach ONTAP API at https://$self->{mgmt_ip} on $method"
            . " /api$pathonly: ${reason}${hint}\n";
    }

    # the connection broke while the reply body was being read: LWP keeps the
    # status line it already had and records why in X-Died. That is the same
    # transport failure as above, not an answer from ONTAP that can be used.
    # ONTAP did get the request, though: a write it had accepted most likely
    # took effect (the job of a 202 is lost with the body), so say so, with
    # the status, but not as "ONTAP API error (<status>)": callers would take
    # it for ONTAP's answer (see error_http_status).
    if (my $died = $resp->header('X-Died')) {
        $died =~ s/ at \S+ line [0-9]+\.?\s*\z//;
        my $hint = '';
        if ($method ne 'GET') {
            $hint = " (ONTAP had answered HTTP $code";
            $hint .= ': the request was accepted and may have taken effect, check whether'
                . ' it did before retrying'
                if $code >= 200 && $code < 300;
            $hint .= ')';
        }
        die "cannot reach ONTAP API at https://$self->{mgmt_ip} on $method"
            . " /api$pathonly: connection lost while reading the reply: "
            . _one_line($died, 200) . "$hint\n";
    }

    my $data;
    $data = eval { decode_json($content) } if $content =~ /^\s*[\{\[]/;

    # Every status outside 2xx is an error, 3xx included: max_redirect 0
    # hands the redirect itself back, and reading it as an empty success made
    # lookups report "not found" and writes report success without effect.
    die $self->_http_error($method, $pathonly, $resp, $content, $data) . "\n"
        if $code < 200 || $code >= 300;

    # A 2xx carries JSON or nothing. Anything else (a portal or proxy page
    # answering for mgmt_ip) would otherwise read as "no records".
    die $self->_http_error($method, $pathonly, $resp, $content, $data) . "\n"
        if !defined($data) && $content =~ /\S/;
    $data //= {};

    # async jobs return 202 Accepted
    if ($code == 202 && $data->{job}) {
        # some operations legitimately outlive any polling budget (volume
        # move): let the caller keep the job reference instead of following it
        return $data if $opts->{no_job_follow};
        return $self->_wait_for_job($data, $method, $pathonly, $opts);
    }

    return $data;
}

# Follow a job ONTAP did not finish within return_timeout until it ends, for
# at most $JOB_WAIT_MAX seconds of wall-clock time (less inside
# with_deadline), polling less often as it goes on. Returns the job record
# on success and dies on failure or when the time is up.
#
# The /cluster/jobs collection is cluster-scoped, but an SVM-scoped account
# can usually read a job it created itself (see get_job), so svm_scoped
# polls too. When its role does not let it (401/403, or 404 for a job it may
# not see), the job is left running and the 202 body returned, best-effort as
# before: callers re-verify the object they asked for. A write whose outcome
# cannot be re-verified that way, and that later steps rely on (a SnapRestore
# the VM is started on), passes $opts->{confirm_job}: it fails instead.
#
# ONTAP accepted the write: a poll that fails never passes for its answer.
# Callers read an HTTP status in an error as ONTAP's refusal of their request
# (see error_http_status) and a budget refusal as a request not sent (see
# is_budget_error), so any other poll failure, a refused one or one that
# could not be sent or answered, dies with words of its own: the write may
# still take effect. Under a time budget the polls stop a second before its
# end, where _request would refuse one.
#
# A job that is not over when the wait is, or whose poll failed, can be
# followed further by a caller that has the time (a restore, once the lock
# it was sent under is released): $opts->{job}, a scalar reference, is given
# { uuid, method, path } of the job for follow_job, and undef once nothing
# is left to follow (the job ended, or this account may not read it).
# $opts->{wait} replaces $JOB_WAIT_MAX. With $opts->{patient}, a poll that
# got no answer, a 5xx, or a 429 (ONTAP too busy to take it) is made again
# while there is time: a management gateway that slow says nothing of the
# job. An abort of the task (see is_interrupt) is never taken for one. The
# pauses between polls grow from 1 s to $opts->{max_delay} (5 by default);
# the wait ends when the next one would end past it, unless
# $opts->{to_the_end} asks for a last poll at its end then.
sub _wait_for_job {
    my ($self, $accepted, $method, $pathonly, $opts) = @_;

    my $job_uuid = ref($accepted->{job}) eq 'HASH' ? $accepted->{job}{uuid} : undef;
    die "ONTAP accepted $method /api$pathonly as a job but gave no job uuid\n"
        if !defined($job_uuid) || $job_uuid !~ /\A[0-9A-Za-z-]+\z/;

    my $keep = $opts->{job};
    $keep = undef if ref($keep) ne 'SCALAR' && ref($keep) ne 'REF';
    $$keep = { uuid => $job_uuid, method => $method, path => $pathonly } if $keep;

    my $max = $opts->{wait} // $JOB_WAIT_MAX;
    my $start = time();
    my $end = $start + $max;
    my $left = $self->_time_left();
    $end = $start + $left - 1 if defined($left) && $left - 1 < $max;

    my $delay = 1;
    my $max_delay = $opts->{max_delay} // 5;
    my $last_poll;
    my $res = eval {
        while (1) {
            my $job = eval { $self->_request('GET', "/cluster/jobs/$job_uuid") };
            if (my $err = $@) {
                # the task is aborted: neither a slow ONTAP nor a lost poll
                die $err if is_interrupt($err);
                # the failure concerns the poll, not the request the caller
                # made: ONTAP's refusal of the poll only goes into the error
                my $said = $self->{last_error};
                $self->{last_error} = undef;
                my $status = error_http_status($err) // 0;
                if ($opts->{patient}
                    && (!$status || $status >= 500 || $status == 429)
                    && !is_budget_error($err) && time() + $delay <= $end)
                {
                    sleep $delay;
                    $delay++ if $delay < $max_delay;
                    next;
                }
                die $self->_unfollowed_job($job_uuid, $method, $pathonly, $err, $said)
                    if !$self->{svm_scoped}
                    || ($status != 401 && $status != 403 && $status != 404);
                $$keep = undef if $keep;
                die "ONTAP job $job_uuid ($method /api$pathonly) outlived return_timeout"
                    . " and this SVM-scoped account may not read it (HTTP $status): ONTAP"
                    . " may still be running it, and whether it succeeds is unknown. Check"
                    . " on ONTAP that it finished before relying on its result; with"
                    . " /api/cluster/jobs (readonly) in its role the account can follow it\n"
                    if $opts->{confirm_job};
                warn "ONTAP job $job_uuid ($method /api$pathonly) outlived"
                    . " return_timeout and this SVM-scoped account may not read it"
                    . " (HTTP $status); assuming it is still in progress\n";
                $self->{unsettled_writes}++;
                return $accepted;
            }
            my $state = $job->{state} // '';

            if ($state eq 'success') {
                $$keep = undef if $keep;
                return $job;
            }

            # the description names the request the job ran ("PATCH
            # /api/storage/volumes/..."), which the job uuid alone does not
            my $desc = _one_line($job->{description}, 200);
            $desc = " ($desc)" if $desc ne '';

            if ($state eq 'failure' || $state eq 'error') {
                $$keep = undef if $keep;
                my $jerr = ref($job->{error}) eq 'HASH' ? $job->{error} : {};
                $self->{last_error} = {
                    status  => undef,
                    code    => $jerr->{code} // $job->{code},
                    message => $jerr->{message} // $job->{message},
                };
                die "ONTAP job $job_uuid$desc failed: " . job_error($job) . "\n";
            }

            if (time() + $delay > $end) {
                if ($opts->{to_the_end} && !$last_poll && $end - time() >= 1) {
                    $last_poll = 1;
                    sleep($end - time());
                    next;
                }
                $state = _one_line($state, 40) || 'unknown';
                die "ONTAP job $job_uuid$desc timed out: still '$state' after"
                    . " waiting " . (time() - $start) . "s; ONTAP may still"
                    . " complete it\n";
            }

            sleep $delay;
            $delay++ if $delay < $max_delay;
        }
    };
    if (my $err = $@) {
        # An abort of the task (a poll or a pause it cut short) leaves no job
        # for the caller to follow: following it would only make the task
        # go on. What ONTAP goes on with is said. The alarm of a pmxcfs lock
        # is no abort: the job is still ONTAP's, and the caller may follow it
        # once the lock is released.
        if (is_interrupt($err)) {
            $$keep = undef if $keep;
            warn "stopped while ONTAP job $job_uuid ($method /api$pathonly) was not over:"
                . " ONTAP goes on with it\n";
        }
        die $err;
    }

    return $res;
}

# Go on following the job of a write that was not over when the wait for it
# was (see _wait_for_job, which left it in the write's 'job' option): $job,
# for at most $secs seconds, with patience for a poll that gets no answer.
# Only reads are made: a caller does this once it no longer holds the lock
# the write was sent under, and outside any time budget. Returns the job's
# record when it succeeded and dies like _wait_for_job otherwise: the job
# failed, is still not over, or cannot be read. %opt: max_delay, the longest
# pause between polls, and to_the_end, a last poll at the end of the wait
# (see _wait_for_job), for a caller whose time is short.
sub follow_job {
    my ($self, $job, $secs, %opt) = @_;

    die "no ONTAP job to follow\n" if ref($job) ne 'HASH' || !defined($job->{uuid});

    return $self->_wait_for_job(
        { job => { uuid => $job->{uuid} } }, $job->{method} // 'PATCH', $job->{path} // '',
        {
            confirm_job => 1, wait => $secs, patient => 1,
            max_delay => $opt{max_delay}, to_the_end => $opt{to_the_end},
        },
    );
}

# The error of a write ONTAP accepted as job $job_uuid whose poll failed with
# $err (see _wait_for_job), ONTAP's refusal of the poll in $said (its
# last_error). Neither "ONTAP API error (<status>)", "ONTAP time budget
# exhausted" nor "failed: " may appear in it: callers classify errors by
# those words. Of a refusal, ONTAP's message and code are kept, and for a
# 401 or 403 what the role needs to follow a job: an account whose role
# lacks /api/cluster/jobs would otherwise fail every long write without
# being told why. Of a transport failure, the reason is kept: the alarm of a
# pmxcfs lock, which callers look for, comes as one. It is capped only once
# the poll's own request is cut from it (that alone takes 100 characters and
# more, with the management host), and never when it is that alarm, which
# a cap could cut short of its words.
sub _unfollowed_job {
    my ($self, $job_uuid, $method, $pathonly, $err, $said) = @_;

    my $why;
    if (defined(my $status = error_http_status($err))) {
        $why = "its poll got HTTP $status";
        $said = {} if ref($said) ne 'HASH' || ($said->{status} // 0) != $status;
        my $msg = _one_line($said->{message}, 200);
        $msg .= ($msg ne '' ? ' ' : '') . "(code $said->{code})"
            if defined($said->{code}) && $said->{code} ne '';
        $why .= ": $msg" if $msg ne '';
        my $role = "the account's role needs /api/cluster/jobs (readonly) to follow a job,"
            . " see 'security login rest-role show'";
        if (($status == 401 || $status == 403) && _role_denial($said)) {
            $why .= "; '$self->{username}' was authenticated, but $role";
        }
        elsif ($status == 401) {
            $why .= "; ONTAP authentication failed for '$self->{username}', or $role";
        }
        elsif ($status == 403) {
            $why .= "; $role";
        }
        $why =~ s/\bfailed: /failed, /g;
    }
    elsif (is_budget_error($err)) {
        $why = 'no time was left to poll it';
    }
    else {
        ($why = _one_line($err)) =~ s/\Acannot reach ONTAP API at \S+ on GET \S+: //;
        $why =~ s/ at \S+ line [0-9]+\.?\z//;
        $why = _one_line($why, 200) if $why !~ /locked command timed out/;
        $why =~ s/\bfailed: /failed, /g;
        $why = "its poll got no answer: $why";
    }

    return "ONTAP job $job_uuid ($method /api$pathonly) could not be followed ($why):"
        . " ONTAP accepted the request and may still complete it; check whether it took"
        . " effect before retrying\n";
}

# One-line reason of a failed ONTAP job: its message and error code (the code
# is what tells a missing privilege from a busy or missing object). An error
# object on the job, when present, is preferred over its top-level fields.
sub job_error {
    my ($job) = @_;

    $job = {} if ref($job) ne 'HASH';
    my $jerr = ref($job->{error}) eq 'HASH' ? $job->{error} : {};
    my $msg = _one_line($jerr->{message} // $job->{message}, 400);
    my $code = $jerr->{code} // $job->{code};

    $msg = 'unknown error' if $msg eq '';
    $msg .= " (code $code)" if defined($code) && $code ne '';

    return $msg;
}

# -- transport ---------------------------------------------------------

# Send $req with an HTTP timeout of $timeout seconds and return LWP's
# response; a transport failure comes back as LWP's synthesized "Internal
# response", not as a die. Every request goes through here: it owns the
# kept-alive connection (fork guard, idle limit, dropped after any transport
# failure), the one retry a GET may get, and the debug trace.
sub _send {
    my ($self, $req, $timeout) = @_;

    my $method = $req->method;
    my $ua = $self->_ua();
    my $cc = $ua->conn_cache;
    # the retries made for ONTAP being busy, and the one for a connection
    # failure, each counted on its own: neither takes the other's
    my ($throttled, $resent) = (0, 0);

    for (my $attempt = 1;; $attempt++) {
        # LWP notices a close the server already sent, not one under way: a
        # connection idle for long may die under the request. A GET can be
        # resent, a write cannot tell whether ONTAP got it, so writes only
        # reuse a connection that answered a moment ago.
        my $reused = 0;
        if ($cc) {
            $cc->drop($method eq 'GET' ? $REUSE_IDLE_GET : $REUSE_IDLE_WRITE);
            $reused = scalar($cc->get_connections) ? 1 : 0;
        }

        my $t0 = Time::HiRes::time();
        my $old = $ua->timeout($timeout);
        my $resp = eval {
            # a write into a connection the peer has reset must come back as
            # an error, not kill the process with SIGPIPE
            local $SIG{PIPE} = 'IGNORE';
            $ua->request($req);
        };
        my $err = $@;
        $ua->timeout($old);
        die $err if $err;

        my $lost = _is_internal($resp) || $resp->header('X-Died');
        # a connection that failed once is never used again
        $cc->drop() if $lost && $cc;

        # the task was aborted during a read (see interrupt_words): it ends
        # here, in PVE's own words, never taken for an ONTAP that cannot be
        # reached. Only what LWP says is looked at (its reply of its own, or
        # why it stopped reading one), never what ONTAP sent. A write keeps
        # its words, which say it may have reached ONTAP.
        if ($lost && $method eq 'GET') {
            my $words = interrupt_words(_is_internal($resp)
                ? join(' ', $resp->message // '', $resp->content // '')
                : $resp->header('X-Died') // '');
            die "$words\n" if defined($words);
        }

        $self->_trace($req, $resp, $t0, $attempt) if $self->{debug} >= 3;

        # One retry, for a GET only (idempotent), and only when no reply had
        # begun. A reused connection closed or reset under the request was
        # most likely closed by the server while idle: resend at once on a new
        # one. That failure is quick, so bounded callers stay bounded.
        # Otherwise it is the API itself that failed (LIF moving, web server
        # restarting): retry after a pause, but not under with_timeout or a
        # time budget (with_deadline, lock_budget), whose callers treat their
        # next poll as the retry or have no time to wait.
        my $failed = _failed_before_reply($resp);
        if (!$lost) {
            # ONTAP answered that it is busy: sent again after a pause, under
            # the same rule as the retry after a pause below
            my $pause = _throttle_pause($resp, $method, ++$throttled);
            return $resp
                if !defined($pause) || $self->{bounded} || defined($self->_time_left());
            sleep $pause;
            next;
        }
        return $resp if $resent++ || $method ne 'GET' || !$failed;
        if (!$reused || $failed ne 'closed') {
            return $resp if $self->{bounded} || defined($self->_time_left());
            sleep $RETRY_DELAY;
        }
    }
}

# Seconds to wait before sending again a request ONTAP turned away because it
# was busy, the $n-th time it did, or undef when $resp is no such answer or
# the retries are spent. ONTAP's REST reference: a call it temporarily cannot
# take gets 429 or 503 with the limit it hit in the error. A 429 (code
# 262160, too many requests being processed, or code 7, a resource limit)
# turns the request away before it is processed, so a write is sent again
# too. A 503 is only for a GET, and with code 7: its other causes (code 8,
# resource in use; a web server restarting, a proxy) are not load, and
# nothing says a write it answered was not started.
sub _throttle_pause {
    my ($resp, $method, $n) = @_;

    return undef if $n > @THROTTLE_PAUSES;

    my $code = $resp->code;
    if ($code == 503) {
        return undef if $method ne 'GET';
        my $content = $resp->decoded_content // $resp->content // '';
        my $data = $content =~ /\A\s*\{/ ? eval { decode_json($content) } : undef;
        my $err = ref($data) eq 'HASH' ? $data->{error} : undef;
        return undef if ref($err) ne 'HASH' || ($err->{code} // '') ne '7';
    }
    elsif ($code != 429) {
        return undef;
    }

    # Retry-After, when ONTAP gives one in seconds, but never past the cap
    my $pause = $THROTTLE_PAUSES[$n - 1];
    my $after = scalar($resp->header('Retry-After')) // '';
    if ($after =~ /\A\s*([0-9]{1,4})\s*\z/ && $1 > $pause) {
        $pause = $1 > $THROTTLE_WAIT_MAX ? $THROTTLE_WAIT_MAX : $1 + 0;
    }

    return $pause;
}

# LWP's own response for a request that got no (complete) HTTP answer: no
# connection, a TLS failure, a timeout, or a connection lost before the
# status line.
sub _is_internal {
    my ($resp) = @_;

    return ($resp->header('Client-Warning') // '') eq 'Internal response';
}

# Did the request fail before any byte of a reply, in a way worth one more
# try? 'connect' when the connection could not be opened (nothing was sent),
# 'closed' when it was closed or reset before the status line, '' otherwise.
# Read timeouts are not retried (a slow ONTAP gets slower when asked twice),
# nor TLS, certificate or name resolution failures, which a second attempt
# does not fix.
sub _failed_before_reply {
    my ($resp) = @_;

    return '' if !_is_internal($resp) || $resp->header('X-Died');

    my $why = $resp->message // '';

    if (my ($reason) = $why =~ /\ACan't connect to \S+ \((.*)\)\z/) {
        return (grep { $reason eq $_ } (
            'Connection refused',
            'Connection reset by peer',
            'No route to host',
            'Network is unreachable',
            'Connection timed out',
        )) ? 'connect' : '';
    }

    return (grep { $why eq $_ } (
        'Server closed connection without sending any data back',
        'Status read failed: Connection reset by peer',
        'write failed: Broken pipe',
        'write failed: Connection reset by peer',
    )) ? 'closed' : '';
}

# debug >= 3: one line per HTTP request, through the same channel as the
# plugin's _debug. Method, /api path (no query string), endpoint, outcome and
# duration; never a header or a body, which may carry credentials or NVMe
# secrets. "new/reused connection" shows whether keep-alive works.
sub _trace {
    my ($self, $req, $resp, $t0, $attempt) = @_;

    my $ms = int((Time::HiRes::time() - $t0) * 1000 + 0.5);
    my $outcome = _is_internal($resp)
        ? 'no reply (' . _one_line($resp->message, 120) . ')'
        : $resp->code . ($resp->header('X-Died') ? ' (reply cut off)' : '');

    my @info;
    push @info, 'retry' if $attempt > 1;
    if (my $n = $resp->header('Client-Response-Num')) {
        push @info, $n > 1 ? 'reused connection' : 'new connection';
    }
    my $info = @info ? ' (' . join(', ', @info) . ')' : '';

    warn "ontapnvme :: REST " . $req->method . ' ' . $req->uri->path
        . " at $self->{mgmt_ip} -> $outcome in ${ms} ms$info\n";
}

# -- time budget -------------------------------------------------------

# When the time its caller's lock leaves for REST calls ends (epoch seconds),
# or undef: set by lock_budget, or localised by a caller to what lock_end
# returns. PVE runs storage operations under cluster-wide pmxcfs locks, and
# the plugin takes per-VM ones: pmxcfs aborts the locked code with an alarm
# after 60 s, which LWP turns into a failed request ("cannot reach ONTAP
# API") that an eval may swallow, and the code then goes on without any
# limit. Every client honours this end as it honours its own with_deadline
# (see _time_left), so a slow ONTAP fails the next request cleanly before
# the alarm strikes.
our $LOCK_END;

# Seconds left before the with_deadline budget or the lock_budget runs out,
# whichever ends first, or undef without either.
sub _time_left {
    my ($self) = @_;

    my $end = $self->{deadline};
    $end = $LOCK_END if defined($LOCK_END) && (!defined($end) || $LOCK_END < $end);
    return undef if !defined($end);

    return int($end - time());
}

# Run $code with the REST calls of every client ending within $secs seconds,
# or by the end an enclosing lock_budget set if that comes first (see
# $LOCK_END). With $fresh, the budget starts anew whatever encloses it: the
# clean-up after an operation that ran out of time must still get to run,
# and gets a short budget of its own. Not a method: it covers whichever
# clients the locked code uses.
sub lock_budget {
    my ($secs, $code, $fresh) = @_;

    local $LOCK_END = lock_end($secs, $fresh);

    return $code->();
}

# The seconds of a time budget (lock_budget, with_deadline) a write needs
# left to be sent at all (see _request): a caller that must stop starting
# objects by some time and wants their writes to go out until then gives its
# budget this much more.
sub write_floor {
    return _write_margin() + 1;
}

# What a write sent under a time budget leaves the management gateway, to
# queue it and answer, on top of the return_timeout ONTAP gets: $RETURN_MARGIN,
# which leaves a short budget only a few seconds for its writes. The clean-up
# of a failed operation, which has such a budget and checks with a lookup
# what its writes did, may localise a smaller $WRITE_MARGIN: its writes are
# then sent until that close to the end, with less time for ONTAP to answer
# inline (a job it returns is followed until the end), and one answered too
# late is reported as a write that may have taken effect.
our $WRITE_MARGIN;

sub _write_margin {
    my $m = $WRITE_MARGIN;

    return (defined($m) && $m >= 1 && $m < $RETURN_MARGIN) ? int($m) : $RETURN_MARGIN;
}

# The end lock_budget($secs, ..., $fresh) sets, for a caller that localises
# $LOCK_END for the rest of its own scope instead.
sub lock_end {
    my ($secs, $fresh) = @_;

    my $end = time() + $secs;
    $end = $LOCK_END if !$fresh && defined($LOCK_END) && $LOCK_END < $end;

    return $end;
}

# Run $code with all the REST calls it makes (pages of a listing, job polls,
# a sequence of calls) sharing a wall-clock budget of $secs: with_timeout
# only bounds each wait for a byte, never their sum. A request is not sent
# once the budget is spent (a write not with less than $RETURN_MARGIN left),
# each one's HTTP timeout is cut to what remains, and a GET is not retried
# after a pause. Nested budgets keep the earliest end. No SIGALRM: the cfs
# locks PVE runs storage operations under own the alarm, and evals in the
# plugin would swallow it.
sub with_deadline {
    my ($self, $secs, $code) = @_;

    my $old = $self->{deadline};
    my $end = time() + $secs;
    $self->{deadline} = $end if !defined($old) || $end < $old;
    my @res = eval { $code->() };
    my $err = $@;
    $self->{deadline} = $old;
    die $err if $err;

    return wantarray ? @res : $res[0];
}

# -- error reporting ---------------------------------------------------

# Collapse server-supplied text to one printable line of at most $max chars:
# PVE logs these errors once per pvestatd poll on every node.
# What LWP says of a request it could not make, on one line. Its text is the
# message of a die: the reason, often followed by a paragraph that repeats
# its last words ("Can't connect to <host>:443 (Connection refused)", then
# "Connection refused"), each ending with the place in LWP's source where it
# died. Neither tells an administrator anything.
sub _lwp_reason {
    my ($text) = @_;

    $text //= '';
    $text =~ s/ at \S+ line [0-9]+\.?[ \t]*$//mg;
    my ($first, @rest) = map { _one_line($_) } grep { /\S/ } split(/\n/, $text);
    return '' if !defined($first);
    # what the first line already gives in its parentheses
    my ($given) = $first =~ /\(([^()]+)\)\z/;
    @rest = grep { !defined($given) || $_ ne $given } @rest;

    return join(' ', $first, @rest);
}

sub _one_line {
    my ($text, $max) = @_;

    $text //= '';
    $text =~ s/[\x00-\x1f\x7f\s]+/ /g;
    $text =~ s/\A //;
    $text =~ s/ \z//;
    $text = substr($text, 0, $max) . '...' if $max && length($text) > $max;

    return $text;
}

# Readable text of a non-JSON body, typically the HTML error page of the web
# server in front of the API (e.g. its 400 for a rejected Host name) or of a
# proxy: tags and entities stripped, whitespace collapsed, capped.
sub _text_excerpt {
    my ($content) = @_;

    my $text = $content // '';
    $text =~ s/<!--.*?-->/ /gs;
    $text =~ s{<(script|style)\b.*?</\1\s*>}{ }gis;
    $text =~ s/<[^>]*>/ /g;
    $text =~ s/&#([0-9]{1,3});/($1 >= 32 && $1 < 127) ? chr($1) : ' '/ge;
    $text =~ s/&(?!(?:lt|gt|amp|quot|apos);)#?[A-Za-z0-9]+;/ /g;
    my %ent = (lt => '<', gt => '>', amp => '&', quot => '"', apos => "'");
    $text =~ s/&(lt|gt|amp|quot|apos);/$ent{$1}/g;

    return _one_line($text, 300);
}

# The one-line error for a reply that cannot be used: any HTTP status outside
# 2xx, or a 2xx whose body is not JSON. It names the request (method and /api
# path; the query string is left out, it is only noise here), the endpoint
# and ONTAP's own reason, so that a role missing one privilege, a wrong LIF or
# something other than ONTAP answering for mgmt_ip can be told apart from the
# log line alone. It is built from the response only: request headers (the
# credential) are never echoed.
#
# Callers tell an HTTP refusal from an unreachable API by the message prefix
# ("ONTAP API error (<status>)" vs "cannot reach ONTAP API", see
# error_http_status / is_unreachable_error): errors stay plain strings, as PVE
# expects. The refusal is also kept in $self->{last_error} for _failed_with.
sub _http_error {
    my ($self, $method, $pathonly, $resp, $content, $data) = @_;

    my $code = $resp->code;
    my $err = ref($data) eq 'HASH' && ref($data->{error}) eq 'HASH'
        ? $data->{error}
        : undef;

    $self->{last_error} = {
        status  => $code,
        code    => $err ? $err->{code} : undef,
        message => $err ? $err->{message} : undef,
        target  => $err ? $err->{target} : undef,
    };

    my $detail;
    if ($code >= 300 && $code < 400) {
        # drop query string and userinfo: a portal may put a session token
        # in the redirect target
        my $loc = $resp->header('Location') // '';
        $loc =~ s/[?#].*//s;
        $loc =~ s{\A([A-Za-z][A-Za-z0-9+.-]*://)[^/]*\@}{$1};
        $loc = _one_line($loc, 150);
        $detail = $loc ne '' ? "redirect to '$loc' refused" : 'redirect refused';
    }
    elsif ($err) {
        $detail = _one_line($err->{message}, 400);
        $detail = 'no error message' if $detail eq '';
        my @ids;
        push @ids, "code $err->{code}"
            if defined($err->{code}) && $err->{code} ne '';
        push @ids, 'target ' . _one_line($err->{target}, 100)
            if defined($err->{target}) && $err->{target} ne '';
        $detail .= ' (' . join(', ', @ids) . ')' if @ids;
    }
    elsif (!defined($data) && $content =~ /\S/) {
        $detail = ($code < 300 ? 'unexpected ' : '') . 'non-JSON reply: '
            . _text_excerpt($content);
    }
    else {
        $detail = _one_line($resp->message, 100)
            || HTTP::Status::status_message($code) // 'no reason given';
    }

    # Not ONTAP's own JSON error: say who answered. The peer address only
    # matters when mgmt_ip is a name (it shows what the name resolved to).
    # header() in scalar context: in list context an absent header is an
    # empty list, and a repeated one several values.
    if (!$err) {
        my @who;
        my $server = _one_line(scalar($resp->header('Server')), 80);
        push @who, "server: $server" if $server ne '';
        my $peer = _one_line(scalar($resp->header('Client-Peer')), 80);
        push @who, "peer: $peer"
            if $peer ne '' && $self->{mgmt_ip} !~ /:|\A[0-9.]+\z/;
        $detail .= ' (' . join(', ', @who) . ')' if @who;
    }

    # 401/403 have three different causes on ONTAP: name all of them, on the
    # same line, as pvestatd logs this on every poll. ONTAP's code 6 ("not
    # authorized for that command") is its role check refusing the request:
    # the account did authenticate, so only the role is named, with the path
    # it lacks.
    my $refused = "the account's role does not allow this request (check"
        . " 'security login rest-role show' / 'security login role show'), or"
        . " mgmt_ip is not a management LIF of the account's vserver";
    if (($code == 401 || $code == 403) && _role_denial($err)) {
        $detail .= '; ' . $self->_role_hint($method, $pathonly);
    }
    elsif ($code == 401) {
        $detail .= "; ONTAP authentication failed for '$self->{username}',"
            . " or $refused";
    }
    elsif ($code == 403) {
        $detail .= "; refused for '$self->{username}': $refused";
    }
    elsif ($err && ($err->{code} // '') eq '918701') {
        # ONTAP's REST reference gives this code for a volume create or
        # delete "not supported on this platform": a system without FlexVols
        $detail .= '; this ONTAP system does not let volumes be created or deleted (an ASA r2'
            . ' system provisions storage units instead): this plugin needs a FlexVol for every'
            . ' disk and works on AFF, FAS and ASA systems other than ASA r2';
    }
    elsif ($code == 429 || ($code == 503 && $err && ($err->{code} // '') eq '7')) {
        # ONTAP was busy (see _throttle_pause)
        $detail .= '; ONTAP takes no more requests for now: retry later, run fewer'
            . " operations against it at once, or check its limits ('system services web"
            . " show': per-address limit, wait queue)";
        # a write answered 503 is not sent again (see _throttle_pause)
        $detail .= '; it may have started this request: check whether it took effect'
            . ' before retrying'
            if $code == 503 && $method ne 'GET';
    }
    elsif ($code < 400) {
        $detail .= '; point mgmt_ip directly at the ONTAP cluster or SVM'
            . ' management LIF';
    }
    elsif ($code == 400 && !$err) {
        # ONTAP's web server checks the Host header strictly: a name whose
        # last label does not start with a letter gets an HTML 400 before the
        # API sees the request (IP literals are fine)
        (my $host = $self->{mgmt_ip}) =~ s/\.\z//;
        my ($tld) = $host =~ /\.([^.]+)\z/;
        $detail .= "; ONTAP's web server rejects a host name whose last label"
            . " ('$tld') does not start with a letter: use the LIF's IP address"
            if defined($tld) && $host !~ /:/ && $host =~ /[A-Za-z_-]/
            && $tld !~ /\A[A-Za-z]/;
    }

    return "ONTAP API error ($code) on $method /api$pathonly"
        . " at https://$self->{mgmt_ip}: $detail";
}

# The REST paths the least-privilege roles of the README grant, with the
# access each gets there: a request the role refuses names the one to add.
my %ROLE_PATHS = (
    '/api/storage/volumes'                => 'all',
    '/api/storage/namespaces'             => 'all',
    '/api/protocols/nvme/subsystems'      => 'all',
    '/api/protocols/nvme/subsystem-maps'  => 'all',
    '/api/application/consistency-groups' => 'all',
    '/api/storage/aggregates'             => 'readonly',
    '/api/network/ip/interfaces'          => 'readonly',
    '/api/cluster/jobs'                   => 'readonly',
    '/api/svm/svms'                       => 'readonly',
);

# ONTAP's JSON error $err is its role check refusing the request (code 6,
# "not authorized for that command"), not a failed login: ONTAP says "User
# is not authorized." for that, with another code
sub _role_denial {
    my ($err) = @_;

    return 0 if ref($err) ne 'HASH';
    return 1 if ($err->{code} // '') eq '6';

    return ($err->{message} // '') =~ /not authorized for that command/i ? 1 : 0;
}

# What to tell about request $method $pathonly (under /api) that the role
# refused: the role path it comes under (the longest one that is a prefix,
# on a path segment boundary) and the access the README's role gives it
sub _role_hint {
    my ($self, $method, $pathonly) = @_;

    my $path = "/api$pathonly";
    my ($grant) = sort { length($b) <=> length($a) } grep {
        $path eq $_ || index($path, "$_/") == 0
    } keys %ROLE_PATHS;
    my $vs = $self->{svm_scoped} ? $self->{vserver} : '<cluster>';
    my $hint = "'$self->{username}' was authenticated, but its role does not allow"
        . " $method $path";
    $hint .= defined($grant)
        ? ": grant it with 'security login rest-role create -vserver $vs -role <role>"
            . " -api $grant -access $ROLE_PATHS{$grant}' (rest-role modify when $grant is"
            . " listed with less)"
        : ": grant that path to the account's role";

    return $hint . "; check with 'security login rest-role show' (an ONTAP upgrade can"
        . " change what a role needs)";
}

# HTTP status of a failed request, read back from the error text _request
# died with ("ONTAP API error (<status>) ..."), also when a caller prefixed
# it. undef when ONTAP gave no HTTP answer: unreachable API, failed job, or
# an error raised before any request was sent.
sub error_http_status {
    my ($err) = @_;

    return undef if !defined($err);

    return "$err" =~ /\bONTAP API error \(([0-9]{3})\)/ ? $1 : undef;
}

# True for a transport failure: no HTTP answer at all (connection refused or
# timed out, TLS failure, connection lost mid-reply).
sub is_unreachable_error {
    my ($err) = @_;

    return 0 if !defined($err) || defined(error_http_status($err));

    return "$err" =~ /\bcannot reach ONTAP API\b/ ? 1 : 0;
}

# What PVE dies with when a task is stopped (the GUI's Stop, Ctrl-C on the
# command line: SIGINT, SIGTERM, SIGQUIT): "received interrupt" in every
# worker (RESTEnvironment's fork_worker); "interrupted by signal" in the
# tasks that clean up after themselves, which install handlers of their own
# (clone, disk move, backup, restore, migration); "got signal (...) - abort"
# in a live restore; "got interrupted by signal" in a download.
my $ABORT_WORDS = qr{
    received\ interrupt
    | (?:got\ )?interrupted\ by\ signal
    | got\ signal\ \([^)\n]*\)\ -\ abort
}x;

# The words of the abort of the task the request was made in, or undef:
# PVE's (see $ABORT_WORDS), and LWP turns such a die during a request into a
# reply of its own (see _send). An abort must end the operation, never pass
# for a slow or unreachable ONTAP that is worth asking again. Only the error
# itself is looked at, as it comes: PVE's words, those of a command PVE ran
# (run_command), of a cluster lock PVE waited for (cfs_lock: "error with cfs
# lock" up to PVE 8) and those of this client for a request LWP could not
# make or finish. ONTAP's own words are never taken for one, an answer (an HTTP
# status) or a message this client wraps (a job that could not be
# followed), whatever they hold. Who rethrows an abort it caught wrapped
# does so in these words: the task ends as PVE ended it.
sub interrupt_words {
    my ($err) = @_;

    return undef if !defined($err);

    return "$err" =~ m{\A(?:
        \s*
        | command\ '[^\n]*'\ failed:[ ]
        | cfs-lock\ '[^'\n]*'\ error:[ ]
        | error\ with\ cfs\ lock\ '[^'\n]*':[ ]
        | cannot\ reach\ ONTAP\ API\ at\ \S+\ on\ [A-Z]+\ \S+:
            \ (?:connection\ lost\ while\ reading\ the\ reply:\ )?
    )($ABORT_WORDS)\b}x ? $1 : undef;
}

# True for the abort of the task (see interrupt_words).
sub is_interrupt {
    my ($err) = @_;

    return defined(interrupt_words($err)) ? 1 : 0;
}

# True for a request not sent because a time budget ran out (see
# with_deadline; the plugin's activation budget uses the same words).
sub is_budget_error {
    my ($err) = @_;

    return 0 if !defined($err) || defined(error_http_status($err));

    return "$err" =~ /\bONTAP time budget exhausted\b/ ? 1 : 0;
}

# May a write that died with $err (false: it succeeded) have taken effect?
# Not when ONTAP refused it (an HTTP status, or its job failed) or the time
# budget kept it from being sent; any other failure (no reply, a job that
# could not be followed or outlived the wait) may have come after ONTAP
# acted.
sub write_may_have_acted {
    my ($err) = @_;

    return 1 if !$err;
    return 0 if defined(error_http_status($err)) || is_budget_error($err)
        || "$err" =~ /\bONTAP job [0-9A-Za-z-]+\b[^\n]*? failed: /;

    return 1;
}

# Did a write that died with $err never reach ONTAP? The time budget kept it
# from being sent, or its connection could not be made, TLS handshake
# included (LWP's "Can't connect to <host>:443 (...)"): of any other
# transport failure of a write, the error says that it may still have
# reached ONTAP (see _do_request). An HTTP answer is ONTAP's to a request
# it got.
sub write_not_sent {
    my ($err) = @_;

    return 0 if !$err || defined(error_http_status($err));
    return 1 if is_budget_error($err);

    return "$err" =~ /\Acannot reach ONTAP API at \S+ on [A-Z]+ \S+: Can't connect to / ? 1 : 0;
}

# True for the error of a volume delete that took the volume offline and
# could not bring it back online (see delete_volume): the volume, and the
# namespace inside, stay unreachable until it is. Also when a caller
# prefixed the error.
sub is_left_offline_error {
    my ($err) = @_;

    return defined($err) && "$err" =~ /\(\Q$LEFT_OFFLINE\E: / ? 1 : 0;
}

# The error of a volume delete without what is_left_offline_error looks for,
# for a caller that brought the volume back online itself.
sub without_left_offline {
    my ($err) = @_;

    return $err if !defined($err);
    (my $res = "$err") =~ s/ \(\Q$LEFT_OFFLINE\E: [^()]*\)//;

    return $res;
}

# Did the request that just failed on this client fail because the object is
# not there ('not_found') or is already there ('exists')? Decided on the HTTP
# status (404 / 409) and on ONTAP's error code first. ONTAP's English message
# is only a fallback, and only ONTAP's own JSON message is looked at: an HTML
# page, our own hint text, an authentication or authorization refusal and an
# unreachable API can never be taken for a harmless outcome.
sub _failed_with {
    my ($self, $what) = @_;

    my $e = $self->{last_error} // return 0;
    my $status = $e->{status};
    return 0 if defined($status)
        && ($status < 400 || $status == 401 || $status == 403);
    my $code = $e->{code} // '';
    my $msg = $e->{message} // '';

    if ($what eq 'not_found') {
        return 1 if defined($status) && $status == 404;
        # 4 is ONTAP's generic "entry doesn't exist"
        return 1 if $code eq '4';
        return $msg =~ /not found|not exist|n't exist/i ? 1 : 0;
    }
    if ($what eq 'exists') {
        return 1 if defined($status) && $status == 409;
        return $msg =~ /already exists|duplicate/i ? 1 : 0;
    }

    return 0;
}

# Did the request that just failed on this client fail because ONTAP does
# not know its argument $arg (an older release)? ONTAP refuses an argument it
# does not know with a 400, "Unexpected argument" (code 262179), naming it.
sub _unknown_argument {
    my ($self, $arg) = @_;

    my $e = $self->{last_error} // return 0;
    return 0 if ($e->{status} // 0) != 400;
    my $msg = $e->{message} // '';
    return 0 if ($e->{target} // '') ne $arg && $msg !~ /(?<![\w.])\Q$arg\E(?![\w.])/;

    return ($e->{code} // '') eq '262179' || $msg =~ /\bunexpected argument\b/i ? 1 : 0;
}

sub _get    { return shift->_request('GET', @_); }
sub _post   { return shift->_request('POST', @_); }
sub _patch  { return shift->_request('PATCH', @_); }
sub _delete { return shift->_request('DELETE', @_); }

# helper: extract first record from a list query
sub _first_record {
    my ($self, $path) = @_;

    my $resp = $self->_get($path);
    my $records = $resp->{records} // [];

    return @$records ? $records->[0] : undef;
}

# A volume or namespace looked up by its exact name $name ($what says which,
# for the error). ONTAP reads a query value as a pattern: '*' matches
# anything, '|' joins alternatives, '!' negates, '<', '>' and '..' compare.
# A name holding one of them could match another object, another VM's disk
# included, so only the characters of the names the plugin makes may pass
# (a namespace path adds '/'; '.' and '-' are let through, '..' is not).
# Returns the name escaped for the query.
sub _exact_name_query {
    my ($what, $name) = @_;

    die "refusing to look up $what " . (defined($name) ? "'$name'" : '(none)')
        . " on ONTAP: it holds characters ONTAP reads as a query pattern\n"
        if !defined($name) || $name !~ m{\A[A-Za-z0-9_./-]+\z} || $name =~ m{\.\.};

    return uri_escape($name);
}

# The record of $path (a query by exact name, see _exact_name_query, that
# asks for the name field) whose name is $name, or undef: a record of
# another name is never taken for it, whatever ONTAP matched.
sub _named_record {
    my ($self, $path, $name) = @_;

    my $resp = $self->_get($path);
    for my $rec (@{$resp->{records} // []}) {
        return $rec if ref($rec) eq 'HASH' && defined($rec->{name}) && $rec->{name} eq $name;
    }

    return undef;
}

# helper: collect all records across paginated responses. ONTAP ends a page
# at max_records or when its GET return_timeout runs out, and links the rest
# with _links.next. A next link that repeats, or a listing that never ends,
# fails rather than looping (each page is bounded, the loop was not) or
# returning a partial list that callers would read as "these objects do not
# exist". num_records counts the records of one page, not of the collection:
# do not check the total against it.
sub _get_all_records {
    my ($self, $path) = @_;

    my (@all, %seen);
    my $url = $path;
    my $pages = 0;
    (my $what = $path) =~ s/\?.*//s;

    while (defined($url)) {
        die "ONTAP listing GET /api$what did not end after $MAX_PAGES pages;"
            . " refusing to return a partial list\n"
            if ++$pages > $MAX_PAGES;
        die "ONTAP listing GET /api$what repeated a next-page link;"
            . " refusing to return a partial list\n"
            if $seen{$url}++;

        my $resp = $self->_get($url);
        push @all, @{$resp->{records} // []};

        # ONTAP returns absolute path starting with /api
        my $next = $resp->{_links}{next}{href} // '';
        $next =~ s|^/api||;
        $url = $next ne '' ? $next : undef;
    }

    return \@all;
}

# Run $code with a temporarily lowered HTTP timeout (seconds). Used on the
# pvestatd polling paths (status, check_connection) so a hung ONTAP API
# degrades one storage's poll instead of stalling the daemon for the full
# default timeout. It bounds GETs: a write keeps a timeout above its
# return_timeout (see _request). Inside it a GET is not retried after a
# pause, the next poll being the retry. It bounds each wait for a byte, not
# the sum of several requests: see with_deadline for that. LWP's timeout
# setter returns the previous value.
sub with_timeout {
    my ($self, $timeout, $code) = @_;

    my $old = $self->{ua}->timeout($timeout);
    my $old_bounded = $self->{bounded};
    $self->{bounded} = 1;
    my @res = eval { $code->() };
    my $err = $@;
    $self->{ua}->timeout($old);
    $self->{bounded} = $old_bounded;
    die $err if $err;

    return wantarray ? @res : $res[0];
}

# Lightweight reachability probe of the REST endpoint itself: any real HTTP
# answer (even 401/403 - no credentials are sent) proves the API service and
# its TLS are alive; an LWP-internal error (connection refused, timeout, TLS
# verification failure) means it is not. A plain TCP probe cannot tell these
# apart. It may run on the kept-alive connection: if the server had closed or
# reset that one, the probe is resent at once on a new one (see _send).
sub probe {
    my ($self) = @_;

    my $alive = 0;
    $self->{probe_error} = undef;
    eval {
        $self->with_timeout(
            5,
            sub {
                my $req = HTTP::Request->new('GET', $self->{base_url});
                $req->header('X-Dot-Client-App' => $CLIENT_APP);
                my $resp = $self->_send($req, $self->{ua}->timeout);
                if (_is_internal($resp)) {
                    $self->{probe_error} = _one_line($resp->message, 200);
                }
                else {
                    $alive = 1;
                }
            },
        );
    };
    # an abort of the task says nothing of the API (see is_interrupt)
    die $@ if is_interrupt($@);
    $self->{probe_error} //= _one_line($@, 200) if $@;

    return $alive;
}

# Why the last probe found the API not alive (LWP's reason: connection
# refused, timeout, certificate verification failed, ...), or undef.
sub probe_error { return $_[0]->{probe_error}; }

# -- SVM ---------------------------------------------------------------

sub get_svm_uuid {
    my ($self) = @_;

    return $self->{_svm_uuid} if $self->{_svm_uuid};

    my $name = uri_escape($self->{vserver});
    my $svm = $self->_first_record(
        "/svm/svms?name=$name&fields=uuid",
    );
    die "SVM '$self->{vserver}' not found\n" if !$svm;

    $self->{_svm_uuid} = $svm->{uuid};

    return $self->{_svm_uuid};
}

# -- volume operations -------------------------------------------------

sub get_volume_uuid {
    my ($self, $vol_name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $name = _exact_name_query('volume', $vol_name);
    my $vol = $self->_named_record(
        "/storage/volumes?name=$name"
            . "&svm.name=$svm&fields=uuid,name",
        $vol_name,
    );

    return $vol ? $vol->{uuid} : undef;
}

# What tells volume $vol_name from another of that name, made meanwhile by
# another storage with the same prefix on the SVM, or a deleted disk
# recovered under its old name: its UUID and its comment (the mark a create
# gives it, see create_volume). undef when there is no volume of that name.
sub get_volume_identity {
    my ($self, $vol_name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $name = _exact_name_query('volume', $vol_name);
    my $vol = $self->_named_record(
        "/storage/volumes?name=$name&svm.name=$svm&fields=uuid,name,comment",
        $vol_name,
    );

    return $vol ? { uuid => $vol->{uuid}, comment => $vol->{comment} } : undef;
}

# The name and comment of the volume of UUID $vol_uuid, read by that UUID (a
# read by name may still miss a new volume on a slow ONTAP), or undef when
# ONTAP knows no volume of that UUID (404)
sub get_volume_identity_by_uuid {
    my ($self, $vol_uuid) = @_;

    die "no volume UUID to read\n" if !defined($vol_uuid) || $vol_uuid !~ m/\A[0-9A-Za-z-]+\z/;
    my $vol = eval { $self->_get("/storage/volumes/$vol_uuid?fields=uuid,name,comment") };
    if (my $err = $@) {
        return undef if (error_http_status($err) // 0) == 404;
        die $err;
    }

    return $vol && defined($vol->{uuid})
        ? { uuid => $vol->{uuid}, name => $vol->{name}, comment => $vol->{comment} }
        : undef;
}

# Look up a volume's UUID and its current snapshot policy name in one call, so a
# caller reconciling the schedule can skip the PATCH when it is already correct.
# Returns { uuid, name } or undef when the volume does not exist.
sub get_volume_snapshot_policy {
    my ($self, $vol_name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $name = _exact_name_query('volume', $vol_name);
    my $vol = $self->_named_record(
        "/storage/volumes?name=$name"
            . "&svm.name=$svm&fields=uuid,name,snapshot_policy.name",
        $vol_name,
    );
    return undef if !$vol;

    return {
        uuid => $vol->{uuid},
        name => $vol->{snapshot_policy}{name} // '',
    };
}

# List volumes (optionally by name pattern) with their creation time and
# state, used by the stranded-object sweep to skip allocations that may still
# be in flight and volumes ONTAP took offline. A deleted volume waiting in the
# recovery queue is not expected here.
sub list_volumes_create_time {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm"
        . "&fields=uuid,name,create_time,state";
    $q .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($q);
}

# List volumes (optionally by name pattern) with what tells that one is about
# to be full, ONTAP then refusing the writes to its namespace: the used
# space and the autosize ceiling of a volume that grows by itself; for one
# that does not (autosize.mode), its size, what is left of it and what
# snapshots hold, with their reserve. Should ONTAP refuse the request (a
# field its release does not know), the first two are asked for alone, which
# is what the warning went by before 1.4-3: the volumes that grow by
# themselves are judged as before.
sub list_volume_autosize {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm&fields=name,space.used,autosize.maximum";
    my $name = $pattern ? "&name=" . uri_escape($pattern) : '';

    my $res = eval {
        $self->_get_all_records(
            "$q,autosize.mode,space.size,space.available,space.snapshot.used,"
                . "space.snapshot.reserve_percent$name",
        );
    };
    return $res if $res;
    my $err = $@;
    die $err if (error_http_status($err) // 0) != 400;

    return $self->_get_all_records("$q$name");
}

# List volumes (optionally by name pattern) with their UUID and snapshot policy
# name. Used to reconcile per-volume schedules when the storage policy changes.
sub list_volume_snapshot_policies {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm"
        . "&fields=uuid,name,snapshot_policy.name";
    $q .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($q);
}

# List volumes (optionally by name pattern) with their UUID and the snapshot
# autodelete settings set_volume_snapshot_autodelete manages, so that a
# reconcile only PATCHes the volumes that differ.
sub list_volume_snapshot_autodelete {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm&fields=uuid,name,"
        . "space.snapshot.autodelete.enabled,space.snapshot.autodelete.prefix,"
        . "space.snapshot.autodelete.defer_delete";
    $q .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($q);
}

# Snapshot reserve percent create_volume sets for the options %opts. A
# scheduled snapshot policy lives on the consistency group, not on the member
# volume, so the volume's own policy can be 'none' while snapshots still land
# on it - the reserve is sized from schedule_active (whether any schedule is
# configured) rather than from this volume's own policy, falling back to the
# volume policy when the caller does not say. A function of its own so the
# plugin sizes a FlexVol with the very reserve it will get.
sub snapshot_reserve_percent {
    my (%opts) = @_;

    return int($opts{snapshot_reserve}) if defined($opts{snapshot_reserve});

    my $schedule_active =
        defined($opts{schedule_active})
        ? $opts{schedule_active}
        : (($opts{snapshot_policy} // 'none') ne 'none');

    return $schedule_active ? 5 : 0;
}

sub create_volume {
    my ($self, $vol_name, $size_bytes, %opts) = @_;

    my $snap_policy = $opts{snapshot_policy} // 'none';
    my $reserve = $opts{space_reserve} // 'none';

    my $body = {
        name            => $vol_name,
        svm             => { name => $self->{vserver} },
        size            => int($size_bytes),
        guarantee       => { type => $reserve },
        snapshot_policy => { name => $snap_policy },
    };

    $body->{space} = {
        snapshot => { reserve_percent => snapshot_reserve_percent(%opts) },
    };

    # the create's mark (see get_volume_identity): what tells the volume
    # ONTAP makes from another of the name
    $body->{comment} = $opts{comment} if defined($opts{comment}) && $opts{comment} ne '';

    if ($opts{aggregate}) {
        $body->{aggregates} = [{ name => $opts{aggregate} }];
    }

    # encryption (opt-in): only act when explicitly configured.
    #   unset -> inherit the ONTAP/aggregate default (send nothing), so volume
    #            creation never fails on clusters without a configured key
    #            manager; false -> explicitly disable; true -> rely on NAE
    #            (aggregate-level) when present, otherwise request NVE.
    if (defined($opts{encryption})) {
        if (!$opts{encryption}) {
            $body->{encryption} = { enabled => JSON::false };
        }
        else {
            # a lookup that fails asks for NVE; an abort of the task ends the
            # creation before its POST
            my $nae = $self->_is_aggregate_nae($opts{aggregate});
            $body->{encryption} = { enabled => JSON::true } if !$nae;
        }
    }

    # QoS (mutually exclusive)
    if ($opts{qos_policy}) {
        $body->{qos} = {
            policy => { name => $opts{qos_policy} },
        };
    }
    elsif ($opts{adaptive_qos_policy}) {
        $body->{qos} = {
            policy => { name => $opts{adaptive_qos_policy} },
        };
    }

    # FabricPool tiering
    if ($opts{tiering_policy}) {
        $body->{tiering} = { policy => $opts{tiering_policy} };
    }

    # autosize: let the FlexVol grow to absorb snapshot/overwrite space, so
    # that ONTAP does not refuse the writes to the thin namespace it hosts
    # once its container is full. The namespace itself is fixed-size; this
    # only enlarges its container.
    if ($opts{autosize}) {
        my $max_pct = int($opts{autosize_max_percent} || 300);
        $max_pct = 105 if $max_pct < 105;
        $body->{autosize} = {
            mode    => 'grow',
            maximum => int($size_bytes * $max_pct / 100),
        };
    }

    # $opts{job} (a scalar reference): the job of a create ONTAP has not
    # finished when the wait for it is over, for the caller to follow (see
    # _wait_for_job)
    return $self->_post("/storage/volumes", $body, { job => $opts{job} });
}

# Adjust a volume's autosize ceiling (used after a resize so the grow limit
# keeps tracking the new size).
sub set_volume_autosize {
    my ($self, $vol_uuid, $max_bytes) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { autosize => { mode => 'grow', maximum => int($max_bytes) } },
    );
}

# Configure ONTAP snapshot autodelete on a FlexVol (PATCH-only - ONTAP rejects
# these fields at volume creation, error 262196). When the volume nears full,
# ONTAP deletes the oldest snapshots first; snapshots whose name starts with
# $defer_prefix are deferred to last resort. Autosize growth remains the first
# response - autodelete engages when growing no longer suffices.
sub set_volume_snapshot_autodelete {
    my ($self, $vol_uuid, $enabled, $defer_prefix) = @_;

    my $autodelete =
        $enabled
        ? {
            enabled           => JSON::true,
            trigger           => 'volume',
            delete_order      => 'oldest_first',
            defer_delete      => 'prefix',
            prefix            => $defer_prefix,
            commitment        => 'try',
            target_free_space => 20,
        }
        : { enabled => JSON::false };

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { space => { snapshot => { autodelete => $autodelete } } },
    );
}

# Set a FlexVol's own scheduled-snapshot policy. Used to clear a member
# volume's schedule ('none') once the consistency group carries it, or to set a
# per-volume schedule as a fallback for a disk that could not join the CG.
sub set_volume_snapshot_policy {
    my ($self, $vol_uuid, $policy) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { snapshot_policy => { name => $policy } },
    );
}

# Rename a FlexVol. The contained namespace path follows the new volume name.
sub set_volume_name {
    my ($self, $vol_uuid, $new_name) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { name => $new_name },
    );
}

# Take a FlexVol offline and delete it. When the delete fails, the volume is
# brought back online; if that fails too, the error says the volume was left
# offline (see is_left_offline_error), or that ONTAP no longer knows it.
sub delete_volume {
    my ($self, $vol_uuid, $force) = @_;

    my $path = "/storage/volumes/$vol_uuid";
    # ONTAP's refusals of this delete, once it failed (see delete_refused_for),
    # and what it left the volume in (see delete_left_state)
    $self->{delete_refusal} = undef;
    $self->{delete_left} = undef;

    # The DELETE, or the PATCH that brings the volume back online, must follow
    # the offline PATCH within the same time budget, which refuses any write
    # with less than a write's minimum left (see _request): with too little
    # time for the DELETE once that PATCH has answered, nothing is changed.
    my $left = $self->_time_left();
    die "ONTAP time budget exhausted, DELETE /api$path not sent\n"
        if defined($left) && $left < write_floor() + $OFFLINE_ANSWER;

    # A write's usual margin leaves the DELETE its time once ONTAP answers
    # the offline PATCH, even after the whole of its return_timeout, as a
    # slow array takes. The smaller margin of a clean-up's writes (see
    # $WRITE_MARGIN) does not, not even for the late DELETE below: with room
    # in the budget for both, the PATCH then leaves the DELETE a write's
    # minimum, at the cost of its own return_timeout. With less room it goes
    # as before.
    my $offline_patch = sub { $self->_patch($path, { state => "offline" }) };
    eval {
        if (defined($left) && _write_margin() < $LATE_DELETE_RESERVE + 2
            && $left >= 2 * write_floor() + 1)
        {
            $self->with_deadline($left - write_floor() - 1, $offline_patch);
        }
        else {
            $offline_patch->();
        }
    };
    my $offline_err = $@;
    my $offline_refusal = $self->{last_error};
    $offline_err =~ s/\s+\z//;
    # offline unless ONTAP refused the PATCH or its job failed, which is what
    # last_error then holds (never what a job poll ran into, see
    # _wait_for_job), or it was never sent: a write whose reply was lost, or
    # whose job could not be followed, may have taken effect
    my $offline = $offline_err eq ''
        || !(defined($offline_refusal) || is_budget_error($offline_err));

    # Without $force the volume is parked in the ONTAP volume recovery queue
    # (recoverable by the cluster admin for the retention period) - the safe
    # default for disks that held real data. With $force it is removed
    # immediately and permanently; callers use that for rollback of half-
    # provisioned volumes, or when the storage sets force_delete (a parked
    # FlexClone pins its base image until purged, which blocks template
    # deletion for SVM-scoped accounts). An ONTAP that does not know the
    # argument (before 9.12, see %NO_FORCE_WARNED) gets the delete without
    # it while the volume is offline, and is not asked for it again by this
    # client: the volume waits in the queue rather than not being deleted.
    my $q = $force && !$self->{no_force_delete} ? '?force=true' : '';
    # Once the volume is offline, a DELETE the budget would not send with a
    # write's usual margin goes out late: with what is left but
    # $LATE_DELETE_RESERVE seconds, which the PATCH that brings the volume
    # back online keeps should the DELETE fail (its job then followed until
    # then). The offline PATCH of a slow array can take the time kept for
    # the DELETE (a lab's did under its nightly load), and putting the volume
    # back costs a caller's clean-up more writes than the delete. So goes
    # the delete without 'force' that follows an ONTAP that does not know
    # the argument. An answer that comes too late is a failure, after which
    # ONTAP may still delete the volume: the PATCH below then finds it gone,
    # or the caller's clean-up does.
    my $send = sub {
        my ($query) = @_;
        my $r = eval { $self->_delete("$path$query") };
        my $e = $@;
        if ($e && $offline_err eq '' && is_budget_error($e)) {
            $r = eval {
                $self->with_deadline(($self->_time_left() // 0) - $LATE_DELETE_RESERVE, sub {
                    local $WRITE_MARGIN = 1;
                    return $self->_delete("$path$query");
                });
            };
            $e = $@;
        }
        die $e if $e;
        return $r;
    };
    my $res = eval { $send->($q) };
    my $del_err = $@;
    if ($del_err && $q ne '' && $self->_unknown_argument('force')) {
        $self->{no_force_delete} = 1;
        warn "ONTAP at $self->{mgmt_ip} does not know the 'force' argument of a volume"
            . " delete (it needs ONTAP 9.12): the volumes the plugin deletes for good"
            . " (force_delete, backup fleecing images, the clean-up of a failed"
            . " allocation) wait in the volume recovery queue for the SVM's retention"
            . " period instead, keeping their space; 'volume recovery-queue purge"
            . " -vserver $self->{vserver} -volume <name>' (advanced privilege) frees it\n"
            if !$NO_FORCE_WARNED{ $self->{mgmt_ip} }++;
        $res = eval { $send->('') };
        $del_err = $@;
    }
    if (my $err = $del_err) {
        $err =~ s/\s+\z//;
        # kept before the online PATCH below resets last_error
        $self->{delete_refusal} = { delete => $self->{last_error}, offline => $offline_refusal };
        # ONTAP's refusal to take the volume offline is often the reason
        # it refused the delete: keep it, after the delete's own error. A
        # delete ONTAP gave no HTTP answer to (unreachable, not sent, a job)
        # keeps its error alone, as callers classify the error by the first
        # HTTP status in it (see error_http_status): the offline failure is
        # then only warned about.
        if ($offline_err ne '') {
            if (defined(error_http_status($err))) {
                $err .= " (taking it offline first failed: $offline_err)";
            }
            else {
                warn "taking volume $vol_uuid offline before deleting it failed:"
                    . " $offline_err\n";
            }
        }
        # never leave the volume stranded offline on a failed delete, or
        # say so when it cannot be brought back (ONTAP refused, or no time
        # was left: the caller's clean-up may still do it). Sent with what
        # the budget has left, however little: an answer that comes too
        # late counts as a failure, which the caller's clean-up retries.
        eval {
            local $WRITE_MARGIN = 1;
            $self->_patch($path, { state => "online" });
        };
        if ($@) {
            # ONTAP no longer knows the volume (404, or its "entry doesn't
            # exist" code 4): the delete took effect after all, its reply
            # lost or its job finished late, and nothing is left offline.
            # Decided on ONTAP's status and code only, never on its English
            # text, and never on an authentication or authorization refusal.
            my $e = $self->{last_error} // {};
            my $status = $e->{status};
            my $gone = !(defined($status) && ($status == 401 || $status == 403))
                && (($status // 0) == 404 || ($e->{code} // '') eq '4');
            if ($gone) {
                $err .= " (ONTAP no longer knows the volume: the delete most likely took"
                    . " effect)";
                $self->{delete_left} = 'gone';
            }
            elsif ($offline) {
                $err .= " ($LEFT_OFFLINE: bring it back online on ONTAP with 'volume online"
                    . " -vserver $self->{vserver} -volume <name>', or retry the delete)";
                $self->{delete_left} = 'offline';
            }
        }
        else {
            $self->{delete_left} = 'online';
        }
        die "$err\n";
    }

    return $res;
}

# What the volume delete that just failed on this client (see delete_volume)
# left the volume in, as far as the client can tell: 'online' (brought back
# online), 'offline' (taken offline, and not brought back: its error says so
# too, see is_left_offline_error), 'gone' (ONTAP no longer knows it), or
# undef: nothing was sent, or the volume is as it was before the call, which
# an earlier delete may have left offline. Its error alone cannot tell a
# DELETE the time budget refused after the offline PATCH, the volume then
# brought back online, from one refused before anything was sent.
sub delete_left_state {
    my ($self) = @_;

    return $self->{delete_left};
}

# Did the volume delete that just failed on this client (see delete_volume)
# fail because ONTAP refused it for a reason that matches $re? Decided on
# ONTAP's own reply only: the DELETE refused with an HTTP status other than
# 401 and 403, or its job failed, and ONTAP's message for it, or for its
# refusal to take the volume offline first when the error quotes that one
# (an HTTP refusal of the DELETE), matches. Never on a name: not on the
# error text, which also names the SVM and the management host, and not on
# the names ONTAP's message carries itself. Its refusals of a volume delete
# quote the volume and the SVM ('Volume "<name>" in SVM "<svm>" cannot be
# taken offline ...', 'Cannot create or delete volumes on Vserver "<svm>"
# ...' in the REST reference), so whatever it quotes is left out, and so are
# the SVM, the management host and @names (the caller's volume and
# namespace) where they stand unquoted: an SVM such as 'svm-lun' must not
# pass for ONTAP's reason. Leaving out too much only makes a refusal that
# matched not match: the caller then takes it for what it says.
sub delete_refused_for {
    my ($self, $re, @names) = @_;

    my $r = $self->{delete_refusal} // return 0;
    my $refused = sub {
        my ($e) = @_;
        return 0 if ref($e) ne 'HASH';
        my $status = $e->{status};
        return !(defined($status) && ($status < 400 || $status == 401 || $status == 403));
    };
    my $del = $r->{delete};
    return 0 if !$refused->($del);

    my @said = ($del);
    push @said, $r->{offline} if defined($del->{status}) && $refused->($r->{offline});

    # the longest first: an SVM 'svm' must not cut a host 'svm.lun.example'
    # short of being left out whole
    @names = sort { length($b) <=> length($a) }
        grep { defined($_) && $_ ne '' } $self->{vserver}, $self->{mgmt_ip}, @names;
    my $reason = sub {
        my ($text) = @_;
        $text //= '';
        $text =~ s/"[^"]*"|'[^']*'/ /g;
        # a whole name only, as a word of the text: an SVM 'lun' leaves
        # 'LUNs' alone
        $text =~ s/(?<![\w.-])\Q$_\E(?![\w-])/ /gi for @names;
        return $text;
    };

    return (grep { $reason->($_->{message}) =~ $re } @said) ? 1 : 0;
}

# A volume's UUID, size, snapshot reserve percent and autosize ceiling, read
# before a resize so the FlexVol only ever grows and its ceiling is never
# lowered. Returns the volume record (space.size, space.snapshot.
# reserve_percent, autosize.maximum) or undef when the volume does not exist.
sub get_volume_space {
    my ($self, $vol_name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $name = _exact_name_query('volume', $vol_name);

    return $self->_named_record(
        "/storage/volumes?name=$name&svm.name=$svm"
            . "&fields=uuid,name,space.size,space.snapshot.reserve_percent,"
            . "autosize.maximum",
        $vol_name,
    );
}

sub resize_volume {
    my ($self, $vol_uuid, $new_size) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { size => int($new_size) },
    );
}

# Read one job's state. Works for the caller's own jobs even on SVM-scoped
# accounts (verified live: vsadmin can read the job it just created, while the
# /cluster/jobs collection stays forbidden).
sub get_job {
    my ($self, $job_uuid) = @_;

    return $self->_get("/cluster/jobs/$job_uuid");
}

# Where a FlexVol's data is: the volume record with its aggregates (name)
# and, when ONTAP reports one, the state and destination aggregate of its
# volume move. Read before a volume move is requested, so that a handoff run
# again does not ask for one already under way or done.
sub get_volume_location {
    my ($self, $vol_uuid) = @_;

    return $self->_get(
        "/storage/volumes/$vol_uuid?fields=aggregates.name,movement.state,"
            . "movement.destination_aggregate.name",
    );
}

# Start relocating a FlexVol to another aggregate (ONTAP volume move) and
# return the job uuid. Non-disruptive and potentially hours-long, so the job
# is not followed - callers poll get_job() briefly to catch an early
# authorization failure (SVM-scoped accounts cannot move volumes).
sub move_volume_aggregate {
    my ($self, $vol_uuid, $aggr_name) = @_;

    my $res = $self->_request(
        'PATCH',
        "/storage/volumes/$vol_uuid",
        { movement => { destination_aggregate => { name => $aggr_name } } },
        { no_job_follow => 1 },
    );

    return $res->{job}{uuid};
}

# Apply a QoS policy group to a FlexVol (used when a disk is handed off to a
# storage configured with a different QoS class).
sub set_volume_qos_policy {
    my ($self, $vol_uuid, $policy) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { qos => { policy => { name => $policy } } },
    );
}

# Bring a FlexVol back online (after a delete that took it offline and then
# failed). The contained namespace becomes reachable again once its volume
# is online.
sub set_volume_online {
    my ($self, $vol_uuid) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { state => "online" },
    );
}

# Create a FlexClone of $src_vol named $new_vol. The clone shares blocks with
# the parent until split. If $snapshot is given the clone is based on it,
# otherwise ONTAP creates a base snapshot automatically. $job (a scalar
# reference, optional) as for create_volume; $comment, the create's mark (see
# get_volume_identity), as create_volume's.
sub clone_volume {
    my ($self, $new_vol, $src_vol, $snapshot, $job, $comment) = @_;

    my $clone = {
        parent_volume => { name => $src_vol },
        is_flexclone  => JSON::true,
    };
    $clone->{parent_snapshot} = { name => $snapshot } if $snapshot;
    my $body = {
        name  => $new_vol,
        svm   => { name => $self->{vserver} },
        clone => $clone,
    };
    $body->{comment} = $comment if defined($comment) && $comment ne '';

    return $self->_post("/storage/volumes", $body, { job => $job });
}

# Start splitting a FlexClone from its parent so it becomes an independent
# volume. The split runs in the background on the controller.
sub split_volume_clone {
    my ($self, $vol_uuid) = @_;

    return $self->_patch(
        "/storage/volumes/$vol_uuid",
        { clone => { split_initiated => JSON::true } },
    );
}

# List volumes (optionally by name pattern) with their FlexClone parent volume,
# used to reconstruct PVE compound volnames for linked clones.
sub list_volume_clone_parents {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm"
        . "&fields=name,clone.parent_volume.name";
    $q .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($q);
}

# List the FlexClone volumes whose parent is $parent_vol, with the snapshot
# each was cloned from: a clone keeps that snapshot, and the parent volume,
# from being deleted. Used to explain such a refusal. A deleted clone parked
# in the volume recovery queue still does so, but is not expected here.
sub list_volume_clones {
    my ($self, $parent_vol) = @_;

    my $svm = uri_escape($self->{vserver});
    my $parent = uri_escape($parent_vol);

    return $self->_get_all_records(
        "/storage/volumes?svm.name=$svm&clone.parent_volume.name=$parent"
            . "&fields=name,clone.parent_snapshot.name",
    );
}

# -- NVMe namespace operations -----------------------------------------

sub create_namespace {
    my ($self, $vol_name, $ns_name, $size_bytes, $os_type) = @_;

    $os_type //= 'linux';

    return $self->_post(
        "/storage/namespaces?return_records=true",
        {
            svm     => { name => $self->{vserver} },
            name    => "/vol/$vol_name/$ns_name",
            os_type => $os_type,
            space   => {
                block_size => 4096,
                size       => int($size_bytes),
            },
        },
    );
}

sub delete_namespace {
    my ($self, $ns_uuid) = @_;

    return $self->_delete("/storage/namespaces/$ns_uuid");
}

sub get_namespace_by_name {
    my ($self, $ns_path) = @_;

    my $encoded = _exact_name_query('namespace', $ns_path);
    my $svm = uri_escape($self->{vserver});

    return $self->_named_record(
        "/storage/namespaces?name=$encoded&svm.name=$svm"
            . "&fields=uuid,name,space,status,location",
        $ns_path,
    );
}

sub list_namespaces {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $query = "/storage/namespaces?svm.name=$svm"
        . "&fields=uuid,name,space,status,location";
    $query .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($query);
}

sub resize_namespace {
    my ($self, $ns_uuid, $new_size) = @_;

    return $self->_patch(
        "/storage/namespaces/$ns_uuid",
        { space => { size => int($new_size) } },
    );
}

# -- NVMe subsystem operations -----------------------------------------

sub get_subsystem {
    my ($self, $name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $esc_name = uri_escape($name);

    return $self->_first_record(
        "/protocols/nvme/subsystems"
            . "?name=$esc_name&svm.name=$svm&fields=uuid,name,target_nqn",
    );
}

sub create_subsystem {
    my ($self, $name, $os_type) = @_;

    $os_type //= 'linux';

    return $self->_post(
        "/protocols/nvme/subsystems",
        {
            svm     => { name => $self->{vserver} },
            name    => $name,
            os_type => $os_type,
        },
    );
}

# Host entry $hostnqn of subsystem $subsys_uuid, or undef. %want also asks for
# its auth settings: chap => 1 for dh_hmac_chap.mode, tls => 1 for
# tls.key_type. Only when asked: these fields came with NVMe in-band
# authentication and TLS, in ONTAP releases newer than the oldest one the
# plugin supports, and ONTAP refuses a request naming a field it does not
# know with HTTP 400. Such a refusal is retried without them, and the entry
# then comes back with auth_unknown set: a caller must not read the missing
# fields as "no auth".
sub get_subsystem_host {
    my ($self, $subsys_uuid, $hostnqn, %want) = @_;

    my $esc = uri_escape($hostnqn);
    my $path = "/protocols/nvme/subsystems/$subsys_uuid/hosts?nqn=$esc&fields=nqn";
    my @auth;
    push @auth, 'dh_hmac_chap.mode' if $want{chap};
    push @auth, 'tls.key_type' if $want{tls};
    return $self->_first_record($path) if !@auth;

    my $host = eval { $self->_first_record(join(',', $path, @auth)) };
    if (my $err = $@) {
        die $err if (error_http_status($err) // 0) != 400;
        $host = $self->_first_record($path);
        $host->{auth_unknown} = 1 if $host;
    }

    return $host;
}

# Host entries of subsystem $subsys_uuid, each { nqn }.
sub list_subsystem_hosts {
    my ($self, $subsys_uuid) = @_;

    return $self->_get_all_records("/protocols/nvme/subsystems/$subsys_uuid/hosts?fields=nqn");
}

sub remove_host_from_subsystem {
    my ($self, $subsys_uuid, $hostnqn) = @_;

    my $esc = uri_escape($hostnqn);
    return $self->_delete(
        "/protocols/nvme/subsystems/$subsys_uuid/hosts/$esc",
    );
}

sub add_host_to_subsystem {
    my ($self, $subsys_uuid, $hostnqn, $auth) = @_;

    my $host = { nqn => $hostnqn };
    if ($auth && $auth->{dhchap_secret}) {
        # NVMe in-band authentication (DH-HMAC-CHAP); hash_function and
        # group_size default to sha_256 / 2048_bit on the ONTAP side
        $host->{dh_hmac_chap} = { host_secret_key => $auth->{dhchap_secret} };
        $host->{dh_hmac_chap}{controller_secret_key} = $auth->{dhchap_ctrl}
            if $auth->{dhchap_ctrl};
    }
    if ($auth && $auth->{tls_psk}) {
        # NVMe/TCP-TLS: configure the pre-shared key on the host entry
        $host->{tls} = {
            key_type       => 'configured',
            configured_psk => $auth->{tls_psk},
        };
    }

    eval {
        $self->_post(
            "/protocols/nvme/subsystems/$subsys_uuid/hosts", $host,
        );
    };
    if (my $err = $@) {
        # already registered (HTTP 409, or ONTAP's wording for it)
        return if $self->_failed_with('exists');
        die $err;
    }
}

sub map_namespace_to_subsystem {
    my ($self, $subsys_uuid, $ns_uuid) = @_;

    return $self->_post(
        "/protocols/nvme/subsystem-maps",
        {
            svm       => { name => $self->{vserver} },
            subsystem => { uuid => $subsys_uuid },
            namespace => { uuid => $ns_uuid },
        },
    );
}

sub unmap_namespace_from_subsystem {
    my ($self, $subsys_uuid, $ns_uuid) = @_;

    eval {
        $self->_delete(
            "/protocols/nvme/subsystem-maps"
                . "/$subsys_uuid/$ns_uuid",
        );
    };
    if (my $err = $@) {
        # already unmapped: teardown is idempotent. A 404 for another reason
        # should not hide a live map for long, assuming ONTAP refuses to
        # delete a namespace that is still mapped unless asked to (the plugin
        # never asks): the namespace delete that follows would then fail.
        return if $self->_failed_with('not_found');
        die $err;
    }
}

sub get_namespace_subsystem_map {
    my ($self, $ns_uuid) = @_;

    my $svm = uri_escape($self->{vserver});
    my $path = "/protocols/nvme/subsystem-maps"
        . "?namespace.uuid=$ns_uuid"
        . "&svm.name=$svm&fields=subsystem,namespace";

    return $self->_get_all_records($path);
}

# -- consistency group operations --------------------------------------

sub get_consistency_group {
    my ($self, $cg_name) = @_;

    my $svm = uri_escape($self->{vserver});
    my $name = uri_escape($cg_name);

    return $self->_first_record(
        "/application/consistency-groups"
            . "?svm.name=$svm&name=$name"
            . "&fields=uuid,name,volumes,snapshot_policy",
    );
}

# List consistency groups (optionally by name pattern) with their UUID, member
# volumes and snapshot policy. Used to reconcile CG schedules on a policy change.
sub list_consistency_groups {
    my ($self, $pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/application/consistency-groups?svm.name=$svm"
        . "&fields=uuid,name,volumes,snapshot_policy";
    $q .= "&name=" . uri_escape($pattern) if $pattern;

    return $self->_get_all_records($q);
}

sub create_consistency_group {
    my ($self, $cg_name, $volume_names, $snap_policy) = @_;

    my @volumes = map {
        { name => $_, provisioning_options => { action => "add" } }
    } @{$volume_names // []};

    my $body = {
        svm  => { name => $self->{vserver} },
        name => $cg_name,
    };
    $body->{volumes} = \@volumes if @volumes;

    # Scheduled snapshots are taken at the CG level so they are atomic across
    # all member volumes (ONTAP fences I/O across the CG). The member FlexVols
    # therefore carry no schedule of their own. 'none' is a valid built-in
    # policy and is sent explicitly so the CG never inherits an unexpected
    # scheduled policy from the SVM default.
    $body->{snapshot_policy} = { name => $snap_policy }
        if defined($snap_policy);

    return $self->_post(
        "/application/consistency-groups?return_records=true",
        $body,
    );
}

# Set (or change) the consistency group's scheduled-snapshot policy. Scheduled
# CG snapshots are atomic across all member volumes, unlike independent
# per-volume snapshot policies. Used to keep the CG in sync with the storage
# config and to upgrade a CG created before a policy was set on it.
sub set_consistency_group_snapshot_policy {
    my ($self, $cg_uuid, $policy) = @_;

    return $self->_patch(
        "/application/consistency-groups/$cg_uuid",
        { snapshot_policy => { name => $policy } },
    );
}

sub add_volume_to_consistency_group {
    my ($self, $cg_uuid, $vol_name) = @_;

    return $self->_patch(
        "/application/consistency-groups/$cg_uuid",
        {
            volumes => [{
                name                 => $vol_name,
                provisioning_options => { action => "add" },
            }],
        },
    );
}

# Dissociate a volume from a consistency group (does not delete the volume).
# Requires ONTAP 9.12.1+ (CG membership PATCH). Mirror of the add operation.
sub remove_volume_from_consistency_group {
    my ($self, $cg_uuid, $vol_name) = @_;

    return $self->_patch(
        "/application/consistency-groups/$cg_uuid",
        {
            volumes => [{
                name                 => $vol_name,
                provisioning_options => { action => "remove" },
            }],
        },
    );
}

# Does consistency group $cg_uuid exist? 0 when ONTAP answers that its URL
# is not found (404); any other failure dies.
sub consistency_group_exists {
    my ($self, $cg_uuid) = @_;

    my $ok = eval { $self->_get("/application/consistency-groups/$cg_uuid?fields=uuid"); 1 };
    return 1 if $ok;
    my $err = $@;
    return 0 if (error_http_status($err) // 0) == 404;
    die $err;
}

sub delete_consistency_group {
    my ($self, $cg_uuid) = @_;

    return $self->_delete(
        "/application/consistency-groups/$cg_uuid",
    );
}

# -- CG snapshot operations --------------------------------------------

sub create_cg_snapshot {
    my ($self, $cg_uuid, $snap_name, $comment) = @_;

    my $body = { name => $snap_name };
    $body->{comment} = $comment if $comment;

    return $self->_post(
        "/application/consistency-groups/$cg_uuid/snapshots",
        $body,
    );
}

sub list_cg_snapshots {
    my ($self, $cg_uuid, $filter) = @_;

    my $q = "/application/consistency-groups/$cg_uuid"
        . "/snapshots?fields=uuid,name,create_time,comment";
    $q .= "&name=" . uri_escape($filter) if $filter;

    return $self->_get_all_records($q);
}

sub get_cg_snapshot_by_name {
    my ($self, $cg_uuid, $snap_name) = @_;

    my $snaps = $self->list_cg_snapshots($cg_uuid, $snap_name);

    return @$snaps ? $snaps->[0] : undef;
}

# Fetch one CG snapshot by name including its member-volume set and partial
# flag - used to validate that a restore still matches the CG's current
# membership before reverting anything.
sub get_cg_snapshot_detail {
    my ($self, $cg_uuid, $snap_name) = @_;

    my $name = uri_escape($snap_name);

    return $self->_first_record(
        "/application/consistency-groups/$cg_uuid/snapshots"
            . "?name=$name&fields=uuid,name,create_time,is_partial,"
            . "snapshot_volumes.volume.name",
    );
}

sub delete_cg_snapshot {
    my ($self, $cg_uuid, $snap_uuid) = @_;

    return $self->_delete(
        "/application/consistency-groups/$cg_uuid"
            . "/snapshots/$snap_uuid",
    );
}

# A rollback writes the VM config and may start the VM right after the
# restore: its job is confirmed, never assumed done (see _wait_for_job). A
# finished restore cannot be told from a running one by the snapshots left.
# $job (a scalar reference, optional) gets the job of a restore ONTAP
# accepted that can be followed further, see follow_job.
sub restore_cg_snapshot {
    my ($self, $cg_uuid, $snap_uuid, $job) = @_;

    return $self->_request(
        'PATCH',
        "/application/consistency-groups/$cg_uuid",
        { restore_to => { snapshot => { uuid => $snap_uuid } } },
        { confirm_job => 1, job => $job },
    );
}

# -- volume-level snapshot operations ----------------------------------

sub create_snapshot {
    my ($self, $vol_uuid, $snap_name, $comment) = @_;

    my $body = { name => $snap_name };
    $body->{comment} = $comment if $comment;

    return $self->_post(
        "/storage/volumes/$vol_uuid/snapshots", $body,
    );
}

sub delete_snapshot {
    my ($self, $vol_uuid, $snap_uuid) = @_;

    return $self->_delete(
        "/storage/volumes/$vol_uuid/snapshots/$snap_uuid",
    );
}

sub list_snapshots {
    my ($self, $vol_uuid, $filter) = @_;

    my $q = "/storage/volumes/$vol_uuid/snapshots"
        . "?fields=name,create_time,comment";
    $q .= "&name=" . uri_escape($filter) if $filter;

    return $self->_get_all_records($q);
}

sub get_snapshot_by_name {
    my ($self, $vol_uuid, $snap_name) = @_;

    my $snaps = $self->list_snapshots($vol_uuid, $snap_name);

    return @$snaps ? $snaps->[0] : undef;
}

# confirmed like restore_cg_snapshot, with its $job
sub restore_snapshot {
    my ($self, $vol_uuid, $snap_uuid, $job) = @_;

    return $self->_request(
        'PATCH',
        "/storage/volumes/$vol_uuid",
        { restore_to => { snapshot => { uuid => $snap_uuid } } },
        { confirm_job => 1, job => $job },
    );
}

# -- NVMe LIF discovery ------------------------------------------------

# The SVM's enabled NVMe/TCP data LIFs, each { ip, name, state, home_node }:
# state is the operational one ('up', 'down'), home_node the node the LIF
# belongs to, where it is when no failover moved it; either is undef when
# ONTAP leaves it out of the reply. SAN LIFs, NVMe/TCP ones included, do not
# move to the HA partner on a takeover: they go down with their node.
sub get_nvme_lifs {
    my ($self) = @_;

    my $svm = uri_escape($self->{vserver});
    my $resp = $self->_get(
        "/network/ip/interfaces?svm.name=$svm&services=data_nvme_tcp"
            . "&fields=ip,name,enabled,state,location.home_node.name",
    );

    my @lifs;
    for my $lif (@{$resp->{records} // []}) {
        my $ip = $lif->{ip}{address} // next;
        next if defined($lif->{enabled}) && !$lif->{enabled};
        my $loc = ref($lif->{location}) eq 'HASH' ? $lif->{location} : {};
        my $home = ref($loc->{home_node}) eq 'HASH' ? $loc->{home_node}{name} : undef;
        push @lifs, { ip => $ip, name => $lif->{name}, state => $lif->{state}, home_node => $home };
    }

    return \@lifs;
}

# the addresses of the LIFs get_nvme_lifs returns
sub get_nvme_lif_addresses {
    my ($self) = @_;

    return [map { $_->{ip} } @{ $self->get_nvme_lifs() }];
}

# -- aggregate helpers -------------------------------------------------

sub _is_aggregate_nae {
    my ($self, $aggr_name) = @_;

    return 0 if !$aggr_name;
    return 0 if $self->{svm_scoped}; # /storage/aggregates is cluster-scoped

    my $name = uri_escape($aggr_name);
    my $aggr = eval {
        $self->_first_record(
            "/storage/aggregates"
                . "?name=$name&fields=data_encryption",
        );
    };
    die $@ if is_interrupt($@);
    return 0 if $@ || !$aggr;

    my $enc = $aggr->{data_encryption} // {};

    return $enc->{software_encryption_enabled} ? 1 : 0;
}

# Is there an aggregate named $aggr_name on the cluster? 1 or 0; dies when
# the lookup fails. Cluster-scoped (/storage/aggregates), like the space
# lookup below.
sub aggregate_exists {
    my ($self, $aggr_name) = @_;

    my $name = uri_escape($aggr_name // '');

    return $self->_first_record("/storage/aggregates?name=$name&fields=name") ? 1 : 0;
}

# Names of the aggregates assigned to the SVM (its aggr-list), the only ones
# an SVM administrator may create volumes on. Read from /svm/svms, which
# SVM-scoped roles may read; undef when ONTAP leaves the list out of the
# reply (not shown to this account, or none assigned).
sub svm_aggregate_names {
    my ($self) = @_;

    my $name = uri_escape($self->{vserver});
    my $svm = $self->_first_record("/svm/svms?name=$name&fields=aggregates");
    die "SVM '$self->{vserver}' not found\n" if !$svm;
    return undef if ref($svm->{aggregates}) ne 'ARRAY';

    return [map { $_->{name} // () } @{$svm->{aggregates}}];
}

sub get_aggregate_space {
    my ($self, $aggr_name) = @_;

    my $q = "/storage/aggregates?fields=space";
    $q .= "&name=" . uri_escape($aggr_name) if $aggr_name;

    my $resp = $self->_get($q);
    my $records = $resp->{records} // [];
    return undef if !@$records;

    my $space = $records->[0]{space}{block_storage}
        // $records->[0]{space}
        // {};

    return {
        total => $space->{size}      // 0,
        used  => $space->{used}      // 0,
        free  => $space->{available} // 0,
    };
}

# Sum provisioned/used space across the SVM's volumes (optionally limited to a
# name pattern). SVM-scoped accessible - used by status() in svm_scoped mode,
# where the cluster-scoped aggregate endpoint is not available.
sub get_svm_volume_space {
    my ($self, $name_pattern) = @_;

    my $svm = uri_escape($self->{vserver});
    my $q = "/storage/volumes?svm.name=$svm&fields=space.size,space.used";
    $q .= "&name=" . uri_escape($name_pattern) if $name_pattern;

    my $vols = $self->_get_all_records($q);
    my ($size, $used) = (0, 0);
    for my $v (@$vols) {
        $size += $v->{space}{size} // 0;
        $used += $v->{space}{used} // 0;
    }

    return { provisioned => $size, used => $used };
}

1;
